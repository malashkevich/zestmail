import AppKit
import ZestStore
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Message attachments as tiles under the body: a click opens Quick Look, the arrow button saves, the context
/// menu opens; an attachment can be dragged to Finder or another program.
struct AttachmentStrip: View {
    let attachments: [StoredAttachment]
    @State private var previewURL: URL?
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Hairline()
                .padding(.bottom, 6)
            Text(attachments.count == 1 ? "1 attachment" : "\(attachments.count) attachments")
                .font(Theme.Font.small)
                .foregroundStyle(Theme.Palette.textTertiary)
            TileFlow(spacing: Theme.Space.s) {
                ForEach(attachments) { attachment in
                    AttachmentChip(attachment: attachment,
                                   preview: { attempt { previewURL = try AttachmentFiles.temporaryCopy(of: attachment, readOnly: true) } },
                                   open: { open(attachment) },
                                   save: { save(attachment) })
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .quickLookPreview($previewURL)
        // The strip survives a change of message, a preview of another message's attachment does not.
        .onChange(of: attachments) { previewURL = nil }
        .alert("Couldn’t Access Attachment", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func attempt(_ work: () throws -> Void) {
        do { try work() } catch { errorMessage = error.localizedDescription }
    }

    private func open(_ attachment: StoredAttachment) {
        attempt {
            let url = try AttachmentFiles.temporaryCopy(of: attachment, readOnly: true)
            if !NSWorkspace.shared.open(url) {
                errorMessage = "No app is set to open “\(AttachmentFiles.displayName(attachment))”."
            }
        }
    }

    private func save(_ attachment: StoredAttachment) {
        Task {
            do {
                try await AttachmentFiles.saveAs(attachment)
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// Tiles in rows, wrapped to the next row when the width runs out.
private struct TileFlow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let placed = layout(in: width, subviews: subviews)
        let used = placed.map(\.maxX).max() ?? 0
        return CGSize(width: width.isFinite ? width : used, height: placed.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (subview, frame) in zip(subviews, layout(in: bounds.width, subviews: subviews)) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    private func layout(in width: CGFloat, subviews: Subviews) -> [CGRect] {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for subview in subviews {
            // A tile is never wider than the row.
            let size = subview.sizeThatFits(ProposedViewSize(width: width.isFinite ? width : nil, height: nil))
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return frames
    }
}

private struct AttachmentChip: View {
    let attachment: StoredAttachment
    let preview: () -> Void
    let open: () -> Void
    let save: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: Theme.Space.xs) {
            // Not a Button: it takes the press for itself, and dragging does not start from it.
            HStack(spacing: 10) {
                KindBadge(attachment: attachment)
                VStack(alignment: .leading, spacing: 1) {
                    Text(AttachmentFiles.displayName(attachment))
                        .font(Theme.Font.rowPreview.weight(.semibold))
                        .foregroundStyle(Theme.Palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text(MailFormat.byteCount(attachment.size))
                        .font(.system(size: 11.5))
                        .monospacedDigit()
                        .foregroundStyle(Theme.Palette.textTertiary)
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: preview)
            .onDrag { AttachmentFiles.dragItem(for: attachment) }
            .help("Click to preview, drag to copy")
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction(.default, preview)
            // Seen only under the pointer; the context menu has the same command.
            PlainIconButton(systemImage: "arrow.down.to.line", help: "Save As…",
                            tint: Theme.Palette.textTertiary, action: save)
                .opacity(isHovered ? 1 : 0)
        }
        .padding(.leading, Theme.Space.s)
        .padding(.trailing, 6)
        .padding(.vertical, Theme.Space.s)
        .frame(maxWidth: 216)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.Palette.canvas))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(isHovered ? Theme.Palette.hairlineStrong : Theme.Palette.hairline, lineWidth: 1))
        .shadow(color: isHovered ? Theme.Palette.shadow : .clear, radius: 4, y: 2)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Quick Look", action: preview)
            Button("Open", action: open)
            Button("Save As…", action: save)
        }
    }
}

/// A square with the file extension, tinted by it: every PDF has the same colour.
struct KindBadge: View {
    let attachment: StoredAttachment

    var body: some View {
        let kind = Self.kind(of: attachment)
        let tint = Theme.tint(forName: kind)
        Text(kind)
            .font(.system(size: 9.5, weight: .heavy))
            .tracking(0.3)
            .foregroundStyle(tint)
            .lineLimit(1)
            .frame(width: 34, height: 34)
            .background(RoundedRectangle(cornerRadius: 7).fill(tint.opacity(0.15)))
            .accessibilityHidden(true)
    }

    /// The extension in capitals, at most four letters; "FILE" when there is none.
    private static func kind(of attachment: StoredAttachment) -> String {
        var ext = (attachment.filename as NSString).pathExtension
        if ext.isEmpty {
            ext = UTType(mimeType: attachment.mimeType)?.preferredFilenameExtension ?? ""
        }
        return ext.isEmpty || ext.count > 4 ? "FILE" : ext.uppercased()
    }
}

/// Attachment files. Only copies go outside: another program could change or move a file of the database.
enum AttachmentFiles {
    static func displayName(_ attachment: StoredAttachment) -> String {
        attachment.filename.isEmpty ? "Untitled" : attachment.filename
    }

    /// A file name without path separators and control characters.
    static func safeFilename(_ name: String) -> String {
        let cleaned = name
            .components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters))
            .joined(separator: "_")
            .trimmingCharacters(in: .whitespaces)
        let trimmed = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !trimmed.isEmpty else { return "Attachment" }
        // The file system limit is 255 bytes. Keep the extension: the program is chosen by it.
        guard trimmed.utf8.count > 200 else { return trimmed }
        let ext = (trimmed as NSString).pathExtension
        let suffix = ext.isEmpty || ext.utf8.count > 20 ? "" : ".\(ext)"
        var stem = String(trimmed.dropLast(suffix.count))
        while stem.utf8.count + suffix.utf8.count > 200 { stem.removeLast() }
        return stem + suffix
    }

    /// Asks where to, and saves a copy there.
    @MainActor
    static func saveAs(_ attachment: StoredAttachment) async throws {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = safeFilename(attachment.filename)
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        try await export(attachment.fileURL, to: url)
    }

    /// A copy in a temporary folder (inside the sandbox container) under the name from the message.
    /// - Parameter readOnly: the program that opened the copy will offer to save edits elsewhere instead of
    ///   silently leaving them in a temporary file.
    @MainActor
    static func temporaryCopy(of attachment: StoredAttachment, readOnly: Bool) throws -> URL {
        let folder = temporaryFolder.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appending(path: safeFilename(attachment.filename))
        // On APFS this is a clone: it takes no space and does not depend on the size.
        try FileManager.default.copyItem(at: attachment.fileURL, to: url)
        if readOnly { try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: url.path) }
        return url
    }

    /// Copies of previous launches are erased on first access.
    @MainActor private static let temporaryFolder: URL = {
        let folder = FileManager.default.temporaryDirectory.appending(path: "Attachments", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: folder)
        return folder
    }()

    /// Finder may move the dragged file, so give it a copy.
    @MainActor
    static func dragItem(for attachment: StoredAttachment) -> NSItemProvider {
        guard let url = try? temporaryCopy(of: attachment, readOnly: false) else { return NSItemProvider() }
        let provider = NSItemProvider(object: url as NSURL)
        provider.suggestedName = url.lastPathComponent
        return provider
    }

    /// Save to the place the user chose; an existing file is replaced as a whole.
    @concurrent
    static func export(_ source: URL, to destination: URL) async throws {
        try Data(contentsOf: source, options: .mappedIfSafe).write(to: destination, options: .atomic)
    }

    @MainActor
    static func icon(for attachment: StoredAttachment) -> NSImage {
        let type = UTType(mimeType: attachment.mimeType)
            ?? UTType(filenameExtension: (attachment.filename as NSString).pathExtension)
            ?? .data
        return NSWorkspace.shared.icon(for: type)
    }
}
