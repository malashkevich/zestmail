import Foundation

// Shared by everything that signs in to a service: HTTP, URL encoding, random strings. Visible only inside the package.

/// HTTP behind a protocol, so that tests can supply responses without a network.
package protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

/// The real transport: an ephemeral session without cookies or an on-disk cache.
package struct URLSessionTransport: HTTPTransport {
    package let session: URLSession

    package init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 30
        // With a margin for sending a large message over a slow network
        configuration.timeoutIntervalForResource = 600
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.waitsForConnectivity = false
        session = URLSession(configuration: configuration)
    }

    package func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (data, http)
    }
}

package enum URLEncoding {
    /// Only the unreserved characters of RFC 3986; everything else, including "+" and non-ASCII, is encoded.
    package static let unreserved = CharacterSet(charactersIn:
        "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    package static func escape(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? value
    }

    /// A query string / an application/x-www-form-urlencoded body.
    package static func form(_ fields: [(String, String)]) -> String {
        fields.map { "\(escape($0.0))=\(escape($0.1))" }.joined(separator: "&")
    }

    package static func url(_ base: String, query: [(String, String)]) -> URL {
        let string = query.isEmpty ? base : base + "?" + form(query)
        guard let url = URL(string: string) else { preconditionFailure("Некорректный URL") }
        return url
    }
}

package enum Base64URL {
    package static func encode(_ data: Data) -> String {
        // Byte by byte, like decode: replacements in a 25 MB string take seconds
        var bytes = [UInt8](data.base64EncodedData())
        while bytes.last == UInt8(ascii: "=") { bytes.removeLast() }
        for index in bytes.indices {
            if bytes[index] == UInt8(ascii: "+") { bytes[index] = UInt8(ascii: "-") }
            if bytes[index] == UInt8(ascii: "/") { bytes[index] = UInt8(ascii: "_") }
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// Accepts base64url with and without padding; ordinary base64 too.
    package static func decode(_ string: String) -> Data? {
        // By bytes, not characters: on a 25 MB message the difference is 0.3 s versus 7 s
        var bytes: [UInt8] = []
        bytes.reserveCapacity(string.utf8.count + 3)
        for byte in string.utf8 {
            switch byte {
            case UInt8(ascii: "-"): bytes.append(UInt8(ascii: "+"))
            case UInt8(ascii: "_"): bytes.append(UInt8(ascii: "/"))
            case 0x20, 0x09, 0x0A, 0x0D: continue
            default: bytes.append(byte)
            }
        }
        while bytes.count % 4 != 0 { bytes.append(UInt8(ascii: "=")) }
        return Data(base64Encoded: Data(bytes))
    }
}

package func randomURLSafeString(bytes count: Int) -> String {
    // SystemRandomNumberGenerator is cryptographically secure on Apple platforms (arc4random)
    var generator = SystemRandomNumberGenerator()
    let bytes = (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    return Base64URL.encode(Data(bytes))
}
