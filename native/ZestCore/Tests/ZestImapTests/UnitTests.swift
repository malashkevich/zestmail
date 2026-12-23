import Foundation
import Testing
import ZestCore
@testable import ZestImap

@Suite struct IdentityTests {
    @Test func messageKeys() {
        let key = ImapMessageKey(folder: "Odd:name:7", validity: 5, uid: 42)
        #expect(key.id.rawValue == "Odd:name:7:5:42" && ImapMessageKey(key.id) == key)
        for bad in ["", "1:2", "a:b:1", "a:1:0", "a:1:x", "a:1:99999999999"] { #expect(ImapMessageKey(RemoteMessageID(bad)) == nil, "\(bad)") }
    }

    @Test func uidSets() {
        let set = IndexSet([1, 2, 3, 7, 9, 10])
        #expect(set.uidSet == "1:3,7,9:10" && IndexSet(uidSet: "1:3,7,9:10") == set && IndexSet(uidSet: "") == IndexSet())
        for bad in ["0", "3:1", "a", "1:2:3", "-1"] { #expect(IndexSet(uidSet: bad) == nil, "\(bad)") }
        #expect(set.highest(2) == IndexSet([9, 10]) && set.chunked(4).map(\.count) == [4, 2])
    }

    @Test func cursorsSurviveStorage() {
        var cursor = FolderCursor(folder: "A/Б", validity: 9)
        cursor.modSeq = UInt64(Int64.max); cursor.uids = IndexSet(1...100); cursor.pending = [5]
        #expect(FolderCursor(cursor.syncCursor) == cursor)
        #expect(FolderCursor(SyncCursor(rawValue: Data(#"{"v":2,"folder":"A","validity":1}"#.utf8))) == nil)
    }
}

@Suite struct FolderRoleTests {
    private func info(_ path: String, _ use: ImapFolderInfo.SpecialUse? = nil, _ delimiter: String = "/", selectable: Bool = true) -> ImapFolderInfo {
        ImapFolderInfo(path: path, delimiter: delimiter, use: use, isSelectable: selectable)
    }
    private func path(_ role: MailboxRole, _ folders: [ImapFolder]) -> String? { folders.first { $0.role == role }?.path }

    @Test func reportedRoleWinsOverName() {
        let folders = ImapFolders.assign([info("INBOX"), info("Sent"), info("Outgoing", .sent), info("Junk")], prefix: "", isGmail: false)
        #expect(path(.sent, folders) == "Outgoing" && folders.first { $0.path == "Sent" }?.role == nil && path(.junk, folders) == "Junk")
    }

    @Test func usualNamesAndMissingFolders() {
        let folders = ImapFolders.assign([info("INBOX"), info("Old/Trash"), info("Trash"), info("&BB4EQgQ,BEAEMAQyBDsENQQ9BD0ESwQ1-"),
                                          info("Group", selectable: false)], prefix: "", isGmail: false)
        #expect(path(.trash, folders) == "Trash")
        #expect(folders.first { $0.role == .sent }?.name == "Отправленные")
        #expect(folders.filter(\.isMissing).map(\.path) == ["Drafts", "Archive"])
        #expect(!folders.contains { $0.name == "Group" })
    }

    @Test func inboxPrefix() {
        let folders = ImapFolders.assign([info("INBOX", nil, "."), info("INBOX.Sent", nil, "."), info("INBOX.Work", nil, "."), info("INBOX.Work.Old", nil, ".")],
                                         prefix: "INBOX.", isGmail: false)
        #expect(path(.sent, folders) == "INBOX.Sent" && path(.archive, folders) == "INBOX.Archive")
        #expect(folders.first { $0.name == "Work" }?.parent == nil && folders.first { $0.name == "Old" }?.parent == "INBOX.Work")
    }

    @Test func namesInOtherLanguagesAndSpellings() {
        let folders = ImapFolders.assign([info("INBOX"), info("GELOSCHTE ELEMENTE"), info("Courrier ind&AOk-sirable"), info("Rascunhos"), info("Kosz/Archiwum")],
                                         prefix: "", isGmail: false)
        #expect(path(.trash, folders) == "GELOSCHTE ELEMENTE" && path(.junk, folders) == "Courrier ind&AOk-sirable")
        #expect(path(.drafts, folders) == "Rascunhos" && path(.archive, folders) == "Kosz/Archiwum")
    }

    @Test func gmailArchiveIsAllMail() {
        let folders = ImapFolders.assign([info("INBOX"), info("[Gmail]", selectable: false), info("[Gmail]/All Mail", .all)], prefix: "", isGmail: true)
        #expect(path(.archive, folders) == "[Gmail]/All Mail")
    }
}

@Suite struct ProviderTests {
    @Test func addresses() {
        func name(_ domain: String) -> String? { ImapProvider.byDomain(domain)?.name }
        #expect(name("Yahoo.co.uk") == "Yahoo" && name("yahoo.fr") == "Yahoo" && name("hotmail.com.br") == "Outlook")
        #expect(name("yahoo.co.jp") == "Yahoo Japan" && ImapProvider.byDomain("gmx.at")?.imap.host == "imap.gmx.net")
        for domain in ["yahoo.example.com", "yahoo.", "yahoo", "notyahoo.com", "yahoo.info", "example.com"] { #expect(name(domain) == nil, "\(domain)") }
    }

    @Test func mailServersAndHosts() {
        #expect(ImapProvider.byMX(["mx.example.com", "Example-com.mail.protection.outlook.com"])?.name == "Outlook")
        #expect(ImapProvider.byMX(["notgoogle.com"]) == nil && ImapProvider.byMX([]) == nil)
        #expect(ImapProvider.byHost("smtp.gmail.com")?.name == "Gmail" && ImapProvider.byHost("127.0.0.1") == nil)
        #expect(MailDomain.base("mx1.example.co.uk") == "example.co.uk" && MailDomain.base("a.b.example.com") == "example.com")
        #expect(MailDomain.base("imap.web.de") == "web.de" && MailDomain.base("co.uk") == "co.uk")
    }
}

@Suite struct ErrorTextTests {
    private func text(_ failure: ImapFailure, _ host: String, _ port: Int = 993) -> String? {
        ImapSignInError(failure, host: host, port: port).errorDescription
    }

    @Test func texts() {
        // Every text names the server, and the port where it matters
        for failure in [ImapFailure.connectionLost, .unreachable, .timeout, .tls, .notMailServer] {
            #expect(text(failure, "mail.example.com", 143)?.contains("mail.example.com on port 143") == true
                    || text(failure, "mail.example.com", 143)?.contains("port 143") == true, "\(failure)")
        }
        for failure in [ImapFailure.loginRefused("x"), .hostNotFound, .untrustedCertificate, .busy, .refused("No")] {
            #expect(text(failure, "mail.example.com")?.contains("mail.example.com") == true, "\(failure)")
        }
        #expect(text(.tls, "mail.example.com")?.contains("STARTTLS") == true)
        #expect(text(.refused("Go away"), "mail.example.com")?.contains("“Go away”") == true)
    }

    @Test func appPasswords() {
        let icloud = ImapSignInError(.loginRefused(""), host: "imap.mail.me.com", port: 993)
        #expect(icloud.helpURL?.absoluteString == "https://account.apple.com/account/manage")
        #expect(icloud.errorDescription?.contains("app password") == true && icloud.errorDescription?.hasPrefix("iCloud") == true)
        #expect(ImapSignInError(.loginRefused(""), host: "outlook.office365.com", port: 993) == .passwordsNotAccepted(provider: "Outlook"))
    }

    @Test func everyFailureHasMeaningForTheEngine() {
        #expect(ImapFailure.connectionLost.backendError == .offline && ImapFailure.loginRefused("").backendError == .authenticationRequired)
        #expect(ImapFailure.folderMissing.backendError == .notFound)
    }
}
