import Foundation

/// Whether a typed text looks like an address: "someone@example.com", spaces around it don't matter.
enum EmailSyntax {
    static func isEmail(_ value: String) -> Bool {
        let scalars = Array(SearchText.trim(value).unicodeScalars)
        guard let at = scalars.firstIndex(of: "@"), at > 0 else { return false }
        let domain = scalars[(at + 1)...]
        guard !scalars[..<at].contains(where: isForbidden), !domain.contains(where: isForbidden) else { return false }
        // A dot with at least one character inside the domain on both sides.
        return domain.dropFirst().dropLast().contains(".")
    }

    private static func isForbidden(_ scalar: Unicode.Scalar) -> Bool {
        scalar == "@" || scalar == "<" || scalar == ">" || SearchText.isWhitespace(scalar)
    }
}
