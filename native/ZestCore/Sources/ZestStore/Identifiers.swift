import Foundation
import GRDB

// Local identifiers of database rows. Unlike Remote*ID they are stable as long as the message is in the
// database: on a move in folder mode the server id changes, but MessageID does not.

public struct AccountID: Hashable, Sendable, Codable, RawRepresentable, DatabaseValueConvertible {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct MailboxID: Hashable, Sendable, Codable, RawRepresentable, DatabaseValueConvertible {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct MessageID: Hashable, Sendable, Codable, RawRepresentable, DatabaseValueConvertible {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct ThreadID: Hashable, Sendable, Codable, RawRepresentable, DatabaseValueConvertible {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct ActionID: Hashable, Sendable, Codable, RawRepresentable, DatabaseValueConvertible {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct DraftID: Hashable, Sendable, Codable, RawRepresentable, DatabaseValueConvertible {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct CalendarID: Hashable, Sendable, Codable, RawRepresentable, DatabaseValueConvertible {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct EventID: Hashable, Sendable, Codable, RawRepresentable, DatabaseValueConvertible {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct IdentityID: Hashable, Sendable, Codable, RawRepresentable, DatabaseValueConvertible {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct SignatureID: Hashable, Sendable, Codable, RawRepresentable, DatabaseValueConvertible {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct ContactID: Hashable, Sendable, Codable, RawRepresentable, DatabaseValueConvertible {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

public struct SplitID: Hashable, Sendable, Codable, RawRepresentable, DatabaseValueConvertible {
    public let rawValue: Int64
    public init(rawValue: Int64) { self.rawValue = rawValue }
}

/// Dates are stored as an integer number of milliseconds: comparison in SQL is exact, indexes are compact.
extension Date {
    var databaseMillis: Int64 { Int64((timeIntervalSince1970 * 1000).rounded(.down)) }
    init(databaseMillis: Int64) { self.init(timeIntervalSince1970: Double(databaseMillis) / 1000) }
}

/// JSON in columns. The keys are sorted, so equal values give equal strings.
enum DatabaseJSON {
    static func encode(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func decode<T: Decodable>(_ type: T.Type, from string: String) throws -> T {
        try JSONDecoder().decode(type, from: Data(string.utf8))
    }
}
