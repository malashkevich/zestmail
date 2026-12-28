# ZestMail

A native mail client for macOS, written in Swift. One process, a local database, and a direct connection to the mail server: no Node, no browser shell.

![Paper planes fly over the ZestMail logo, flanked by the inbox and an open newsletter about Sicily.](assets/zestmail-inbox.webp)

- **Accounts.** Gmail and Google Workspace through the Gmail API with OAuth; other providers by password through IMAP and SMTP. Several mailboxes at once, one on screen.
- **Mail.** Threads as conversations, compose and reply with a rich-text editor, drafts, attachments, archive, trash, flags, labels and folders. Actions work offline and reach the server later.
- **Search and Smart Inbox.** Local full-text search (SQLite FTS5) topped up from the server, people suggestions, and an inbox that puts important new mail first.
- **HubSpot.** A panel beside a message with the contact, company and deals, and logging a message to the CRM.
- **Desktop.** Notifications with actions, an unread count on the Dock icon, launch at login.

This is a personal project in active development. There are no releases; you build it yourself with your own OAuth credentials.

## Requirements

- macOS 15 or later, Xcode with Swift 6.
- [XcodeGen](https://github.com/yonaskolb/XcodeGen): `brew install xcodegen`.
- A Google Cloud project with the Gmail API enabled and an OAuth client, for Gmail accounts. IMAP accounts need nothing.

## Build

```sh
cd native
cp Local.xcconfig.example Local.xcconfig   # fill in your OAuth client; the file stays out of git
xcodegen generate
open ZestMail.xcodeproj
```

To try the app without any account, run it with the `-fake` argument (a demo mailbox with labels), `-fake-folders` (a demo mailbox with folders) or `-fake-accounts` (two demo mailboxes). The scheme has checkboxes for them.

The core is a Swift package and is tested without Xcode:

```sh
cd native/ZestCore
swift test
```

`Local.xcconfig` holds the OAuth client secrets, and they end up inside the built app. Do not hand a build to anyone it isn't meant for.

### HubSpot (optional)

The HubSpot panel needs an app of your own in HubSpot. Its config is in `hubspot/`:

```sh
npm install -g @hubspot/cli
hs account auth
cd hubspot && hs project upload
hs project open
```

On the page that opens, click the app under Project Components. Copy the client ID and secret from its **Auth** tab to `Local.xcconfig` and rebuild. To connect another HubSpot account, add it on the **Distribution** tab.

## Layout

- `native/ZestCore` — the Swift package: models, MIME parsing, the database, the sync engine, the Gmail and IMAP backends, search, Smart Inbox, HubSpot.
- `native/ZestMail` — the SwiftUI and AppKit application.
- `hubspot` — the config of the HubSpot app: its scopes and redirect address.
- `native/editor` — the message editor (TipTap in a web view). The built bundle is kept in the repository; `npm install && npm run editor` in the root rebuilds it.

## License

MIT, see [LICENSE](LICENSE).
