import SwiftUI
import ZestStore

/// The splits of one mailbox, on the page of Smart Inbox.
struct SplitSettings: View {
    let session: MailSession

    @State private var editing: InboxSplit?
    @State private var deletion: InboxSplit?

    var body: some View {
        let splits = session.splits
        SettingsSection("Splits", detail: "Tabs over Inbox, each with the conversations a search finds. A conversation is in the first split that finds it; "
                        + "the rest stay in \(SplitsModel.mainTitle).") {
            ForEach(splits.splits) { split in row(split) }
            Button("New Split…") { editing = InboxSplit(name: "", query: "") }
                .settingsButton()
                .settingsRow()
        }
        .sheet(item: $editing) { split in SplitEditor(session: session, split: split, opensNew: false) { editing = nil } }
        .modifier(SplitDeletionAlert(splits: splits, split: $deletion))
    }

    private func row(_ split: InboxSplit) -> some View {
        let splits = session.splits
        return HStack(spacing: Theme.Space.m) {
            SplitIcon(split: split)
                .frame(width: 26, height: 26)
                .background(Circle().fill(Theme.Palette.field))
            VStack(alignment: .leading, spacing: 1) {
                Text(split.name).font(Theme.Font.body).foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                Text(splits.problems[split.id] ?? split.query + (split.notifies ? "" : " · no notifications"))
                    .font(Theme.Font.small)
                    .foregroundStyle(splits.problems[split.id] == nil ? Theme.Palette.textSecondary : Theme.Palette.flagText)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(split.query)
            }
            Spacer(minLength: Theme.Space.s)
            HStack(spacing: 0) {
                PlainIconButton(systemImage: "chevron.up", help: "Move Up", isEnabled: splits.canMove(split.id, by: -1), tint: Theme.Palette.textTertiary) {
                    splits.move(split.id, by: -1)
                }
                PlainIconButton(systemImage: "chevron.down", help: "Move Down", isEnabled: splits.canMove(split.id, by: 1), tint: Theme.Palette.textTertiary) {
                    splits.move(split.id, by: 1)
                }
            }
            Button("Edit…") { editing = split }.settingsButton()
            PlainIconButton(systemImage: "xmark", help: "Delete Split: \(split.name)", tint: Theme.Palette.textTertiary) { deletion = split }
                .padding(.trailing, -6)
        }
        .frame(height: 50)
    }
}
