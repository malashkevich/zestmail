import Foundation
import ZestCore

/// A folder the app shows, with its role.
struct ImapFolder: Sendable, Equatable {
    var path: String
    var name: String
    var role: MailboxRole?
    var parent: String?
    /// The server has no such folder yet; it is created when the first message goes there. The engine must know
    /// the archive, Trash, Drafts and Sent before that.
    var isMissing = false

    var id: RemoteMailboxID { RemoteMailboxID(path) }
}

/// Finds out which folder is which.
enum ImapFolders {
    /// How sure the app is about a role; the lower the better.
    private enum Evidence: Int { case protocolRule, server, name }

    private struct Claim {
        var role: MailboxRole, evidence: Evidence, depth: Int
        func isStronger(than other: Claim) -> Bool { (evidence.rawValue, depth) < (other.evidence.rawValue, other.depth) }
    }

    /// Roles in the order of the sidebar, with the name for a folder the app would create.
    private static let shown: [(role: MailboxRole, newName: String?)] = [
        (.inbox, nil), (.drafts, "Drafts"), (.sent, "Sent"), (.archive, "Archive"), (.junk, nil), (.trash, "Trash"),
    ]

    /// Names that Exchange, Apple Mail, Thunderbird and webmails give folders on servers that report no roles, by
    /// language. Accents and case don't matter.
    private static let names: [String: MailboxRole] = {
        let languages: [[MailboxRole: [String]]] = [
            // English
            [.sent: ["Sent", "Sent Items", "Sent Messages", "Sent Mail", "Outgoing"], .drafts: ["Drafts", "Draft"],
             .junk: ["Junk", "Spam", "Junk Email", "Junk E-mail", "Bulk"],
             .trash: ["Trash", "Deleted", "Deleted Items", "Deleted Messages", "Bin"], .archive: ["Archive", "Archives", "Archived"]],
            // Russian
            [.sent: ["Отправленные", "Отправленные письма", "Исходящие"], .drafts: ["Черновики"],
             .junk: ["Спам", "Нежелательная почта", "Рассылки и спам"], .trash: ["Корзина", "Удалённые", "Удалённые письма"],
             .archive: ["Архив"]],
            // German
            [.sent: ["Gesendet", "Gesendete Objekte", "Gesendete Elemente"], .drafts: ["Entwürfe"],
             .junk: ["Spamverdacht", "Unerwünscht", "Junk-E-Mail"], .trash: ["Papierkorb", "Gelöscht", "Gelöschte Elemente"],
             .archive: ["Archiv"]],
            // French
            [.sent: ["Envoyés", "Messages envoyés", "Éléments envoyés"], .drafts: ["Brouillons"],
             .junk: ["Indésirables", "Pourriel", "Courrier indésirable"], .trash: ["Corbeille", "Éléments supprimés"]],
            // Spanish and Portuguese
            [.sent: ["Enviados", "Elementos enviados", "Itens enviados"], .drafts: ["Borradores", "Rascunhos"],
             .junk: ["Correo no deseado", "Lixo eletrônico"], .trash: ["Papelera", "Elementos eliminados", "Lixeira", "Itens excluídos"],
             .archive: ["Archivo", "Arquivo"]],
            // Italian
            [.sent: ["Inviati", "Posta inviata"], .drafts: ["Bozze"], .junk: ["Posta indesiderata"],
             .trash: ["Cestino", "Posta eliminata"], .archive: ["Archivio"]],
            // Dutch
            [.sent: ["Verzonden", "Verzonden items"], .drafts: ["Concepten"], .junk: ["Ongewenste e-mail"],
             .trash: ["Prullenbak", "Verwijderde items"], .archive: ["Archief"]],
            // Polish
            [.sent: ["Wysłane", "Elementy wysłane"], .drafts: ["Szkice", "Wersje robocze"], .junk: ["Wiadomości-śmieci"],
             .trash: ["Kosz", "Elementy usunięte"], .archive: ["Archiwum"]],
        ]
        var result: [String: MailboxRole] = [:]
        for case let (role, names) in languages.joined() { for name in names { result[folded(name)] = role } }
        return result
    }()

    private static func folded(_ name: String) -> String {
        name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    /// - Parameter prefix: what the server puts before personal folders ("INBOX.").
    static func assign(_ listed: [ImapFolderInfo], prefix: String, isGmail: Bool) -> [ImapFolder] {
        let infos = listed.filter { $0.isSelectable && !$0.path.isEmpty }
        // Every folder claims at most one role, and every role goes to its strongest claim
        var winners: [MailboxRole: (index: Int, claim: Claim)] = [:]
        for (index, info) in infos.enumerated() {
            guard let claim = claim(of: info, isGmail: isGmail) else { continue }
            if let current = winners[claim.role], !claim.isStronger(than: current.claim) { continue }
            winners[claim.role] = (index, claim)
        }
        let roles = Dictionary(uniqueKeysWithValues: winners.map { ($1.index, $0) })

        let paths = Set(infos.map(\.path))
        var folders = infos.enumerated().map { index, info in
            ImapFolder(path: info.path, name: roles[index] == .inbox ? "Inbox" : leaf(info), role: roles[index],
                       parent: parent(of: info, among: paths))
        }
        for case let (role, name?) in shown where winners[role] == nil && !paths.contains(prefix + name) {
            folders.append(ImapFolder(path: prefix + name, name: name, role: role, isMissing: true))
        }

        let places = Dictionary(uniqueKeysWithValues: shown.enumerated().map { ($1.role, $0) })
        func place(_ folder: ImapFolder) -> Int { folder.role.flatMap { places[$0] } ?? shown.count }
        return folders.sorted {
            let (left, right) = (place($0), place($1))
            return left == right ? $0.path.localizedStandardCompare($1.path) == .orderedAscending : left < right
        }
    }

    private static func claim(of info: ImapFolderInfo, isGmail: Bool) -> Claim? {
        func claim(_ role: MailboxRole, _ evidence: Evidence) -> Claim { Claim(role: role, evidence: evidence, depth: depth(info)) }
        // There is always exactly one INBOX, whatever else the server says (RFC 3501, 5.1)
        if isInbox(info.path) { return claim(.inbox, .protocolRule) }
        switch info.use {
        // Gmail reports no archive: what is archived there is simply left in "All Mail"
        case .all where isGmail: return claim(.archive, .protocolRule)
        case .inbox: return nil
        case let use?: return MailboxRole(rawValue: use.rawValue).map { claim($0, .server) }
        case nil: return names[folded(leaf(info))].map { claim($0, .name) }
        }
    }

    static func isInbox(_ path: String) -> Bool { path.uppercased() == "INBOX" }

    private static func components(_ info: ImapFolderInfo) -> [String] {
        guard let delimiter = info.delimiter, !delimiter.isEmpty else { return [info.path] }
        return info.path.components(separatedBy: delimiter)
    }

    private static func leaf(_ info: ImapFolderInfo) -> String { ModifiedUTF7.decode(components(info).last ?? info.path) }
    private static func depth(_ info: ImapFolderInfo) -> Int { components(info).count }

    /// Inbox is never a parent: on servers with "INBOX.Sent" every folder would be inside it.
    private static func parent(of info: ImapFolderInfo, among paths: Set<String>) -> String? {
        let parts = components(info)
        guard parts.count > 1, let delimiter = info.delimiter else { return nil }
        let parent = parts.dropLast().joined(separator: delimiter)
        return paths.contains(parent) && !isInbox(parent) ? parent : nil
    }
}

/// Folder names on the wire (RFC 3501, 5.1.3): "&BBAEQARFBDgEMg-" is "Архив".
enum ModifiedUTF7 {
    static func encode(_ name: String) -> String {
        var result = "", pending = ""
        func flush() {
            guard !pending.isEmpty else { return }
            let base64 = pending.data(using: .utf16BigEndian)!.base64EncodedString()
            result += "&" + base64.replacingOccurrences(of: "/", with: ",").replacingOccurrences(of: "=", with: "") + "-"
            pending = ""
        }
        for scalar in name.unicodeScalars {
            if (0x20...0x7E).contains(scalar.value) {
                flush()
                result += scalar == "&" ? "&-" : String(scalar)
            } else {
                pending.unicodeScalars.append(scalar)
            }
        }
        flush()
        return result
    }

    /// The name as is if it is not valid.
    static func decode(_ name: String) -> String {
        guard name.contains("&") else { return name }
        var result = "", rest = Substring(name)
        while let start = rest.firstIndex(of: "&") {
            result += rest[..<start]
            guard let end = rest[start...].firstIndex(of: "-") else { return name }
            let encoded = rest[rest.index(after: start)..<end]
            if encoded.isEmpty {
                result += "&"
            } else {
                var base64 = encoded.replacingOccurrences(of: ",", with: "/")
                base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
                guard let data = Data(base64Encoded: base64), data.count >= 2,
                      let text = String(data: data.prefix(data.count & ~1), encoding: .utf16BigEndian) else { return name }
                result += text
            }
            rest = rest[rest.index(after: end)...]
        }
        return result + rest
    }
}
