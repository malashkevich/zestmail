import Testing
@testable import ZestSearch

@Suite struct CommandMatchingTests {
    @Test func aTypoMeansTheWholeWord() throws {
        let query = CommandQuery("snet")
        #expect(try #require(query.score(CommandText(title: "Go to Sent"))) > #require(query.score(CommandText(title: "Settings: General"))))
    }

    private struct Command { var title: String; var keywords = "" }
    private let commands = [
        Command(title: "Archive", keywords: "done remove from inbox"), Command(title: "Move to Trash", keywords: "delete remove bin"),
        Command(title: "Mark as Spam", keywords: "junk"), Command(title: "Mark as Read", keywords: "seen"), Command(title: "Mark as Unread", keywords: "unseen"),
        Command(title: "Mark All as Read", keywords: "seen everything"), Command(title: "Flag", keywords: "star"), Command(title: "Move to…", keywords: "folder file"),
        Command(title: "Labels…", keywords: "tag"), Command(title: "Reply"), Command(title: "Reply All", keywords: "everyone"),
        Command(title: "Forward"), Command(title: "New Message", keywords: "compose write email"), Command(title: "Go to Inbox"),
        Command(title: "Go to Archive"), Command(title: "Go to Work / Projects"), Command(title: "Calendar", keywords: "events agenda"),
        Command(title: "Settings: Shortcuts", keywords: "keys keyboard"),
    ]

    private func found(_ query: String) -> [String] {
        CommandQuery(query).rank(commands) { CommandText(title: $0.title, keywords: $0.keywords) }.map(\.title)
    }

    @Test(arguments: [
        ("archive", "Archive"), ("arch", "Archive"), ("a", "Archive"), ("reply", "Reply"), ("reply all", "Reply All"),
        ("all reply", "Reply All"), ("read mark", "Mark as Read"), ("mark read", "Mark as Read"), ("inbox", "Go to Inbox"), ("proj", "Go to Work / Projects"),
        ("go arch", "Go to Archive"), ("FORWARD", "Forward"), ("  flag ", "Flag"), ("settings short", "Settings: Shortcuts"),
    ]) func theObviousOneIsFirst(query: String, title: String) { #expect(found(query).first == title) }

    @Test(arguments: [
        ("archvie", "Archive"), ("archve", "Archive"), ("forwrad", "Forward"), ("calender", "Calendar"), ("repyl", "Reply"),
        ("shrotcuts", "Settings: Shortcuts"), ("mesage new", "New Message"), ("inbxo", "Go to Inbox"), ("forwa", "Forward"), ("forawr", "Forward"),
    ]) func typos(query: String, title: String) { #expect(found(query).first == title) }

    @Test(arguments: [
        ("delete", "Move to Trash"), ("junk", "Mark as Spam"), ("compose", "New Message"), ("star", "Flag"), ("keyboard", "Settings: Shortcuts"),
    ]) func otherWords(query: String, title: String) { #expect(found(query).first == title) }

    @Test func initials() {
        #expect(found("maar").contains("Mark All as Read"))
        #expect(found("gti").first == "Go to Inbox")
        #expect(found("nm") == ["New Message"])
    }

    @Test func everyWordCounts() {
        #expect(found("archive quarterly").isEmpty)
        #expect(found("zzz").isEmpty)
        // Too short for a typo.
        #expect(found("xag").isEmpty)
    }

    @Test func nothingTypedKeepsTheOrder() {
        #expect(CommandQuery(" ").isEmpty)
        #expect(found("") == commands.map(\.title))
    }

    @Test func bonusDecidesBetweenEquals() {
        let items = ["Mark as Read", "Mark as Spam"]
        let query = CommandQuery("mark as")
        #expect(query.rank(items) { CommandText(title: $0) } == items)
        #expect(query.rank(items, bonus: { $0.hasSuffix("Spam") ? 5 : 0 }) { CommandText(title: $0) } == items.reversed())
        #expect(query.rank(items, limit: 1) { CommandText(title: $0) }.count == 1)
    }

    @Test func addresses() {
        #expect(CommandQuery.address(in: " ann@example.com ") == "ann@example.com")
        #expect(CommandQuery.address(in: "ann@example") == nil)
        #expect(CommandQuery.address(in: "mail ann@example.com") == nil)
    }
}
