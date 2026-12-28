import AppKit
import ZestCore
import ZestDesktop
import ZestGmail
import ZestHubspot
import ZestImap
import ZestSearch
import ZestStore
import Foundation

// The app's composition root. The only file that knows about particular providers (ZestGmail, ZestImap). The
// rest of the app sees only `AccountProvider`, `Store` and `SyncEngine`; the password form and the
// error texts also use ZestImap's types for server settings and sign-in errors.

@MainActor
struct AppEnvironment {
    /// The kinds of mailboxes the app can add, in the order they are offered.
    var providers: [AccountProvider]
    /// The database directory. nil means an in-memory database (the demo mailbox: its messages are created anew
    /// on every launch).
    var storeDirectory: URL?
    /// Where the app keeps its settings. The demo has its own place: it must not touch the user's.
    var settings: UserDefaults
    /// The demo mailboxes, if the app was launched with `-fake`: debug scenarios control their backends as the
    /// "outside world".
    var fakeConnector: FakeConnector?
    /// The demo mailbox that is added with an address and a password.
    var fakePasswordConnector: DemoPasswordConnector?
    /// The mailbox's HubSpot. nil: no HubSpot app is set up in this build.
    var makeHubspot: ((_ mailbox: String, _ logged: any LoggedEmails) -> HubspotService)?
    /// The demo HubSpot: it never touches the network. Connected in the first demo mailbox only.
    var fakeHubspot: FakeHubspot?
    var notifications: any NotificationCenterClient
    var notificationAccess: any NotificationAccessService
    var loginItem: any LoginItemService
    var mailHandler: any MailHandlerService
    /// The demo sends no requests to unsubscribe.
    var demoUnsubscribe: DemoUnsubscribe?

    /// Chosen by launch arguments: `-fake` is the demo mailbox in label mode, `-fake-folders` in folder mode. Adding
    /// an account connects the next demo mailbox; with `-fake-accounts` two are connected from the start.
    static func make(arguments: [String] = ProcessInfo.processInfo.arguments,
                     info: [String: Any] = Bundle.main.infoDictionary ?? [:]) -> AppEnvironment {
        var fake: AppEnvironment?
        let connected = arguments.contains("-fake-accounts") ? 2 : 1
        if arguments.contains("-fake-folders") { fake = self.fake(mode: .folders, connected: connected) }
        else if arguments.contains("-fake") || connected > 1 { fake = self.fake(mode: .labels, connected: connected) }
        if var fake {
            // `-fake-persist`: the demo mailbox's database is on disk, to test launching from an already filled
            // database.
            if arguments.contains("-fake-persist") {
                fake.storeDirectory = FileManager.default.temporaryDirectory
                    .appending(path: "zestmail-\(fake.providers[0].kind)-store", directoryHint: .isDirectory)
            } else {
                // Every launch of the demo starts from the same state.
                fake.settings.removePersistentDomain(forName: demoSettings)
            }
            #if DEBUG
            // `-debug-perf`: the database is on disk, as the real one is, and is this launch's own: several checks may run at once.
            if arguments.contains("-debug-perf") {
                fake.storeDirectory = FileManager.default.temporaryDirectory
                    .appending(path: "zestmail-perf-store-\(ProcessInfo.processInfo.processIdentifier)", directoryHint: .isDirectory)
            }
            #endif
            return fake
        }
        return real(info: info)
    }

    /// The app's database. Text in the search index is stored after `SearchText.fold`, and the query is
    /// processed the same way.
    func openStore() throws -> Store {
        let fold: Store.TextNormalizer = { SearchText.fold($0) }
        guard let storeDirectory else { return try Store.inMemory(textNormalizer: fold) }
        return try Store.open(directory: storeDirectory, textNormalizer: fold)
    }

    private static let demoSettings = "app.zestmail.mac.demo"

    private static func fake(mode: ContainerKind, connected: Int) -> AppEnvironment {
        // A small delay so that loading states are visible in the demo.
        var datasets = FakeDataset.demoMailboxes()
        #if DEBUG
        // `-fake-large 3000`: a mailbox of a real size, for `-debug-perf`.
        if let count = ProcessInfo.processInfo.arguments.drop(while: { $0 != "-fake-large" }).dropFirst().first.flatMap({ Int($0) }) {
            datasets[0] = datasets[0].enlarged(by: count)
        }
        #endif
        let hubspot = FakeHubspot.demo(datasets[0])
        let connector = FakeConnector(mode: mode, datasets: datasets, backendDelay: .milliseconds(150),
                                      connected: connected, signInDelay: .seconds(1))
        let work = connector.email
        let password = DemoPasswordConnector()
        return AppEnvironment(
            providers: [AccountProvider(
                title: "Demo Mailbox", shortName: "Demo", detail: "Opens without a password", systemImage: "envelope",
                presentation: SignInPresentation(buttonTitle: "Sign In to Demo Mailbox",
                                                 progressMessage: "Signing in to the demo mailbox…",
                                                 setupProblem: nil),
                signIn: .browser(connector), capabilities: connector.backend.capabilities),
                        otherMail(password, capabilities: password.backend.capabilities)],
            storeDirectory: nil,
            settings: UserDefaults(suiteName: demoSettings) ?? .standard,
            fakeConnector: connector,
            fakePasswordConnector: password,
            makeHubspot: { hubspot.service(mailbox: $0, logged: $1, connected: $0 == work) },
            fakeHubspot: hubspot,
            // The demo shows nothing to the user and does not change the system.
            notifications: FakeNotificationCenter(),
            notificationAccess: FakeNotificationAccess(),
            loginItem: FakeLoginItemService(),
            mailHandler: FakeMailHandler(),
            demoUnsubscribe: DemoUnsubscribe())
    }

    private static func real(info: [String: Any]) -> AppEnvironment {
        let clientID = (info["GoogleClientID"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        let secret = (info["GoogleClientSecret"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
        // A Web application client accepts only a redirect address registered in advance.
        var redirect: GoogleOAuthConfig.Redirect?
        if let port = (info["GoogleRedirectPort"] as? String).flatMap({ UInt16($0.trimmingCharacters(in: .whitespaces)) }) {
            let path = (info["GoogleRedirectPath"] as? String)?.trimmingCharacters(in: .whitespaces) ?? ""
            redirect = .init(port: port, path: path.hasPrefix("/") ? path : "/" + path)
        }
        let config = GoogleOAuthConfig(clientID: clientID, clientSecret: secret.isEmpty ? nil : secret, redirect: redirect)
        let connector = GoogleConnector(config: config, openURL: { url in
            Task { @MainActor in NSWorkspace.shared.open(url) }
        })
        let problem: String? = clientID.isEmpty ? """
            Google sign-in isn't configured in this build. Copy native/Local.xcconfig.example \
            to native/Local.xcconfig, set GOOGLE_CLIENT_ID (and GOOGLE_CLIENT_SECRET for a Desktop client), \
            then rebuild. To try the app without an account, launch it with the -fake argument.
            """ : nil
        // In the sandbox this is ~/Library/Containers/app.zestmail.mac/Data/Library/Application
        // Support/ZestMail.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let notifications = SystemNotifications()
        return AppEnvironment(
            providers: [AccountProvider(
                title: "Google", shortName: "Google", detail: "Gmail or Google Workspace", systemImage: "envelope",
                presentation: SignInPresentation(buttonTitle: "Sign in with Google",
                                                 progressMessage: "Continue signing in in your browser…",
                                                 setupProblem: problem),
                signIn: .browser(connector),
                // The same as `GmailBackend.capabilities`.
                capabilities: BackendCapabilities(containerKind: .labels, serverThreads: true, syncScope: .account,
                                                  keepsSentCopy: true, customLabels: true,
                                                  searchesFilenames: true, managesMailboxes: true)),
                        // The same as `ImapBackend.capabilities`.
                        otherMail(ImapConnector(), capabilities: BackendCapabilities(
                            containerKind: .folders, serverThreads: false, syncScope: .mailbox,
                            keepsSentCopy: false, customLabels: false, confirmsUnsent: false, deletesPermanently: true,
                            managesMailboxes: true))],
            storeDirectory: support.appending(path: "ZestMail", directoryHint: .isDirectory),
            settings: .standard,
            fakeConnector: nil,
            makeHubspot: hubspot(info: info),
            notifications: notifications,
            notificationAccess: notifications,
            loginItem: SystemLoginItem(),
            mailHandler: SystemMailHandler())
    }

    private static func otherMail(_ connector: any PasswordSignInConnector, capabilities: BackendCapabilities) -> AccountProvider {
        AccountProvider(
            title: "Other Mail Account", shortName: "IMAP", detail: "iCloud, Yahoo, Fastmail or any IMAP server", systemImage: "server.rack",
            presentation: SignInPresentation(buttonTitle: "Sign In", progressMessage: "Checking the password…", setupProblem: nil),
            signIn: .credentials(connector), capabilities: capabilities)
    }

    private static func hubspot(info: [String: Any]) -> ((String, any LoggedEmails) -> HubspotService)? {
        func value(_ key: String) -> String { (info[key] as? String)?.trimmingCharacters(in: .whitespaces) ?? "" }
        let config = HubspotConfig(clientID: value("HubspotClientID"), clientSecret: value("HubspotClientSecret"))
        guard !config.clientID.isEmpty, !config.clientSecret.isEmpty else { return nil }
        return { mailbox, logged in
            HubspotService(config: config, mailbox: mailbox, logged: logged, openURL: { url in
                Task { @MainActor in NSWorkspace.shared.open(url) }
            })
        }
    }
}
