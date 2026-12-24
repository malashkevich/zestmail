import Foundation
@testable import ZestImap

/// An IMAP server with state: folders, UIDs, modification sequences, IDLE. Speaks the real protocol, so the tests go
/// through the protocol library and its parser. What it supports and how it misbehaves is configurable.
final class FakeImapServer: @unchecked Sendable {
    struct Message {
        var uid: Int
        var raw: Data
        var flags: Set<String>
        var received: Date
        var modSeq: UInt64
    }

    final class Folder {
        var path: String
        var attributes: [String]
        var validity: UInt32
        var next = 1
        var messages: [Message] = []
        var modSeq: UInt64 = 1
        var vanished: [(uid: Int, modSeq: UInt64)] = []
        init(_ path: String, _ attributes: [String], validity: UInt32) {
            self.path = path; self.attributes = attributes; self.validity = validity
        }
    }

    enum Misbehaviour { case dropBefore, dropAfter, refuse(String), garbage }

    private final class Session {
        let connection: FakeConnection
        var folder: Folder?
        var idleTag: String?
        var usesQresync = false
        /// How many literals of the command being received the client was already told to send.
        var pendingLiterals = 0
        init(_ connection: FakeConnection) { self.connection = connection }
    }

    private let listener = FakeListener()
    private var sessions: [ObjectIdentifier: Session] = [:]
    private var folders: [Folder] = []
    private var log: [String] = []
    private var planned: [(command: String, what: Misbehaviour)] = []
    private var clock: UInt64 = 1

    var username = "me@example.com"
    var password = "secret"
    var capabilities: [String]
    var namespacePrefix = ""
    /// iCloud: MOVE copies but does not remove the original.
    var moveLeavesOriginals = false

    static let everything = ["IMAP4rev1", "UIDPLUS", "MOVE", "ENABLE", "CONDSTORE", "QRESYNC", "IDLE", "ESEARCH", "SPECIAL-USE", "NAMESPACE", "ID"]
    static let condStore = everything.filter { $0 != "QRESYNC" }
    static let plain = ["IMAP4rev1"]

    init(capabilities: [String] = everything) { self.capabilities = capabilities }

    var port: Int { listener.port }
    var identity: sec_identity_t? { get { listener.identity } set { listener.identity = newValue } }

    func start() async throws {
        try await listener.start { [weak self] connection in
            guard let self else { return connection.drop() }
            let session = Session(connection)
            sessions[ObjectIdentifier(session)] = session
            let close = connection.onClose
            let key = ObjectIdentifier(session)
            connection.onClose = { [weak self] in self?.sessions[key] = nil; close() }
            connection.consume = { [weak self, weak session] buffer in
                guard let self, let session else { return false }
                return take(&buffer, session)
            }
            if misbehaves("CONNECT") != nil { return connection.drop() }
            connection.write("* OK [CAPABILITY \(capabilities.joined(separator: " "))] ready\r\n")
        }
    }

    // MARK: - Control from tests

    private func sync<T>(_ body: () throws -> T) rethrows -> T { try listener.queue.sync(execute: body) }

    var connectionCount: Int { sync { listener.accepted } }
    var idlers: Int { sync { sessions.values.filter { $0.idleTag != nil }.count } }
    /// Commands without tags.
    var commands: [String] { sync { log } }
    func clearLog() { sync { log = [] } }
    /// The next command that starts with this goes wrong.
    func plan(_ what: Misbehaviour, on command: String) { sync { planned.append((command, what)) } }
    func dropConnections() { sync { listener.dropAll() } }

    func addFolder(_ path: String, _ attributes: String...) {
        sync { folders.append(Folder(path, attributes, validity: UInt32(1000 + folders.count))) }
    }

    func removeFolder(_ path: String) { sync { folders.removeAll { $0.path == path } } }
    func hasFolder(_ path: String) -> Bool { sync { folder(path) != nil } }

    @discardableResult
    func add(_ raw: String, to path: String, flags: Set<String> = [], received: Date = Date(timeIntervalSince1970: 1_700_000_000)) -> Int {
        sync { append(Data(raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n").utf8),
                      to: folder(path)!, flags: flags, received: received) }
    }

    func setFlags(_ flags: Set<String>, _ uid: Int, in path: String) {
        sync {
            let folder = folder(path)!
            guard let index = folder.messages.firstIndex(where: { $0.uid == uid }) else { return }
            change(folder, index) { $0.flags = flags }
        }
    }

    func expunge(_ uid: Int, in path: String) { sync { remove([uid], from: folder(path)!) } }

    /// The folder was rebuilt: the same messages under other UIDs.
    func resetValidity(_ path: String) {
        sync {
            let folder = folder(path)!
            folder.validity += 7
            folder.next += 100
            for index in folder.messages.indices { folder.messages[index].uid += 100 }
            folder.vanished = []
        }
    }

    func messages(in path: String) -> [Message] { sync { folder(path)?.messages ?? [] } }
    func validity(_ path: String) -> UInt32 { sync { folder(path)!.validity } }

    // MARK: - State

    private func folder(_ path: String) -> Folder? {
        folders.first { $0.path == path || (path.uppercased() == "INBOX" && $0.path.uppercased() == "INBOX") }
    }

    private func tick(_ folder: Folder) -> UInt64 { clock += 1; folder.modSeq = clock; return clock }

    private func append(_ raw: Data, to folder: Folder, flags: Set<String>, received: Date) -> Int {
        let uid = folder.next
        folder.next += 1
        folder.messages.append(Message(uid: uid, raw: raw, flags: flags, received: received, modSeq: tick(folder)))
        notify(folder) { _ in "* \(folder.messages.count) EXISTS\r\n" }
        return uid
    }

    private func change(_ folder: Folder, _ index: Int, _ body: (inout Message) -> Void) {
        body(&folder.messages[index])
        folder.messages[index].modSeq = tick(folder)
        let message = folder.messages[index]
        notify(folder) { _ in "* \(index + 1) FETCH (UID \(message.uid) FLAGS (\(message.flags.sorted().joined(separator: " "))))\r\n" }
    }

    private func remove(_ uids: Set<Int>, from folder: Folder) {
        for uid in uids.sorted() {
            guard let index = folder.messages.firstIndex(where: { $0.uid == uid }) else { continue }
            folder.messages.remove(at: index)
            folder.vanished.append((uid, tick(folder)))
            notify(folder) { $0.usesQresync ? "* VANISHED \(uid)\r\n" : "* \(index + 1) EXPUNGE\r\n" }
        }
    }

    private func notify(_ folder: Folder, _ line: (Session) -> String) {
        for session in sessions.values where session.folder === folder && session.idleTag != nil { session.connection.write(line(session)) }
    }

    // MARK: - Reading commands

    private func take(_ buffer: inout Data, _ session: Session) -> Bool {
        if let tag = session.idleTag {
            guard let line = buffer.takeLine() else { return false }
            if line.uppercased() == "DONE" { session.idleTag = nil; session.connection.write("\(tag) OK done\r\n") }
            return true
        }
        // A command can contain literals: "{5}" at the end of a line and then five bytes
        var at = buffer.startIndex, askedFor = 0
        while true {
            guard let end = buffer[at...].firstRange(of: Data("\r\n".utf8)) else { return false }
            let line = String(decoding: buffer[at..<end.lowerBound], as: UTF8.self)
            guard let match = line.firstMatch(of: /\{(\d+)(\+?)\}$/), let size = Int(match.output.1) else {
                let command = Data(buffer[buffer.startIndex..<end.lowerBound])
                buffer = Data(buffer[end.upperBound...])
                session.pendingLiterals = 0
                run(command, session)
                return true
            }
            askedFor += 1
            if match.output.2.isEmpty, askedFor > session.pendingLiterals {
                session.pendingLiterals = askedFor
                session.connection.write("+ go ahead\r\n")
            }
            guard buffer.endIndex - end.upperBound >= size else { return false }
            at = end.upperBound + size
        }
    }

    private func misbehaves(_ command: String) -> Misbehaviour? {
        guard let index = planned.firstIndex(where: { command.hasPrefix($0.command) }) else { return nil }
        return planned.remove(at: index).what
    }

    private func run(_ data: Data, _ session: Session) {
        var parser = Tokens(data)
        let tokens = parser.all()
        guard tokens.count >= 2 else { return session.connection.drop() }
        let tag = tokens[0].text
        var name = tokens[1].text.uppercased(), arguments = Array(tokens.dropFirst(2))
        if name == "UID", let verb = arguments.first { name = "UID " + verb.text.uppercased(); arguments.removeFirst() }
        let shown = ([name] + arguments.map(\.description)).joined(separator: " ")
        log.append(name == "LOGIN" ? "LOGIN" : shown)
        let connection = session.connection
        let misbehaviour = misbehaves(shown)
        switch misbehaviour {
        case .dropBefore: return connection.drop()
        case .refuse(let text): return connection.write("\(tag) NO \(text)\r\n")
        case .garbage: return connection.write("* 1 FETCH (UID ((((\r\n\(tag) OK\r\n")
        case .dropAfter, nil: break
        }
        let answer = execute(name, arguments, tag, session)
        if case .dropAfter = misbehaviour { return connection.drop() }
        connection.write(answer)
    }

    // MARK: - Commands

    private func has(_ capability: String) -> Bool { capabilities.contains(capability) }

    private func execute(_ name: String, _ arguments: [Token], _ tag: String, _ session: Session) -> Data {
        func ok(_ text: String = "OK done", _ lines: String = "") -> Data { Data("\(lines)\(tag) \(text)\r\n".utf8) }
        func no(_ text: String) -> Data { Data("\(tag) NO \(text)\r\n".utf8) }
        switch name {
        case "CAPABILITY": return ok("OK done", "* CAPABILITY \(capabilities.joined(separator: " "))\r\n")
        case "LOGIN":
            guard arguments.count == 2, arguments[0].text == username, arguments[1].text == password else {
                return no("[AUTHENTICATIONFAILED] Invalid credentials")
            }
            return ok("OK [CAPABILITY \(capabilities.joined(separator: " "))] logged in")
        case "ID": return ok("OK done", "* ID NIL\r\n")
        case "NAMESPACE": return ok("OK done", "* NAMESPACE ((\"\(namespacePrefix)\" \"/\")) NIL NIL\r\n")
        case "ENABLE":
            session.usesQresync = true
            return ok("OK done", "* ENABLED QRESYNC\r\n")
        case "NOOP": return ok()
        case "LOGOUT": return ok("OK bye", "* BYE\r\n")
        case "LIST":
            return ok("OK done", folders.map { "* LIST (\($0.attributes.joined(separator: " "))) \"/\" \"\($0.path)\"\r\n" }.joined())
        case "CREATE":
            guard let path = arguments.first?.text, folder(path) == nil else { return no("[ALREADYEXISTS] exists") }
            folders.append(Folder(path, [], validity: UInt32(2000 + folders.count)))
            return ok()
        case "RENAME":
            let old = arguments[0].text, new = arguments[1].text
            guard folder(old) != nil else { return no("[NONEXISTENT] no such mailbox") }
            guard folder(new) == nil else { return no("[ALREADYEXISTS] exists") }
            for folder in folders where folder.path == old || folder.path.hasPrefix(old + "/") {
                folder.path = new + folder.path.dropFirst(old.count)
            }
            return ok()
        case "DELETE":
            let path = arguments[0].text
            guard folder(path) != nil else { return no("[NONEXISTENT] no such mailbox") }
            guard !folders.contains(where: { $0.path.hasPrefix(path + "/") }) else { return no("[HASCHILDREN] has folders inside") }
            folders.removeAll { $0.path == path }
            return ok()
        case "STATUS":
            guard let folder = folder(arguments[0].text) else { return no("[NONEXISTENT] no such mailbox") }
            let unseen = folder.messages.filter { !$0.flags.contains("\\Seen") }.count
            return ok("OK done", "* STATUS \"\(folder.path)\" (MESSAGES \(folder.messages.count) RECENT 0 UNSEEN \(unseen) UIDNEXT \(folder.next) UIDVALIDITY \(folder.validity))\r\n")
        case "SELECT", "EXAMINE": return select(arguments, tag, session)
        case "APPEND":
            guard let folder = folder(arguments[0].text) else { return no("[TRYCREATE] no such mailbox") }
            let flags = arguments.dropFirst().compactMap(\.list).first?.map(\.text) ?? []
            guard case .string(let raw) = arguments.last else { return no("nothing to append") }
            let uid = append(raw, to: folder, flags: Set(flags), received: Date(timeIntervalSince1970: 1_700_500_000))
            return ok(has("UIDPLUS") ? "OK [APPENDUID \(folder.validity) \(uid)] done" : "OK done")
        case "IDLE":
            guard has("IDLE") else { return Data("\(tag) BAD unknown command\r\n".utf8) }
            session.idleTag = tag
            return Data("+ idling\r\n".utf8)
        default: break
        }
        guard let folder = session.folder else { return Data("\(tag) BAD select a mailbox first\r\n".utf8) }
        switch name {
        case "UID SEARCH":
            var rest = arguments[...], isExtended = false
            if rest.first?.text.uppercased() == "RETURN" { rest = rest.dropFirst(2); isExtended = true }
            if rest.first?.text.uppercased() == "CHARSET" { rest = rest.dropFirst(2) }
            let test = Self.condition(&rest, last: folder.messages.last?.uid ?? 0)
            let found = IndexSet(folder.messages.filter(test).map(\.uid))
            let line = isExtended ? "* ESEARCH (TAG \"\(tag)\") UID COUNT \(found.count)\(found.isEmpty ? "" : " MIN \(found.first!) MAX \(found.last!) ALL \(found.uidSet)")"
                : "* SEARCH" + found.map { " \($0)" }.joined()
            return ok("OK done", line + "\r\n")
        case "UID FETCH": return fetch(arguments, tag, folder)
        case "UID STORE":
            let uids = Self.set(arguments[0].text, last: folder.next), sign = arguments[1].text.first
            let flags = Set(arguments[2].list?.map(\.text) ?? [arguments[2].text])
            var lines = ""
            for index in folder.messages.indices where uids.contains(folder.messages[index].uid) {
                change(folder, index) { message in
                    if sign == "+" { message.flags.formUnion(flags) } else if sign == "-" { message.flags.subtract(flags) } else { message.flags = flags }
                }
                let message = folder.messages[index]
                lines += "* \(index + 1) FETCH (UID \(message.uid) FLAGS (\(message.flags.sorted().joined(separator: " "))))\r\n"
            }
            return ok("OK done", arguments[1].text.uppercased().hasSuffix("SILENT") ? "" : lines)
        case "UID COPY", "UID MOVE":
            guard name == "UID COPY" || has("MOVE") else { return Data("\(tag) BAD unknown command\r\n".utf8) }
            guard let target = self.folder(arguments[1].text) else { return no("[TRYCREATE] no such mailbox") }
            let uids = Self.set(arguments[0].text, last: folder.next)
            let moved = folder.messages.filter { uids.contains($0.uid) }
            let copies = moved.map { append($0.raw, to: target, flags: $0.flags, received: $0.received) }
            let code = has("UIDPLUS") && !moved.isEmpty
                ? "[COPYUID \(target.validity) \(moved.map { "\($0.uid)" }.joined(separator: ",")) \(copies.map(String.init).joined(separator: ","))] " : ""
            if name == "UID COPY" { return ok("OK \(code)done") }
            if !moveLeavesOriginals { remove(Set(moved.map(\.uid)), from: folder) }
            return ok("OK done", code.isEmpty ? "" : "* OK \(code)moved\r\n")
        case "UID EXPUNGE", "EXPUNGE":
            guard name == "EXPUNGE" || has("UIDPLUS") else { return Data("\(tag) BAD unknown command\r\n".utf8) }
            let uids = name == "EXPUNGE" ? IndexSet(integersIn: 1...Int(UInt32.max)) : Self.set(arguments[0].text, last: folder.next)
            remove(Set(folder.messages.filter { uids.contains($0.uid) && $0.flags.contains("\\Deleted") }.map(\.uid)), from: folder)
            return ok()
        default: return Data("\(tag) BAD unknown command\r\n".utf8)
        }
    }

    private func select(_ arguments: [Token], _ tag: String, _ session: Session) -> Data {
        session.folder = nil
        guard let folder = folder(arguments[0].text) else { return Data("\(tag) NO [NONEXISTENT] no such mailbox\r\n".utf8) }
        session.folder = folder
        var lines = "* \(folder.messages.count) EXISTS\r\n* 0 RECENT\r\n* FLAGS (\\Answered \\Flagged \\Deleted \\Seen \\Draft)\r\n"
        lines += "* OK [UIDVALIDITY \(folder.validity)] valid\r\n* OK [UIDNEXT \(folder.next)] next\r\n"
        if has("CONDSTORE") { lines += "* OK [HIGHESTMODSEQ \(folder.modSeq)] highest\r\n" }
        if let options = arguments.dropFirst().first?.list, options.first?.text.uppercased() == "QRESYNC", let known = options.dropFirst().first?.list,
           UInt32(known[0].text) == folder.validity, let since = UInt64(known[1].text) {
            let gone = IndexSet(folder.vanished.filter { $0.modSeq > since }.map(\.uid))
            if !gone.isEmpty { lines += "* VANISHED (EARLIER) \(gone.uidSet)\r\n" }
            for (index, message) in folder.messages.enumerated() where message.modSeq > since {
                lines += "* \(index + 1) FETCH (UID \(message.uid) FLAGS (\(message.flags.sorted().joined(separator: " "))) MODSEQ (\(message.modSeq)))\r\n"
            }
        }
        return Data((lines + "\(tag) OK [READ-WRITE] selected\r\n").utf8)
    }

    private func fetch(_ arguments: [Token], _ tag: String, _ folder: Folder) -> Data {
        let uids = Self.set(arguments[0].text, last: folder.messages.last?.uid ?? 0)
        let wanted = arguments[1].list?.map(\.text) ?? [arguments[1].text]
        let since = arguments.dropFirst(2).first?.list?.last.flatMap { UInt64($0.text) }
        var answer = Data()
        for (index, message) in folder.messages.enumerated() where uids.contains(message.uid) && (since.map { message.modSeq > $0 } ?? true) {
            var items: [Data] = [], names = wanted.map { $0.uppercased() }
            if !names.contains("UID") { names.append("UID") }
            if since != nil, !names.contains("MODSEQ") { names.append("MODSEQ") }
            let part = MimePart(message.raw)
            for name in names {
                switch name {
                case "UID": items.append(Data("UID \(message.uid)".utf8))
                case "FLAGS": items.append(Data("FLAGS (\(message.flags.sorted().joined(separator: " ")))".utf8))
                case "MODSEQ": items.append(Data("MODSEQ (\(message.modSeq))".utf8))
                case "RFC822.SIZE": items.append(Data("RFC822.SIZE \(message.raw.count)".utf8))
                case "INTERNALDATE": items.append(Data("INTERNALDATE \"\(Self.internalDate.string(from: message.received))\"".utf8))
                case "ENVELOPE": items.append(Data("ENVELOPE \(part.envelope)".utf8))
                case "BODYSTRUCTURE": items.append(Data("BODYSTRUCTURE \(part.structure)".utf8))
                case _ where name.hasPrefix("BODY"):
                    guard let match = name.firstMatch(of: /^BODY(?:\.PEEK)?\[(.*?)\](?:<(\d+)\.(\d+)>)?$/) else { continue }
                    let section = String(match.output.1)
                    var body: Data
                    if section.isEmpty { body = message.raw }
                    else if section.hasPrefix("HEADER.FIELDS") {
                        let names = section.split(whereSeparator: { " ()\"".contains($0) }).dropFirst().map(String.init)
                        body = Data((part.headers.filter { names.contains($0.name.uppercased()) }.map { "\($0.name): \($0.value)\r\n" }.joined() + "\r\n").utf8)
                    } else { body = part.section(section.split(separator: ".").compactMap { Int($0) }) ?? Data() }
                    var origin = ""
                    if let from = match.output.2.flatMap({ Int($0) }), let count = match.output.3.flatMap({ Int($0) }) {
                        body = Data(body.dropFirst(from).prefix(count)); origin = "<\(from)>"
                    }
                    items.append(Data("BODY[\(section)]\(origin) {\(body.count)}\r\n".utf8) + body)
                default: break
                }
            }
            answer += Data("* \(index + 1) FETCH (".utf8)
            for (index, item) in items.enumerated() { answer += (index == 0 ? Data() : Data(" ".utf8)) + item }
            answer += Data(")\r\n".utf8)
        }
        return answer + Data("\(tag) OK done\r\n".utf8)
    }

    private static let internalDate: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "dd-MMM-yyyy HH:mm:ss Z"
        return formatter
    }()

    private static func set(_ text: String, last: Int) -> IndexSet {
        var set = IndexSet()
        for part in text.split(separator: ",") {
            let bounds = part.split(separator: ":").map { $0 == "*" ? last : Int($0) ?? 0 }
            guard let low = bounds.min(), let high = bounds.max(), high > 0 else { continue }
            set.insert(integersIn: max(low, 1)...high)
        }
        return set
    }

    // MARK: - Search

    /// All conditions to the end of the slice.
    private static func condition(_ tokens: inout ArraySlice<Token>, last: Int) -> (Message) -> Bool {
        var tests: [(Message) -> Bool] = []
        while !tokens.isEmpty { tests.append(one(&tokens, last)) }
        return { message in tests.allSatisfy { $0(message) } }
    }

    /// "1-Feb-2026", in the server's time zone: here, GMT.
    private static func day(_ text: String) -> Date { date(text, "d-MMM-yyyy") ?? .distantFuture }
    private static func sent(_ text: String) -> Date? { date(text, "EEE, dd MMM yyyy HH:mm:ss Z") }
    private static func date(_ text: String, _ format: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = .gmt
        formatter.dateFormat = format
        return formatter.date(from: text)
    }

    private static func one(_ tokens: inout ArraySlice<Token>, _ last: Int) -> (Message) -> Bool {
        guard let token = tokens.popFirst() else { return { _ in true } }
        if let list = token.list { var inner = list[...]; return condition(&inner, last: last) }
        func header(_ names: [String], _ value: String) -> (Message) -> Bool {
            { message in
                MimePart(message.raw).headers.contains { names.contains($0.name.lowercased()) && $0.value.localizedCaseInsensitiveContains(value) }
            }
        }
        func flag(_ name: String, _ isOn: Bool) -> (Message) -> Bool { { $0.flags.contains(name) == isOn } }
        switch token.text.uppercased() {
        case "ALL": return { _ in true }
        case "SEEN": return flag("\\Seen", true)
        case "UNSEEN": return flag("\\Seen", false)
        case "FLAGGED": return flag("\\Flagged", true)
        case "UNFLAGGED": return flag("\\Flagged", false)
        case "SINCE": let day = Self.day(tokens.removeFirst().text); return { $0.received >= day }
        case "BEFORE": let day = Self.day(tokens.removeFirst().text); return { $0.received < day }
        case "SENTBEFORE": let day = Self.day(tokens.removeFirst().text); return { MimePart($0.raw).value("date").flatMap(Self.sent).map { $0 < day } ?? false }
        case "SUBJECT": return header(["subject"], tokens.removeFirst().text)
        case "ANSWERED": return flag("\\Answered", true)
        case "DELETED": return flag("\\Deleted", true)
        case "UNDELETED": return flag("\\Deleted", false)
        case "UID": let uids = set(tokens.removeFirst().text, last: last); return { uids.contains($0.uid) }
        case "OR": let a = one(&tokens, last), b = one(&tokens, last); return { a($0) || b($0) }
        case "NOT": let a = one(&tokens, last); return { !a($0) }
        case "TEXT": let text = tokens.removeFirst().text; return { String(decoding: $0.raw, as: UTF8.self).localizedCaseInsensitiveContains(text) }
        case "FROM": return header(["from"], tokens.removeFirst().text)
        case "TO": return header(["to"], tokens.removeFirst().text)
        case "CC": return header(["cc"], tokens.removeFirst().text)
        case "HEADER": let name = tokens.removeFirst().text.lowercased(); return header([name], tokens.removeFirst().text)
        default: let uids = set(token.text, last: last); return { uids.contains($0.uid) }
        }
    }
}

// MARK: - Parsing a command

indirect enum Token: CustomStringConvertible {
    case atom(String), string(Data), list([Token])

    var text: String {
        switch self {
        case .atom(let text): text
        case .string(let data): String(decoding: data, as: UTF8.self)
        case .list: ""
        }
    }
    var list: [Token]? { if case .list(let list) = self { list } else { nil } }
    var description: String {
        switch self {
        case .atom(let text): text
        case .string(let data): data.count > 200 ? "<\(data.count) bytes>" : "\"\(text)\""
        case .list(let list): "(" + list.map(\.description).joined(separator: " ") + ")"
        }
    }
}

struct Tokens {
    private var bytes: [UInt8], at = 0
    init(_ data: Data) { bytes = [UInt8](data) }

    mutating func all() -> [Token] {
        var tokens: [Token] = []
        while at < bytes.count {
            switch bytes[at] {
            case UInt8(ascii: " "): at += 1
            case UInt8(ascii: ")"): at += 1; return tokens
            case UInt8(ascii: "("): at += 1; tokens.append(.list(all()))
            case UInt8(ascii: "\""):
                at += 1
                var value: [UInt8] = []
                while at < bytes.count, bytes[at] != UInt8(ascii: "\"") {
                    if bytes[at] == UInt8(ascii: "\\") { at += 1 }
                    value.append(bytes[at]); at += 1
                }
                at += 1
                tokens.append(.string(Data(value)))
            case UInt8(ascii: "{"):
                var size = 0
                while bytes[at] != 0x0A { if let digit = Character(UnicodeScalar(bytes[at])).wholeNumberValue { size = size * 10 + digit }; at += 1 }
                at += 1
                tokens.append(.string(Data(bytes[at..<at + size]))); at += size
            default:
                var value: [UInt8] = [], inBrackets = false
                while at < bytes.count, inBrackets || !" ()".utf8.contains(bytes[at]) {
                    if bytes[at] == UInt8(ascii: "[") { inBrackets = true }
                    if bytes[at] == UInt8(ascii: "]") { inBrackets = false }
                    value.append(bytes[at]); at += 1
                }
                tokens.append(.atom(String(decoding: value, as: UTF8.self)))
            }
        }
        return tokens
    }
}

/// Just enough MIME for ENVELOPE, BODYSTRUCTURE and body sections.
struct MimePart {
    var headers: [(name: String, value: String)] = []
    var body: Data
    var children: [MimePart] = []

    init(_ raw: Data) {
        let split = raw.firstRange(of: Data("\r\n\r\n".utf8))
        let head = String(decoding: raw[raw.startIndex..<(split?.lowerBound ?? raw.endIndex)], as: UTF8.self)
        body = split.map { Data(raw[$0.upperBound...]) } ?? Data()
        for line in head.replacing(/\r\n[ \t]+/, with: " ").components(separatedBy: "\r\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers.append((String(line[..<colon]), line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
        if type.hasPrefix("multipart/"), let boundary = parameter("boundary") {
            children = String(decoding: body, as: UTF8.self).components(separatedBy: "--" + boundary).dropFirst()
                .filter { !$0.hasPrefix("--") }
                .map { MimePart(Data($0.dropFirst(1).description.trimmingSuffix("\r\n").utf8)) }
        }
    }

    func value(_ name: String) -> String? { headers.first { $0.name.lowercased() == name }?.value }
    var type: String { (value("content-type") ?? "text/plain").split(separator: ";").first!.lowercased() }
    func parameter(_ name: String) -> String? {
        value("content-type")?.split(separator: ";").dropFirst().map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.lowercased().hasPrefix(name + "=") }.map { $0.dropFirst(name.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
    }

    func section(_ path: [Int]) -> Data? {
        guard let first = path.first else { return body }
        if children.isEmpty { return first == 1 ? body : nil }
        return children.indices.contains(first - 1) ? children[first - 1].section(Array(path.dropFirst())) : nil
    }

    private func quoted(_ text: String?) -> String {
        guard let text else { return "NIL" }
        if text.utf8.contains(where: { $0 > 127 }) { return "{\(text.utf8.count)}\r\n\(text)" }
        return "\"" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private func addresses(_ name: String) -> String {
        guard let text = value(name), !text.isEmpty else { return "NIL" }
        return "(" + text.replacing(/, (?=[^"]*(?:"[^"]*"[^"]*)*$)/, with: "\n").components(separatedBy: "\n").map { item in
            let bracket = item.firstIndex(of: "<")
            let name = bracket.map { item[..<$0].trimmingCharacters(in: CharacterSet(charactersIn: " \"")) } ?? ""
            let address = (bracket.map { String(item[item.index(after: $0)...].dropLast()) } ?? item).split(separator: "@")
            return "(\(name.isEmpty ? "NIL" : quoted(name)) NIL \(quoted(String(address[0]))) \(quoted(String(address.last!))))"
        }.joined() + ")"
    }

    var envelope: String {
        let from = addresses("from")
        return "(\(quoted(value("date"))) \(quoted(value("subject"))) \(from) \(from) \(from) \(addresses("to")) \(addresses("cc")) NIL "
            + "\(quoted(value("in-reply-to"))) \(quoted(value("message-id"))))"
    }

    var structure: String {
        let names = type.split(separator: "/").map(String.init)
        if !children.isEmpty {
            return "(" + children.map(\.structure).joined() + " \"\(names[1].uppercased())\" (\"BOUNDARY\" \(quoted(parameter("boundary")))) NIL NIL NIL)"
        }
        let parameters = parameter("charset").map { "(\"CHARSET\" \"\($0)\")" } ?? "NIL"
        let encoding = (value("content-transfer-encoding") ?? "7bit").uppercased()
        let lines = names[0] == "text" ? " \(body.split(separator: 0x0A).count)" : ""
        let disposition = value("content-disposition").map { text in
            let parts = text.components(separatedBy: "; ")
            let name = parts.dropFirst().first.map { $0.replacingOccurrences(of: "filename=", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            return "(\"\(parts[0].uppercased())\" \(name.map { "(\"FILENAME\" \(quoted($0)))" } ?? "NIL"))"
        } ?? "NIL"
        return "(\"\(names[0].uppercased())\" \"\(names[1].uppercased())\" \(parameters) NIL NIL \"\(encoding)\" \(body.count)\(lines) NIL \(disposition) NIL NIL)"
    }
}

extension String {
    func trimmingSuffix(_ suffix: String) -> String { hasSuffix(suffix) ? String(dropLast(suffix.count)) : self }
}
