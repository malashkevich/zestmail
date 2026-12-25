import AppKit
import Observation
import SwiftUI
import ZestCore
import ZestStore

/// The person beside the open message: the sender, or whoever in the message the user has clicked. It takes the place of the
/// HubSpot panel; without HubSpot it is the only one there.
@Observable @MainActor
final class PersonPanelModel {
    let person: PersonModel
    /// The people in the open message except the user, the sender first.
    private(set) var people: [EmailAddress] = []
    private(set) var selected: EmailAddress?
    /// How much wider the window has to be for the panel to fit. The reader measures it.
    var missingWidth: CGFloat = 0
    private var isOpen: Bool { didSet { settings.set(isOpen, for: .personPanelOpen) } }

    var isShown: Bool { isOpen && missingWidth == 0 }

    /// There is no room in the window: the person is shown in one of their own.
    @ObservationIgnored var showElsewhere: (EmailAddress) -> Void = { _ in }
    @ObservationIgnored private let hubspot: HubspotModel?
    @ObservationIgnored private let settings: MailboxSettings
    @ObservationIgnored private var message: MessageID?

    init(store: Store, hubspot: HubspotModel?, settings: MailboxSettings) {
        person = PersonModel(store: store)
        self.hubspot = hubspot
        self.settings = settings
        isOpen = settings.bool(.personPanelOpen) ?? false
        hubspot?.isCovered = isOpen
        hubspot?.onShow = { [weak self] in self?.isOpen = false; self?.hubspot?.isCovered = false }
    }

    /// The open message.
    func show(_ header: ReaderModel.Header?, isOwn: (EmailAddress) -> Bool) {
        var seen: Set<String> = []
        let all = header.map { $0.row.from + $0.row.to + $0.cc } ?? []
        people = all.filter { !$0.email.isEmpty && !isOwn($0) && seen.insert($0.email.lowercased()).inserted }
        // The same message with new marks: the choice stays.
        if header?.id != message || !people.contains(where: { $0.email == selected?.email }) { selected = people.first }
        message = header?.id
    }

    func select(_ address: EmailAddress) { selected = address }

    /// A click on somebody in the message.
    func open(_ address: EmailAddress) {
        guard setOpen(true) else { return showElsewhere(address) }
        selected = address
    }

    /// - Returns: false if there is no room.
    @discardableResult
    func setOpen(_ open: Bool) -> Bool {
        if open, missingWidth > 0, !HubspotModel.widenWindow(by: missingWidth) { return false }
        isOpen = open
        hubspot?.isCovered = open
        return true
    }

    func toggle() {
        if isShown { close() } else if !setOpen(true) { hubspot?.onNotice("There’s no room for the person. Make the window wider or the other columns narrower.") }
    }

    /// The whole panel goes, not only this side of it.
    func close() {
        setOpen(false)
        if hubspot?.isPanelShown == true { hubspot?.toggle() }
    }
}

/// The names of the panels where a title would be. Only the name of the panel if there is nothing to switch to.
struct PanelTabs: View {
    let session: MailSession
    var isCompact = false

    var body: some View {
        let isPerson = session.person.isShown, hasHubspot = session.hubspot?.status?.isConnected == true
        HStack(spacing: isCompact ? Theme.Space.xxs : Theme.Space.m) {
            if hasHubspot || !isPerson { tab("HubSpot", isSelected: !isPerson) { session.person.setOpen(false) } icon: { HubspotMark(size: 14) } }
            tab("Person", isSelected: isPerson) { session.person.setOpen(true) } icon: { Image(systemName: "person.crop.circle").font(Theme.Font.icon) }
        }
    }

    private func tab(_ title: String, isSelected: Bool, action: @escaping () -> Void, @ViewBuilder icon: () -> some View) -> some View {
        Button(action: action) {
            Group {
                if isCompact {
                    icon().frame(width: 24, height: 24)
                        .background(RoundedRectangle(cornerRadius: Theme.Radius.small).fill(isSelected ? Theme.Palette.field : .clear))
                } else {
                    Text(title).font(Theme.Font.columnTitle).fixedSize()
                }
            }
        }
        .buttonStyle(TextButtonStyle(text: isSelected ? Theme.Palette.textPrimary : Theme.Palette.textTertiary,
                                     litText: isSelected ? Theme.Palette.textPrimary : Theme.Palette.textSecondary))
        .help(title)
        .accessibilityLabel(title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

struct PersonPanel: View {
    let model: AppModel
    let session: MailSession
    let panel: PersonPanelModel
    let header: ReaderModel.Header?

    /// The address book may learn about them while they are on the screen.
    private var contact: AddressBookPerson? { panel.selected.flatMap { model.contacts?.person(with: $0.email) } }

    private struct Shown: Equatable { var address: EmailAddress?, contact: AddressBookPerson? }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Hairline()
            if header == nil {
                note("No Message Selected", "Open a message to see the people in it.")
            } else if panel.selected == nil {
                note(nil, "Only you are in this message.")
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        top.padding(Theme.Space.l)
                        PersonDetails(model: model, person: panel.person, isCompact: true)
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.Palette.inspector)
        .onChange(of: header, initial: true) { _, header in panel.show(header) { session.isOwn($0) } }
        .onChange(of: Shown(address: panel.selected, contact: contact), initial: true) { _, shown in panel.person.show(shown.address, contact: shown.contact) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Person")
    }

    private var titleBar: some View {
        HStack(spacing: Theme.Space.s) {
            PanelTabs(session: session)
            Spacer(minLength: 0)
            if panel.people.count > 1 {
                Menu {
                    ForEach(panel.people, id: \.email) { address in
                        Button { panel.select(address) } label: {
                            if address.email == panel.selected?.email { Label(address.displayName, systemImage: "checkmark") } else { Text(address.displayName) }
                        }
                    }
                } label: {
                    HStack(spacing: Theme.Space.xs) {
                        SenderAvatar(address: panel.selected, size: 24)
                        Image(systemName: "chevron.down").font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.textTertiary)
                    }
                    .contentShape(Rectangle())
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                .help("People in This Message")
                .accessibilityLabel("People in This Message")
            }
            PlainIconButton(systemImage: "sidebar.right", help: ActionHint.text("Hide Person", key: "⇧P")) { panel.close() }
        }
        .padding(.leading, Theme.Space.l)
        .padding(.trailing, 13)
        .frame(height: Theme.Layout.headerHeight)
        .background(WindowDragArea())
    }

    private var top: some View {
        VStack(alignment: .leading, spacing: Theme.Space.m) {
            HStack(spacing: Theme.Space.m) {
                SenderAvatar(address: panel.person.address, size: 40)
                VStack(alignment: .leading, spacing: 2) {
                    Text(panel.person.name).font(Theme.Font.conversationTitle).foregroundStyle(Theme.Palette.textPrimary).lineLimit(2)
                    ForEach(panel.person.emails, id: \.self) { email in
                        if email != panel.person.name {
                            Text(email).font(Theme.Font.small).foregroundStyle(Theme.Palette.textSecondary).lineLimit(1).truncationMode(.middle).help(email)
                        }
                    }
                }
                .textSelection(.enabled)
            }
            PersonActions(model: model, person: panel.person, isCompact: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func note(_ title: String?, _ message: String) -> some View {
        VStack(spacing: 6) {
            if let title { Text(title).font(Theme.Font.smallMedium).foregroundStyle(Theme.Palette.textSecondary) }
            Text(message).font(Theme.Font.small).foregroundStyle(Theme.Palette.textTertiary).multilineTextAlignment(.center)
        }
        .padding(Theme.Space.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The buttons about a person. What only a contact has is with the contact.
struct PersonActions: View {
    let model: AppModel
    let person: PersonModel
    var isCompact = false

    var body: some View {
        let height: CGFloat = isCompact ? 26 : 30, isVIP = model.isVIP(person.emails)
        HStack(spacing: isCompact ? Theme.Space.xs : Theme.Space.s) {
            if isCompact {
                Button("Message", action: write).buttonStyle(SubtleButtonStyle(tint: Theme.Palette.accentText, height: height)).help("New Message")
            } else {
                Button("New Message", action: write).buttonStyle(ZestButtonStyle()).disabled(person.emails.isEmpty)
            }
            Button(isCompact ? "VIP" : isVIP ? "Remove from VIPs" : "Make VIP") { model.setVIP(person.emails, !isVIP) }
                .buttonStyle(SubtleButtonStyle(tint: isCompact && isVIP ? Theme.Palette.flagText : Theme.Palette.textPrimary, height: height))
                .help(isVIP ? "Remove from VIPs" : "Make VIP")
                .accessibilityLabel(isVIP ? "Remove from VIPs" : "Make VIP")
            if person.contact?.isSaved != true {
                Button(isCompact ? "Add" : "Add to Contacts") { model.addToContacts(person) }
                    .buttonStyle(SubtleButtonStyle(height: height))
                    .help("Add to Contacts. The contact stays on this Mac.")
            } else if isCompact, let address = person.address {
                Button { model.showPerson(address) } label: { Image(systemName: "person.crop.circle") }
                    .buttonStyle(SubtleButtonStyle(height: height))
                    .help("Show in Contacts")
                    .accessibilityLabel("Show in Contacts")
            }
            Button { model.searchMail(with: person.emails) } label: {
                // Five words do not fit into the narrowest panel.
                if isCompact { Image(systemName: "magnifyingglass") } else { Text("Search Mail") }
            }
                .buttonStyle(SubtleButtonStyle(height: height))
                .help("Search mail with them")
                .accessibilityLabel("Search Mail")
            PersonPolicyMenu(model: model, emails: person.emails, height: height)
        }
        .fixedSize()
    }

    private func write() { if let address = person.address { model.session?.compose(to: address) } }
}
