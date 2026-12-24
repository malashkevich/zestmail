import Testing
@testable import ZestMime

struct SignatureTests {
    @Test func linesBecomeParagraphs() {
        #expect(MessageSignature.html("  Ann <CEO>\r\n\nR&D ") == "<p>Ann &lt;CEO&gt;</p><p></p><p>R&amp;D</p>")
        #expect(MessageSignature.body("Ann") == "<p></p><p></p><p>Ann</p>")
        #expect(MessageSignature.html(" \n ") == nil && MessageSignature.body("") == nil)
    }

    @Test func aloneInTheMessage() throws {
        let text = "Ann  Lee\n\nR&D <x>", body = try #require(MessageSignature.body(text))
        #expect(MessageSignature.isAlone(text, in: body))
        #expect(!MessageSignature.isAlone(text, in: "<p>Hi</p>" + body))
        #expect(!MessageSignature.isAlone(text, in: "<p></p>"))
    }
}
