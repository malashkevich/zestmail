import QuickLook
import SwiftUI
import ZestCore
import ZestStore

/// What the user shares with a person: numbers, the note, conversations, files and meetings. The same in the contacts window
/// and beside an open message, where it is narrow (`isCompact`).
struct PersonDetails: View {
    let model: AppModel
    let person: PersonModel
    let isCompact: Bool

    private static let compactRows = 4, rows = 6

    var body: some View {
        VStack(alignment: .leading, spacing: isCompact ? 0 : SettingsLayout.sectionSpacing) {
            if let summary = person.summary { PersonNumbers(summary: summary, isCompact: isCompact) }
            PersonSection(title: "Note", isCompact: isCompact) {
                PersonNote(person: person)
                    // A field of its own for each person: what is typed must not move to the next one.
                    .id(person.emails)
            }
            conversations
            PersonFileList(model: model, person: person, isCompact: isCompact, limit: isCompact ? Self.compactRows : Self.rows)
                .id(person.emails)
            meetings
        }
    }

    @ViewBuilder private var conversations: some View {
        let limit = isCompact ? Self.compactRows : Self.rows, count = person.summary?.conversationCount ?? 0
        PersonSection(title: "Conversations", count: count,
                      action: count > limit ? ("Show All", { model.searchMail(with: person.emails) }) : nil, isCompact: isCompact) {
            if let found = person.conversations {
                if found.isEmpty { PersonEmpty("Nothing in the mail on this Mac.") }
                ForEach(found.prefix(limit)) { conversation in
                    PersonRow(title: conversation.row.subject.isEmpty ? "(No subject)" : conversation.row.subject,
                              detail: [mailbox(conversation.accountID), conversation.row.preview].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " · "),
                              trailing: MailFormat.listDate(conversation.row.date), isCompact: isCompact) { model.open(conversation) }
                }
            }
        }
    }

    @ViewBuilder private var meetings: some View {
        if let meetings = person.meetings, !meetings.isEmpty {
            PersonSection(title: "Meetings", isCompact: isCompact) {
                ForEach(meetings.upcoming.prefix(3)) { meeting($0, isPast: false) }
                ForEach(meetings.past.prefix(3)) { meeting($0, isPast: true) }
            }
        }
    }

    private func meeting(_ event: EventOccurrence, isPast: Bool) -> some View {
        let day = event.start.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated))
        let time = event.isAllDay ? "all day" : event.start.formatted(date: .omitted, time: .shortened)
        return PersonRow(title: event.title.isEmpty ? "(No title)" : event.title,
                         detail: [day + ", " + time, mailbox(event.account)].compactMap(\.self).joined(separator: " · "),
                         trailing: isPast ? "Past" : event.start <= Date() ? "Now" : nil, isDimmed: isPast, isCompact: isCompact) {
            model.showMainWindow()
            model.showInCalendar(event)
        }
    }

    /// Only when there are several to tell apart.
    private func mailbox(_ account: AccountID) -> String? {
        model.sessions.count > 1 ? model.sessions.first { $0.accountID == account }?.name.text : nil
    }
}

// MARK: - Parts

/// Rows under a heading. Wide, it looks like the sections of the settings; narrow, like those of the HubSpot panel.
struct PersonSection<Content: View>: View {
    let title: String
    var count = 0
    var action: (title: String, run: () -> Void)?
    let isCompact: Bool
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if isCompact { Hairline() }
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                Text(title)
                    .font(isCompact ? Theme.Font.sectionTitle : Theme.Font.settingsHeading)
                    .foregroundStyle(isCompact ? Theme.Palette.textSecondary : Theme.Palette.textPrimary)
                    .accessibilityAddTraits(.isHeader)
                if count > 0 { Text(count.formatted()).font(Theme.Font.count).foregroundStyle(Theme.Palette.textTertiary) }
                Spacer(minLength: 0)
                if let action {
                    Button(action.title, action: action.run)
                        .buttonStyle(.plain)
                        .font(Theme.Font.smallMedium)
                        .foregroundStyle(Theme.Palette.accentText)
                }
            }
            .padding(.horizontal, isCompact ? Theme.Space.l : 0)
            .padding(.top, isCompact ? Theme.Space.m : 0)
            .padding(.bottom, Theme.Space.xs)
            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    row.padding(.horizontal, isCompact ? Theme.Space.l : 0)
                    if !isCompact, row.id != rows.last?.id { Hairline() }
                }
            }
            if isCompact { Spacer().frame(height: Theme.Space.s) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct PersonEmpty: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(Theme.Font.small)
            .foregroundStyle(Theme.Palette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.vertical, Theme.Space.xs)
    }
}

private struct PersonRow: View {
    let title: String
    let detail: String
    var trailing: String?
    var isDimmed = false
    let isCompact: Bool
    let open: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: open) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.m) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(Theme.Font.bodyMedium)
                        .foregroundStyle(isDimmed ? Theme.Palette.textSecondary : Theme.Palette.textPrimary)
                    if !detail.isEmpty { Text(detail).font(Theme.Font.small).foregroundStyle(Theme.Palette.textSecondary) }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
                if let trailing { Text(trailing).font(Theme.Font.meta).foregroundStyle(Theme.Palette.textTertiary).fixedSize() }
            }
            .padding(.vertical, isCompact ? 6 : Theme.Space.s + Theme.Space.xxs)
            .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(isHovered ? Theme.Palette.hover : .clear)
                .padding(.horizontal, -Theme.Space.s))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct PersonNumbers: View {
    let summary: PersonSummary
    let isCompact: Bool

    var body: some View {
        if let first = summary.firstDate, let last = summary.lastDate {
            PersonSection(title: "At a Glance", isCompact: isCompact) {
                row("Messages", "\(summary.received.formatted()) from them, \(summary.sent.formatted()) from you")
                row("Last", MailFormat.listDate(last), help: MailFormat.fullDate(last))
                row("First on this Mac", first.formatted(date: .abbreviated, time: .omitted), help: "Older mail may be only on the server.")
                if let time = summary.theirReplyTime { row("They usually reply in", Self.text(time), help: Self.median) }
                if let time = summary.ownReplyTime { row("You usually reply in", Self.text(time), help: Self.median) }
            }
        }
    }

    private static let median = "Half of the replies on this Mac came faster."

    private func row(_ title: String, _ value: String, help: String = "") -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
            Text(title).foregroundStyle(Theme.Palette.textSecondary)
            Spacer(minLength: 0)
            Text(value).foregroundStyle(Theme.Palette.textPrimary).multilineTextAlignment(.trailing)
        }
        .font(isCompact ? Theme.Font.small : Theme.Font.body)
        .padding(.vertical, isCompact ? 3 : Theme.Space.s)
        .help(help)
        .accessibilityElement(children: .combine)
    }

    private static func text(_ time: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.unitsStyle = .full
        formatter.maximumUnitCount = 1
        formatter.allowedUnits = [.day, .hour, .minute]
        return time < 60 ? "a minute" : formatter.string(from: time) ?? ""
    }
}

/// Saved a moment after the last key, and when the view goes away.
private struct PersonNote: View {
    let person: PersonModel

    @State private var text = ""
    /// nil: nothing typed that is not saved.
    @State private var unsaved: String?
    @State private var saving: Task<Void, Never>?
    /// Whose note this is, as it was when the typing began.
    @State private var emails: [String] = []
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Space.xs) {
            TextField("Note", text: $text, prompt: Text("Only you can see it").foregroundStyle(Theme.Palette.textTertiary), axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...8)
                .font(Theme.Font.body)
                .foregroundStyle(Theme.Palette.textPrimary)
                .focused($isFocused)
                .padding(.horizontal, Theme.Space.s + Theme.Space.xxs)
                .padding(.vertical, 6)
                .settingsField(isFocused: isFocused)
                .accessibilityLabel("Note")
            if isFocused {
                Text("Stays on this Mac. The same in all your mailboxes.").font(Theme.Font.caption).foregroundStyle(Theme.Palette.textTertiary)
            }
        }
        .padding(.vertical, Theme.Space.xs)
        .onAppear { emails = person.emails }
        .onChange(of: person.note, initial: true) { _, note in
            // Not under the user's hands.
            if unsaved == nil, let note, note != text { text = note }
        }
        .onChange(of: text) { _, new in
            guard isFocused, new != person.note ?? "" else { return }
            unsaved = new
            saving?.cancel()
            saving = Task {
                try? await Task.sleep(for: .milliseconds(600))
                if !Task.isCancelled { save() }
            }
        }
        .onChange(of: isFocused) { _, focused in if !focused { save() } }
        .onDisappear { save() }
    }

    private func save() {
        saving?.cancel()
        guard let new = unsaved else { return }
        unsaved = nil
        // The panel may be showing somebody else already.
        person.saveNote(new, of: emails, contact: person.emails == emails ? person.contact?.primary : nil)
    }
}

private struct PersonFileList: View {
    let model: AppModel
    let person: PersonModel
    let isCompact: Bool
    let limit: Int

    @State private var showsAll = false
    @State private var previewURL: URL?
    @State private var problem: String?

    var body: some View {
        if let files = person.files, files.count > 0 || files.messagesNotDownloaded > 0 {
            PersonSection(title: "Files", count: files.count,
                          action: files.files.count > limit ? (showsAll ? "Show Fewer" : "Show All", { showsAll.toggle() }) : nil, isCompact: isCompact) {
                ForEach(showsAll ? files.files[...] : files.files.prefix(limit)) { file in
                    PersonFileRow(file: file, isCompact: isCompact, preview: { attempt { previewURL = try AttachmentFiles.temporaryCopy(of: file.attachment, readOnly: true) } },
                                  save: { Task { do { try await AttachmentFiles.saveAs(file.attachment) } catch { problem = error.localizedDescription } } },
                                  open: { model.open(file.messageID, in: file.accountID) })
                }
                if showsAll, files.count > files.files.count { PersonEmpty("The latest \(files.files.count) of \(files.count).") }
                if files.messagesNotDownloaded > 0 {
                    PersonEmpty(files.messagesNotDownloaded == 1 ? "1 more message has files that aren’t downloaded yet."
                                : "\(files.messagesNotDownloaded.formatted()) more messages have files that aren’t downloaded yet.")
                }
            }
            .quickLookPreview($previewURL)
            .alert("Couldn’t Access Attachment", isPresented: Binding { problem != nil } set: { if !$0 { problem = nil } }) {} message: { Text(problem ?? "") }
        }
    }

    private func attempt(_ work: () throws -> Void) {
        do { try work() } catch { problem = error.localizedDescription }
    }
}

private struct PersonFileRow: View {
    let file: PersonFile
    let isCompact: Bool
    let preview: () -> Void
    let save: () -> Void
    let open: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: Theme.Space.s) {
            Button(action: preview) {
                HStack(spacing: 10) {
                    KindBadge(attachment: file.attachment)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(AttachmentFiles.displayName(file.attachment))
                            .font(Theme.Font.bodyMedium)
                            .foregroundStyle(Theme.Palette.textPrimary)
                            .truncationMode(.middle)
                        Text("\(file.isReceived ? "From them" : "From you") · \(MailFormat.listDate(file.date)) · \(MailFormat.byteCount(file.attachment.size))")
                            .font(Theme.Font.small)
                            .foregroundStyle(Theme.Palette.textSecondary)
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Quick Look")
            // Seen only under the pointer; the context menu has the same commands.
            if isHovered {
                PlainIconButton(systemImage: "envelope", help: "Open Message", tint: Theme.Palette.textTertiary, action: open)
                PlainIconButton(systemImage: "arrow.down.to.line", help: "Save As…", tint: Theme.Palette.textTertiary, action: save)
            }
        }
        .padding(.vertical, isCompact ? Theme.Space.xs : Theme.Space.s)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("Quick Look", action: preview)
            Button("Save As…", action: save)
            Button("Open Message", action: open)
        }
    }
}
