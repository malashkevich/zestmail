import Foundation

/// An SMTP server that remembers what it accepted.
final class FakeSmtpServer: @unchecked Sendable {
    struct Accepted { var from: String, to: [String], data: Data }
    enum AfterData { case accept, reply(String), drop }

    private final class Session {
        var from = "", to: [String] = [], isReadingData = false, loginStep = 0, login = ""
        var isIn = false
    }

    private let listener = FakeListener()
    private var accepted: [Accepted] = []
    private var log: [String] = []

    var username = "me@example.com"
    var password = "secret"
    var mechanisms = "PLAIN LOGIN"
    var extensions = ["8BITMIME", "SIZE 1000000"]
    var authRefusal = "535 5.7.8 Authentication credentials invalid"
    var refusedRecipients: [String: String] = [:]
    var afterData = AfterData.accept

    var port: Int { listener.port }
    var identity: sec_identity_t? { get { listener.identity } set { listener.identity = newValue } }
    var messages: [Accepted] { listener.queue.sync { accepted } }
    var commands: [String] { listener.queue.sync { log } }
    var connectionCount: Int { listener.queue.sync { listener.accepted } }

    func start() async throws {
        try await listener.start { [weak self] connection in
            let session = Session()
            connection.consume = { [weak self, weak connection] buffer in
                guard let self, let connection else { return false }
                return take(&buffer, session, connection)
            }
            connection.write("220 fake ESMTP\r\n")
        }
    }

    private func take(_ buffer: inout Data, _ session: Session, _ connection: FakeConnection) -> Bool {
        if session.isReadingData {
            guard let end = buffer.firstRange(of: Data("\r\n.\r\n".utf8)) else { return false }
            let data = Data(buffer[buffer.startIndex..<end.lowerBound + 2])
            buffer = Data(buffer[end.upperBound...])
            session.isReadingData = false
            switch afterData {
            case .accept:
                accepted.append(Accepted(from: session.from, to: session.to, data: data))
                connection.write("250 2.0.0 queued\r\n")
            case .reply(let text): connection.write(text + "\r\n")
            case .drop:
                // The worst case: the message was taken, but nobody will know
                accepted.append(Accepted(from: session.from, to: session.to, data: data))
                connection.drop()
            }
            return true
        }
        guard let line = buffer.takeLine() else { return false }
        connection.write(answer(line, session) + "\r\n")
        return true
    }

    private func answer(_ line: String, _ session: Session) -> String {
        func decoded(_ text: String) -> String { Data(base64Encoded: text).map { String(decoding: $0, as: UTF8.self) } ?? "" }
        func signIn(_ user: String, _ password: String) -> String {
            session.isIn = user == username && password == self.password
            return session.isIn ? "235 2.7.0 welcome" : authRefusal
        }
        func address(_ text: String) -> String { text.firstMatch(of: /<([^>]*)>/).map { String($0.output.1) } ?? "" }
        if session.loginStep == 1 { session.loginStep = 2; session.login = decoded(line); return "334 UGFzc3dvcmQ6" }
        if session.loginStep == 2 { session.loginStep = 0; return signIn(session.login, decoded(line)) }
        let words = line.split(separator: " ").map(String.init), verb = words.first?.uppercased() ?? ""
        log.append(verb == "AUTH" ? words.prefix(2).joined(separator: " ") : line)
        switch verb {
        case "EHLO", "HELO":
            let lines = ["fake"] + extensions + (mechanisms.isEmpty ? [] : ["AUTH \(mechanisms)"])
            return lines.enumerated().map { "250\($0.offset == lines.count - 1 ? " " : "-")\($0.element)" }.joined(separator: "\r\n")
        case "AUTH":
            if words[1].uppercased() == "PLAIN" {
                let parts = decoded(words.count > 2 ? words[2] : "").split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
                return parts.count == 3 ? signIn(parts[1], parts[2]) : "501 bad"
            }
            session.loginStep = 1
            return "334 VXNlcm5hbWU6"
        case "MAIL": session.from = address(line); session.to = []; return session.isIn ? "250 ok" : "530 sign in first"
        case "RCPT":
            let recipient = address(line)
            if let refusal = refusedRecipients[recipient] { return refusal }
            session.to.append(recipient)
            return "250 ok"
        case "DATA": session.isReadingData = true; return "354 go ahead"
        case "RSET", "NOOP": return "250 ok"
        case "QUIT": return "221 bye"
        default: return "500 unknown"
        }
    }
}
