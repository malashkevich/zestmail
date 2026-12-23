import Foundation
import Testing
@testable import ZestMime

/// A deterministic generator (SplitMix64), so that a crash can be reproduced.
private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private let fragments = [
    "<", ">", "</", "/>", "<!--", "-->", "<!", "<?", "\"", "'", "=", " ", "\n", "&", "&#", "&#x", ";", "&amp", "&lt;",
    "script", "style", "img", "a", "p", "div", "table", "td", "svg", "title", "textarea", "plaintext",
    "src", "href", "style", "onclick", "javascript:", "cid:", "data:image/png;base64,AA", "https://t.example/x",
    "url(", "u\\72l(", ")", "(", "@import", "image-set(", "/*", "*/", "\\", "{", "}", "привет", "\u{0}", "\u{FFFD}", "\r",
]

@Suite("Fuzz")
struct FuzzTests {
    @Test func sanitizerAndRendererSurviveRandomMarkup() {
        var rng = SeededGenerator(state: 42)
        for _ in 0..<2000 {
            let count = Int.random(in: 0..<60, using: &rng)
            let html = (0..<count).map { _ in fragments.randomElement(using: &rng)! }.joined()
            let out = MessageRenderer.render(ParsedMessage(html: html), options: RenderOptions(allowRemoteImages: Bool.random(using: &rng)))
            let lower = out.html.lowercased()
            #expect(!lower.contains("<script"), "\(html)")
            // "javascript:" is acceptable as text, but not in addresses.
            #expect(lower.range(of: #"(href|src|background|srcset)="[^"]*javascript:"#, options: .regularExpression) == nil, "\(html)")
            #expect(lower.range(of: #"(href|src|background|srcset)="(?!data:image/|https?://|mailto:|tel:|#)"#, options: .regularExpression) == nil, "\(html)")
            #expect(lower.range(of: #"<[a-z]+[^>]*\son[a-z]+="#, options: .regularExpression) == nil, "\(html)")
            _ = PlainText.from(html: html)
            _ = MessageRenderer.render(ParsedMessage(text: html))
        }
    }

    @Test func parserSurvivesRandomMessages() throws {
        var rng = SeededGenerator(state: 7)
        let base = try fixture("related-cid")
        for _ in 0..<300 {
            var bytes = [UInt8](base)
            // Corrupt random bytes and cut off the tail.
            for _ in 0..<Int.random(in: 1..<20, using: &rng) {
                bytes[Int.random(in: 0..<bytes.count, using: &rng)] = UInt8.random(in: 0...255, using: &rng)
            }
            bytes.removeLast(Int.random(in: 0..<bytes.count / 2, using: &rng))
            if let message = try? MimeParser.parse(Data(bytes)) {
                _ = MessageRenderer.render(message)
            }
        }
    }

    @Test func deepNestingIsCapped() {
        let html = String(repeating: "<div>", count: 20_000) + "x" + String(repeating: "</div>", count: 20_000)
        let out = MessageRenderer.render(ParsedMessage(html: html))
        #expect(out.html.components(separatedBy: "<div>").count - 1 <= HtmlSanitizer.maxDepth)
        #expect(out.html.contains("x"))
    }

    @Test func longRunsAreLinear() {
        let text = String(repeating: "a-", count: 200_000)
        let clock = ContinuousClock()
        let elapsed = clock.measure { _ = MessageRenderer.render(ParsedMessage(text: text)) }
        #expect(elapsed < .seconds(5))
    }
}
