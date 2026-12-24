import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers
import ZestCore
import ZestEngine
import ZestMime
import ZestStore

// The open message outside the reader: on paper, in a file, and as it came from the server.
extension MailSession {
    /// The open message is one of several.
    var canPrintConversation: Bool { conversation.isConversation }

    func printMessage(wholeConversation: Bool = false) {
        withOpenMessage { session, id, window in
            let document = try await session.pdf(of: id, wholeConversation: wholeConversation, in: window)
            guard let operation = document.printOperation(for: .shared, scalingMode: .pageScaleDownToFit, autoRotate: true) else { throw MessagePrinter.Failure.notDrawn }
            operation.jobTitle = session.row(for: id)?.subject
            operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
        }
    }

    func exportPDF(wholeConversation: Bool = false) {
        withOpenMessage { session, id, window in
            let name = session.fileName(id)
            let document = try await session.pdf(of: id, wholeConversation: wholeConversation, in: window)
            guard let url = await Self.chooseFile(named: name, type: .pdf, in: window) else { return }
            guard let data = document.dataRepresentation() else { throw MessagePrinter.Failure.notDrawn }
            try data.write(to: url, options: .atomic)
        }
    }

    /// The bytes the server gave, as a file any mail app opens.
    func saveOriginal() {
        withOpenMessage { session, id, window in
            let name = session.fileName(id), original = try await session.original(of: id)
            guard let url = await Self.chooseFile(named: name, type: .emailMessage, in: window) else { return }
            try Data(contentsOf: original, options: .mappedIfSafe).write(to: url, options: .atomic)
        }
    }

    func showSource(headersOnly: Bool = false) {
        withOpenMessage { session, id, _ in
            let file = try await session.original(of: id)
            let subject = session.row(for: id)?.subject ?? ""
            SourceWindows.shared.show(try await MessageSource.read(file, headersOnly: headersOnly), subject: subject, headersOnly: headersOnly)
        }
    }

    // MARK: - Parts, also for the self-check

    func pdf(of id: MessageID, wholeConversation: Bool, in window: NSWindow) async throws -> PDFDocument {
        // As on the screen, without the drafts: those are not part of the correspondence yet.
        let ids = wholeConversation && conversation.isConversation ? conversation.messages.filter { !$0.row.isDraft || $0.id == id }.map(\.id) : [id]
        var pages: [MessagePrinter.Page] = []
        for (index, message) in ids.enumerated() {
            let detail = try await loaded(message)
            let shown = message == reader.header?.id ? reader : conversation.reader(for: message)
            if let page = await MessagePrinter.page(detail, header: MessagePrinter.header(detail),
                                                    allowRemoteImages: shown?.content?.remoteImagesAllowed ?? false, withoutQuote: index > 0) {
                pages.append(page)
            }
        }
        return try await MessagePrinter.pdf(of: pages, in: window)
    }

    func original(of id: MessageID) async throws -> URL {
        guard let body = try await loaded(id).body else { throw EngineError.messageUnavailable }
        return body.rawURL
    }

    /// Asks the server for the body if it is not here yet.
    private func loaded(_ id: MessageID) async throws -> MessageDetail {
        if let detail = try await store.message(id).fetch(), detail.body != nil { return detail }
        try await engine.loadBody(id)
        guard let detail = try await store.message(id).fetch(), detail.body != nil else { throw EngineError.messageUnavailable }
        return detail
    }

    /// The subject without what a file name cannot have.
    func fileName(_ id: MessageID) -> String {
        let subject = row(for: id)?.subject ?? ""
        let clean = subject.map { "/:\\".contains($0) || $0.isNewline ? "-" : $0 }.prefix(80)
        let name = String(clean).trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.controlCharacters))
        return name.isEmpty ? "Message" : name
    }

    private func withOpenMessage(_ action: @escaping @MainActor (MailSession, MessageID, NSWindow) async throws -> Void) {
        guard let id = reader.header?.id else { return showNotice("Open a message first.") }
        guard let window = NSApp.windows.first(where: { $0.isMailWindow && $0.isVisible }), window.attachedSheet == nil else { return NSSound.beep() }
        Task {
            do { try await action(self, id, window) } catch is CancellationError {} catch { showNotice(ErrorText.describe(error)) }
        }
    }

    private static func chooseFile(named name: String, type: UTType, in window: NSWindow) async -> URL? {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name
        return await panel.beginSheetModal(for: window) == .OK ? panel.url : nil
    }
}

/// The same in the "…" menu of the reader.
struct DocumentMenuItems: View {
    let session: MailSession

    var body: some View {
        let isConversation = session.canPrintConversation
        Button("Print…") { session.printMessage() }
        if isConversation { Button("Print Conversation…") { session.printMessage(wholeConversation: true) } }
        Button("Export as PDF…") { session.exportPDF() }
        if isConversation { Button("Export Conversation as PDF…") { session.exportPDF(wholeConversation: true) } }
        Button("Save Original…") { session.saveOriginal() }
        Divider()
        Button("Show All Headers") { session.showSource(headersOnly: true) }
        Button("View Source") { session.showSource() }
    }
}

/// And in the File menu. Never disabled, like the other menu items: what to do is decided when one is chosen.
struct DocumentCommands: View {
    let model: AppModel

    var body: some View {
        Button("Print…") { perform { $0.printMessage() } }
            .keyboardShortcut("p", modifiers: .command)
        Button("Print Conversation…") { perform { $0.printMessage(wholeConversation: true) } }
            .keyboardShortcut("p", modifiers: [.command, .option])
        Button("Export as PDF…") { perform { $0.exportPDF() } }
        Button("Export Conversation as PDF…") { perform { $0.exportPDF(wholeConversation: true) } }
        Button("Save Original…") { perform { $0.saveOriginal() } }
        Divider()
        Button("Show All Headers") { perform { $0.showSource(headersOnly: true) } }
        Button("View Source") { perform { $0.showSource() } }
            .keyboardShortcut("u", modifiers: [.command, .option])
    }

    private func perform(_ action: (MailSession) -> Void) {
        // The open message is not what the user has in mind in a message being written or in the calendar.
        guard let session = model.session, model.section == .mail, NSApp.keyWindow?.isMailWindow == true else { return NSSound.beep() }
        action(session)
    }
}
