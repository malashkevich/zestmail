// swift-tools-version: 6.1
import PackageDescription

// Separate modules, so that the compiler checks the boundaries between them:
// ZestCore: models, the MailBackend and CalendarBackend protocols, recurrence of events, the fake backends. No
//   dependencies.
// ZestMime: RFC 822 parsing and preparing HTML for display. Shared by all backends.
// ZestAuth: what signing in to any service needs: the redirect listener, HTTP, Keychain. Package-internal.
// ZestGmail: Google sign-in, GmailBackend and GoogleCalendarBackend (they share the account's tokens). Imported only
//   by the app's composition root.
// ZestImap: ImapBackend (IMAP for reading, SMTP for sending) and signing in to such a mailbox. Only the app's
//   composition root creates the connector. The password sign-in form and the error texts also import the module, for
//   the types of server settings and sign-in errors; nothing else in the app does.
// ZestStore: the database (GRDB). The only place the interface reads data from.
// ZestEngine: synchronization and the action queue. Does not depend on any backend.
// ZestHubspot: the HubSpot connection and CRM logic. Knows nothing about mail backends or the database.
// ZestDesktop: what the app shows outside its window: notifications, the Dock badge, opening at login. The system
//   services themselves are behind protocols and live in the app.
// ZestSearch, ZestSmartInbox: pure logic.
let package = Package(
    name: "ZestCore",
    platforms: [.macOS(.v15)],
    products: [
        .library(name: "ZestCore", targets: ["ZestCore"]),
        .library(name: "ZestMime", targets: ["ZestMime"]),
        .library(name: "ZestGmail", targets: ["ZestGmail"]),
        .library(name: "ZestImap", targets: ["ZestImap"]),
        .library(name: "ZestHubspot", targets: ["ZestHubspot"]),
        .library(name: "ZestStore", targets: ["ZestStore"]),
        .library(name: "ZestEngine", targets: ["ZestEngine"]),
        .library(name: "ZestDesktop", targets: ["ZestDesktop"]),
        .library(name: "ZestSearch", targets: ["ZestSearch"]),
        .library(name: "ZestSmartInbox", targets: ["ZestSmartInbox"]),
    ],
    dependencies: [
        // MimeFoundation has no tags, so a revision is pinned.
        .package(url: "https://github.com/migueldeicaza/MimeFoundation.git", revision: "dcb6746729d20cf00c42ad6453b4637a075f7d0b"),
        .package(url: "https://github.com/groue/GRDB.swift.git", from: "7.12.1"),
        // IMAP and SMTP for ZestImap. Exact: the module relies on details of its behaviour that the tests check
        // against this version.
        .package(url: "https://github.com/Cocoanetics/SwiftMail.git", exact: "1.19.0"),
        // Comes with SwiftMail anyway; ZestImap uses it only to switch SwiftMail's own logging off.
        .package(url: "https://github.com/apple/swift-log.git", from: "1.11.0"),
    ],
    targets: [
        .target(name: "ZestCore"),
        .target(name: "ZestMime", dependencies: [
            .product(name: "MimeFoundation", package: "MimeFoundation"),
        ]),
        .target(name: "ZestAuth"),
        .target(name: "ZestGmail", dependencies: ["ZestCore", "ZestAuth"]),
        .target(name: "ZestImap", dependencies: [
            "ZestCore", "ZestAuth", "ZestMime",
            .product(name: "SwiftMail", package: "SwiftMail"),
            .product(name: "Logging", package: "swift-log"),
        ]),
        .target(name: "ZestHubspot", dependencies: ["ZestCore", "ZestAuth"]),
        .target(name: "ZestStore", dependencies: [
            "ZestCore",
            .product(name: "GRDB", package: "GRDB.swift"),
        ]),
        .target(name: "ZestEngine", dependencies: ["ZestCore", "ZestStore", "ZestMime"]),
        .target(name: "ZestDesktop", dependencies: ["ZestCore", "ZestStore"]),
        .target(name: "ZestSearch", dependencies: ["ZestCore"]),
        .target(name: "ZestSmartInbox", dependencies: ["ZestCore"]),
        .testTarget(name: "ZestStoreTests", dependencies: ["ZestStore"]),
        .testTarget(name: "ZestEngineTests", dependencies: ["ZestEngine", "ZestSearch"]),
        .testTarget(name: "ZestDesktopTests", dependencies: ["ZestDesktop", "ZestEngine"]),
        .testTarget(name: "ZestSearchTests", dependencies: ["ZestSearch"]),
        .testTarget(name: "ZestSmartInboxTests", dependencies: ["ZestSmartInbox"]),
        .testTarget(name: "ZestCoreTests", dependencies: ["ZestCore"]),
        .testTarget(name: "ZestMimeTests", dependencies: ["ZestMime"], resources: [.copy("Fixtures")]),
        .testTarget(name: "ZestGmailTests", dependencies: ["ZestGmail", "ZestAuth"]),
        .testTarget(name: "ZestImapTests", dependencies: ["ZestImap", "ZestAuth", "ZestEngine"]),
        .testTarget(name: "ZestHubspotTests", dependencies: ["ZestHubspot", "ZestAuth"], resources: [.copy("Fixtures")]),
    ]
)
