import Foundation

// Minimal parsing of an outgoing message for FakeBackend.send and saveDraft: headers for the list, the preview,
// the attachment flag. It does not replace ZestMime: the text encoding is assumed to be UTF-8.

struct FakeParsedMessage {
    var messageID: String?
    var inReplyTo: String?
    var references: [String] = []
    var from: [EmailAddress] = []
    var to: [EmailAddress] = []
    var cc: [EmailAddress] = []
    var subject = ""
    var date: Date?
    var text: String?
    var html: String?
    var hasAttachments = false
}

extension FakeRFC822 {
    /// nil means the data has no headers at all, so it is not a message.
    static func parse(_ data: Data) -> FakeParsedMessage? {
        // Simpler without CR: in Swift "\r\n" is one Character.
        let source = String(decoding: data.filter { $0 != 0x0D }, as: UTF8.self)
        let entity = splitEntity(source)
        guard !entity.headers.isEmpty else { return nil }
        let headers = entity.headers
        var result = FakeParsedMessage()
        result.messageID = messageIDs(headers["message-id"]).first
        result.references = messageIDs(headers["references"])
        result.inReplyTo = messageIDs(headers["in-reply-to"]).first ?? result.references.last
        if result.references.isEmpty, let parent = result.inReplyTo { result.references = [parent] }
        result.from = addresses(headers["from"])
        result.to = addresses(headers["to"])
        result.cc = addresses(headers["cc"])
        result.subject = decodeWords(headers["subject"] ?? "")
        result.date = headers["date"].flatMap(parseDate)
        collectBody(entity, into: &result, depth: 0)
        return result
    }

    // MARK: - Structure

    private typealias Entity = (headers: [String: String], body: String)

    private static func splitEntity(_ source: String) -> Entity {
        var headers: [String: String] = [:]
        var lastName: String?
        var rest = source[...]
        while !rest.isEmpty {
            let end = rest.firstIndex(of: "\n") ?? rest.endIndex
            let line = rest[..<end]
            rest = end < rest.endIndex ? rest[rest.index(after: end)...] : ""
            if line.isEmpty { break }
            if line.first == " " || line.first == "\t" {
                if let lastName { headers[lastName]? += " " + line.trimmingCharacters(in: .whitespaces) }
            } else if let colon = line.firstIndex(of: ":") {
                let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                lastName = nil
                if headers[name] == nil {
                    headers[name] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    lastName = name
                }
            }
        }
        return (headers, String(rest))
    }

    private static func collectBody(_ entity: Entity, into result: inout FakeParsedMessage, depth: Int) {
        let contentType = entity.headers["content-type"] ?? "text/plain"
        let type = contentType.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces).lowercased()
        if type.hasPrefix("multipart/"), depth < 10, let boundary = boundary(in: contentType) {
            for part in parts(of: entity.body, boundary: boundary) {
                collectBody(splitEntity(part), into: &result, depth: depth + 1)
            }
            return
        }
        let disposition = (entity.headers["content-disposition"] ?? "").lowercased()
        if disposition.hasPrefix("attachment") {
            result.hasAttachments = true
        } else if type == "text/plain", result.text == nil {
            result.text = decodeBody(entity)
        } else if type == "text/html", result.html == nil {
            result.html = decodeBody(entity)
        }
    }

    private static func boundary(in contentType: String) -> String? {
        guard let match = contentType.firstMatch(of: #/(?i)boundary\s*=\s*(?:"([^"]+)"|([^;\s]+))/#) else { return nil }
        return (match.1 ?? match.2).map(String.init)
    }

    private static func parts(of body: String, boundary: String) -> [String] {
        var parts: [[Substring]] = []
        for line in body.split(separator: "\n", omittingEmptySubsequences: false) {
            if line == "--\(boundary)--" { break }
            if line == "--\(boundary)" {
                parts.append([])
            } else if !parts.isEmpty {
                parts[parts.count - 1].append(line)
            }
        }
        return parts.map { $0.joined(separator: "\n") }
    }

    private static func decodeBody(_ entity: Entity) -> String {
        switch entity.headers["content-transfer-encoding"]?.lowercased() {
        case "base64":
            let data = Data(base64Encoded: entity.body, options: .ignoreUnknownCharacters) ?? Data()
            return String(decoding: data, as: UTF8.self)
        case "quoted-printable":
            let joined = entity.body.replacingOccurrences(of: "=\n", with: "")
            return String(decoding: percentLikeDecode(joined), as: UTF8.self)
        default:
            return entity.body
        }
    }

    /// Bytes of a string where "=XX" is a hexadecimal code (quoted-printable).
    private static func percentLikeDecode(_ value: String) -> [UInt8] {
        let input = Array(value.utf8)
        var output: [UInt8] = []
        var index = 0
        while index < input.count {
            if input[index] == UInt8(ascii: "="), index + 2 < input.count,
               let byte = UInt8(String(decoding: input[(index + 1)...(index + 2)], as: UTF8.self), radix: 16) {
                output.append(byte)
                index += 3
            } else {
                output.append(input[index])
                index += 1
            }
        }
        return output
    }

    // MARK: - Header values

    /// RFC 2047. Adjacent words are joined at the byte level: a character can be split between them.
    static func decodeWords(_ value: String) -> String {
        var output: [UInt8] = []
        var position = value.startIndex
        var previousWasWord = false
        for match in value.matches(of: #/=\?[^?\s]+\?([bBqQ])\?([^?]*)\?=/#) {
            let gap = value[position..<match.range.lowerBound]
            if !(previousWasWord && gap.allSatisfy(\.isWhitespace)) { output += Array(gap.utf8) }
            let encoded = String(match.2)
            if match.1.lowercased() == "b" {
                output += Array(Data(base64Encoded: encoded) ?? Data())
            } else {
                output += percentLikeDecode(encoded.replacingOccurrences(of: "_", with: " "))
            }
            position = match.range.upperBound
            previousWasWord = true
        }
        output += Array(value[position...].utf8)
        return String(decoding: output, as: UTF8.self)
    }

    private static func messageIDs(_ value: String?) -> [String] {
        guard let value, !value.isEmpty else { return [] }
        let bracketed = value.matches(of: #/<([^<>]+)>/#).map { $0.1.trimmingCharacters(in: .whitespaces) }
        return bracketed.isEmpty ? value.split(separator: " ").map(String.init) : bracketed
    }

    private static func addresses(_ value: String?) -> [EmailAddress] {
        guard let value else { return [] }
        var items: [String] = [""]
        var quoted = false, escaped = false
        for character in value {
            if character == ",", !quoted {
                items.append("")
                continue
            }
            if character == "\"", !escaped { quoted.toggle() }
            escaped = character == "\\" && !escaped
            items[items.count - 1].append(character)
        }
        return items.compactMap { item in
            let item = item.trimmingCharacters(in: .whitespaces)
            guard !item.isEmpty else { return nil }
            guard let open = item.lastIndex(of: "<"), let close = item.lastIndex(of: ">"), open < close else {
                return EmailAddress(email: item)
            }
            var name = item[..<open].trimmingCharacters(in: .whitespaces)
            if name.count >= 2, name.hasPrefix("\""), name.hasSuffix("\"") {
                name = String(name.dropFirst().dropLast()).replacing(#/\\(.)/#) { String($0.1) }
            }
            name = decodeWords(name)
            return EmailAddress(name: name.isEmpty ? nil : name,
                                email: item[item.index(after: open)..<close].trimmingCharacters(in: .whitespaces))
        }
    }

    private static func parseDate(_ value: String) -> Date? {
        let clean = value.replacing(#/\s*\([^)]*\)/#, with: "").replacing(#/\b(GMT|UTC|UT)$/#, with: "+0000")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        for format in ["EEE, d MMM yyyy HH:mm:ss Z", "d MMM yyyy HH:mm:ss Z", "EEE, d MMM yyyy HH:mm Z"] {
            formatter.dateFormat = format
            if let date = formatter.date(from: clean) { return date }
        }
        return nil
    }
}
