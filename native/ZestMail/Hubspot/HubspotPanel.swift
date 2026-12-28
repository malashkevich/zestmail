import AppKit
import ZestCore
import ZestHubspot
import ZestStore
import SwiftUI

/// HubSpot beside the open message: what the message is logged to, who the people in it are, their company and
/// deals. One flat surface: sections are divided by hairlines, nothing sits in a card.
struct HubspotPanel: View {
    let session: MailSession
    let hubspot: HubspotModel
    let header: ReaderModel.Header?
    let content: ReaderModel.Content?

    @State private var isMenuHovered = false

    private struct Shown: Equatable { var message: MessageID?, isLoaded: Bool, isReady: Bool }

    private var isReady: Bool { hubspot.status?.isReady == true }

    var body: some View {
        VStack(spacing: 0) {
            titleBar
            Hairline()
            if isReady {
                message
            } else {
                ConnectView(hubspot: hubspot)
            }
        }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(Theme.Palette.inspector)
        .onChange(of: Shown(message: header?.id, isLoaded: content != nil, isReady: hubspot.status?.isReady == true), initial: true) {
            hubspot.show(header, content?.message)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("HubSpot")
    }

    private var titleBar: some View {
        // In a narrow panel the button's own mark says HubSpot well enough.
        ViewThatFits(in: .horizontal) {
            titleBar(showsTitle: true)
            if showsLog { titleBar(showsTitle: false) }
        }
        .frame(height: Theme.Layout.headerHeight)
        .background(WindowDragArea())
    }

    private var showsLog: Bool { isReady && header != nil && hubspot.open != nil }

    private func titleBar(showsTitle: Bool) -> some View {
        HStack(spacing: Theme.Space.s) {
            PanelTabs(session: session, isCompact: !showsTitle)
            if showsLog { MessageLogButton(hubspot: hubspot).fixedSize() }
            if isReady, header != nil, hubspot.people.count > 1 {
                // The frame takes the free room, so the switcher is offered all of it before it falls back.
                PeopleSwitcher(hubspot: hubspot).frame(maxWidth: .infinity, alignment: .trailing)
            } else {
                Spacer(minLength: 0)
            }
            HStack(spacing: Theme.Space.xxs) {
                if let status = hubspot.status, status.isConnected {
                    Menu {
                        Text(status.hubDomain ?? status.portalID.map { "Account \($0)" } ?? "HubSpot")
                        if let user = status.user { Text(user) }
                        Divider()
                        Button("Disconnect") { Task { await hubspot.disconnect() } }
                    } label: {
                        Image(systemName: "ellipsis").font(Theme.Font.icon).foregroundStyle(Theme.Palette.textSecondary)
                            .frame(width: HubspotStyle.iconButton, height: HubspotStyle.iconButton)
                            .background(RoundedRectangle(cornerRadius: HubspotStyle.radius)
                                .fill(isMenuHovered ? Theme.Palette.hover : Color.clear))
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
                    .trackingHover($isMenuHovered)
                    .help("HubSpot Connection")
                    .accessibilityLabel("HubSpot Connection")
                }
                FlatIconButton(systemImage: "sidebar.right", help: ActionHint.text("Hide HubSpot", key: "⇧H")) { hubspot.toggle() }
            }
        }
        .padding(.leading, Theme.Space.l)
        .padding(.trailing, 10)
    }

    @ViewBuilder private var message: some View {
        if header == nil {
            PanelNote(title: "No Message Selected", message: "Open a message to see the people in it.", fills: true) {}
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let person = hubspot.selected {
                        PersonView(session: session, hubspot: hubspot, address: person)
                    } else {
                        PanelNote(message: hubspot.leavesOutPeople ? "HubSpot isn’t shown for the people in this message."
                                  : "Only you are in this message.") {}
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

// MARK: - Style

/// What the panel and its picker share and Theme has no token for.
enum HubspotStyle {
    /// Buttons, tiles and hover fills. The design asks for 7; this is the nearest radius in Theme.
    static let radius = Theme.Radius.medium
    static let iconButton: CGFloat = 30
    static let buttonHeight: CGFloat = 26
    /// The label column of the property list.
    static let labelWidth: CGFloat = 88

    static let text = Font.system(size: 12.5, weight: .regular)
    static let textStrong = Font.system(size: 12.5, weight: .semibold)
    static let meta = Font.system(size: 11.5, weight: .regular)
    static let metaMedium = Font.system(size: 11.5, weight: .medium)
    static let head = Font.system(size: 11.5, weight: .semibold)
    static let name = Font.system(size: 16, weight: .semibold)
    static let rowTitle = Font.system(size: 13, weight: .semibold)
    static let amount = Font.system(size: 13, weight: .semibold).monospacedDigit()
    static let button = Font.system(size: 12, weight: .semibold)
}

/// The small raised button of the panel. `prominent` is the lime one, for the action that commits.
struct HubspotSmallButtonStyle: ButtonStyle {
    var prominent = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, prominent: prominent)
    }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let prominent: Bool
        @State private var isHovered = false
        @Environment(\.isEnabled) private var isEnabled

        var body: some View {
            configuration.label
                .font(HubspotStyle.button)
                .foregroundStyle(prominent ? Theme.Palette.onZest : Theme.Palette.textPrimary)
                .lineLimit(1)
                .padding(.horizontal, 10)
                .frame(height: HubspotStyle.buttonHeight)
                .background(RoundedRectangle(cornerRadius: HubspotStyle.radius).fill(fill)
                    .motion(Motion.quick, value: configuration.isPressed))
                .overlay {
                    if !prominent {
                        RoundedRectangle(cornerRadius: HubspotStyle.radius).strokeBorder(Theme.Palette.hairlineStrong, lineWidth: 1)
                    }
                }
                .opacity(isEnabled ? 1 : 0.5)
                .motion(Motion.quick, value: isEnabled)
                .contentShape(Rectangle())
                .trackingHover($isHovered)
        }

        private var fill: Color {
            let isPressed = isEnabled && configuration.isPressed, isLit = isEnabled && isHovered
            if prominent { return isPressed ? Theme.Palette.zest.opacity(0.82) : isLit ? Theme.Palette.zestHover : Theme.Palette.zest }
            return isPressed ? Theme.Palette.pressed : isLit ? Theme.Palette.controlHover : Theme.Palette.control
        }
    }
}

/// A flat square icon button: no border, a fill on hover.
private struct FlatIconButton: View {
    let systemImage: String
    let help: String
    /// What VoiceOver reads when it isn't the tooltip.
    var label: String?
    var size: CGFloat = HubspotStyle.iconButton
    var tint: Color = Theme.Palette.textSecondary
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(Theme.Font.icon)
                .frame(width: size, height: size)
        }
        .buttonStyle(FlatButtonStyle(radius: HubspotStyle.radius, text: tint))
        .help(help)
        .accessibilityLabel(label ?? help)
    }
}

/// A centred note: an empty state, an error, something to connect.
private struct PanelNote<Actions: View>: View {
    var title: String?
    var message: String?
    /// Takes the whole panel instead of its own height.
    var fills = false
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 6) {
            if let title {
                Text(title).font(HubspotStyle.textStrong).foregroundStyle(Theme.Palette.textSecondary)
            }
            if let message {
                Text(message).font(HubspotStyle.text).foregroundStyle(Theme.Palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            actions
        }
        .multilineTextAlignment(.center)
        .padding(.horizontal, Theme.Space.xl)
        .padding(.vertical, fills ? Theme.Space.xl : Theme.Space.xxl)
        .frame(maxWidth: .infinity, maxHeight: fills ? .infinity : nil)
    }
}

// MARK: - Connecting

private struct ConnectView: View {
    let hubspot: HubspotModel

    var body: some View {
        let again = hubspot.status?.needsReconnect == true
        PanelNote(
            title: again ? "Connect HubSpot Again" : "Connect HubSpot",
            message: again
                ? "HubSpot stopped accepting this connection, or ZestMail now needs a little more access."
                : "See the people you write with, their company and deals beside each message, and log mail. Nothing goes to HubSpot until you ask.",
            fills: true
        ) {
            if let error = hubspot.connectError {
                Text(error).font(HubspotStyle.text).foregroundStyle(Theme.Palette.danger).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if hubspot.isConnecting {
                ProgressView().controlSize(.small).padding(.top, Theme.Space.s)
                Text("Continue in your browser…").font(HubspotStyle.text).foregroundStyle(Theme.Palette.textTertiary)
                Button("Cancel") { hubspot.cancelConnecting() }.buttonStyle(HubspotSmallButtonStyle()).padding(.top, Theme.Space.s)
            } else {
                Button(again ? "Connect Again" : "Connect") { hubspot.connect() }.buttonStyle(HubspotSmallButtonStyle())
                    .padding(.top, Theme.Space.s)
            }
        }
    }
}

// MARK: - The message

/// Whether the message is in HubSpot, as one small button: "Log" with a grey mark, then "Logged" in HubSpot's orange.
/// A click picks the records either way; which ones they are is in the tooltip.
private struct MessageLogButton: View {
    let hubspot: HubspotModel
    @State private var isPicking = false

    private var isSaving: Bool { hubspot.open.map { hubspot.saving.contains($0.id) } ?? false }

    var body: some View {
        button
            // The picker belongs to the message it was opened for.
            .onChange(of: hubspot.open?.id) { isPicking = false }
    }

    @ViewBuilder private var button: some View {
        switch hubspot.messageStatus {
        case .loading:
            LogButton(title: "Log", isBusy: true, help: "Checking HubSpot…") {}
        case let .failed(reason):
            LogButton(title: "Try Again", help: "Couldn’t check whether the message is in HubSpot. \(reason)") { hubspot.retryMessage() }
        case let .loaded(status):
            let logged = status.logged
            LogButton(title: logged == nil ? "Log" : "Logged", isLogged: logged != nil, isBusy: isSaving,
                      help: isSaving ? "Saving to HubSpot…" : logged.map(Self.help) ?? "Log to HubSpot…") { isPicking = true }
                .popover(isPresented: $isPicking, arrowEdge: .bottom) {
                    AssociationPicker(hubspot: hubspot, initial: logged?.records ?? status.suggestions, suggestions: status.suggestions,
                                      saveLabel: logged == nil ? "Log to HubSpot" : "Save", requiresRecords: logged == nil,
                                      url: logged?.url) { isPicking = false }
                }
                // The answer to saving. What is known about another message is no answer.
                .motion(Motion.confirm, value: logged != nil)
                .id(hubspot.open?.id)
        }
    }

    private static func help(_ logged: CrmLogged) -> String {
        logged.records.isEmpty ? "Logged, but not associated with any record. Click to add some."
            : "Logged to:\n" + logged.records.map(\.label).joined(separator: "\n")
    }
}

/// The colour of the mark is the status.
private struct LogButton: View {
    let title: String
    var isLogged = false
    var isBusy = false
    let help: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: HubspotStyle.radius), isLit = isHovered && !isBusy
        Button(action: action) {
            HStack(spacing: 5) {
                Group {
                    if isBusy {
                        ProgressView().controlSize(.mini)
                    } else {
                        HubspotMark(size: 13).foregroundStyle(isLogged ? Theme.Palette.hubspot : Theme.Palette.textTertiary)
                    }
                }
                .frame(width: 14)
                Text(title).lineLimit(1)
                if isLogged { Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).transition(.mark) }
            }
            .font(HubspotStyle.button)
            .foregroundStyle(isLogged ? Theme.Palette.hubspotText : isBusy ? Theme.Palette.textSecondary : Theme.Palette.textPrimary)
            .padding(.horizontal, Theme.Space.s)
            .frame(height: HubspotStyle.buttonHeight)
            .background(shape.fill(isLogged ? (isLit ? Theme.Palette.hubspotHover : Theme.Palette.hubspotSoft)
                : (isLit ? Theme.Palette.controlHover : Theme.Palette.control)))
            .overlay(shape.strokeBorder(isLogged ? Theme.Palette.hubspotEdge : Theme.Palette.hairlineStrong, lineWidth: 1))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .trackingHover($isHovered)
        .help(help)
        .accessibilityLabel(title == "Log" ? "Log to HubSpot" : title)
        .accessibilityHint(help)
    }
}

extension CrmRecordType {
    var icon: String {
        switch self {
        case .contacts: "person"
        case .companies: "building.2"
        case .deals: "briefcase"
        }
    }

    var title: String {
        switch self {
        case .contacts: "Contacts"
        case .companies: "Companies"
        case .deals: "Deals"
        }
    }
}

// MARK: - People

/// The people of the message in the title bar: overlapping avatars, or a menu when they don't fit.
private struct PeopleSwitcher: View {
    let hubspot: HubspotModel

    private static let size: CGFloat = 24

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: -5) {
                ForEach(hubspot.people, id: \.email) { address in
                    PersonButton(hubspot: hubspot, address: address, size: Self.size)
                }
            }
            .padding(.horizontal, 2)
            menu
        }
    }

    private var menu: some View {
        Menu {
            ForEach(hubspot.people, id: \.email) { address in
                Button { hubspot.select(address) } label: {
                    if address == hubspot.selected {
                        Label(address.displayName, systemImage: "checkmark")
                    } else {
                        Text(address.displayName)
                    }
                }
            }
        } label: {
            HStack(spacing: Theme.Space.xs) {
                if let shown = hubspot.selected ?? hubspot.people.first { SenderAvatar(address: shown, size: Self.size) }
                Image(systemName: "chevron.down").font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.textTertiary)
            }
            .contentShape(Rectangle())
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize()
        .help("People in This Message")
        .accessibilityLabel("People in This Message")
    }
}

private struct PersonButton: View {
    let hubspot: HubspotModel
    let address: EmailAddress
    let size: CGFloat

    @State private var isHovered = false

    var body: some View {
        let isSelected = address == hubspot.selected
        Button { hubspot.select(address) } label: {
            SenderAvatar(address: address, size: size)
                .opacity(isSelected || isHovered ? 1 : 0.55)
                // An opaque ring of the panel colour, so the neighbour doesn't show through.
                .background(Circle().fill(Theme.Palette.inspector).padding(-2))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .zIndex(isSelected || isHovered ? 1 : 0)
        .trackingHover($isHovered)
        .motion(Motion.quick, value: isSelected)
        .help(MailFormat.fullAddress(address))
        .accessibilityLabel(address.displayName)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// The company's logo from HubSpot, on white as logos are drawn for. Until it's there, or without one, the first letter.
private struct CompanyLogo: View {
    let hubspot: HubspotModel
    let company: CrmCompany
    var size: CGFloat = 32
    /// Off for the badge on an avatar: it appears only with the picture.
    var showsInitial = true

    var body: some View {
        let image = company.logoURL.flatMap { hubspot.logos[$0] }, shape = RoundedRectangle(cornerRadius: size * 0.25)
        let tint = Theme.avatarTint(forName: company.domain ?? company.name)
        ZStack {
            if let image {
                shape.fill(.white)
                Image(nsImage: image).resizable().interpolation(.high).scaledToFit().padding(size * 0.1)
            } else if showsInitial {
                shape.fill(tint.fill)
                Text(company.name.first.map { String($0).uppercased() } ?? "?")
                    .font(.system(size: size * 0.4, weight: .semibold)).foregroundStyle(tint.text)
            }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay { if image != nil { shape.strokeBorder(Theme.Palette.hairline, lineWidth: 1) } }
        .accessibilityHidden(true)
        .task(id: company.logoURL) { await hubspot.loadLogo(company) }
    }
}

/// One person as HubSpot knows them.
private struct PersonView: View {
    let session: MailSession
    let hubspot: HubspotModel
    let address: EmailAddress

    var body: some View {
        let person = hubspot.person.value, contact = person?.contact
        let companies = person.map { hubspot.ownDomains.othersFirst($0.companies, domain: \.domain) } ?? []
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: Theme.Space.l) {
                // Who: always shown, from the message until HubSpot answers.
                who(contact, companies: companies)
                switch hubspot.person {
                case .loading:
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(.vertical, Theme.Space.s)
                case let .failed(reason):
                    PanelNote(message: reason) {
                        Button("Try Again") { hubspot.retryPerson() }.buttonStyle(HubspotSmallButtonStyle()).padding(.top, Theme.Space.s)
                    }
                case .loaded:
                    if let contact { details(contact) } else { create }
                }
            }
            .padding(Theme.Space.l)
            .frame(maxWidth: .infinity, alignment: .leading)

            if case let .loaded(person) = hubspot.person, contact != nil {
                if !person.deals.isEmpty {
                    Hairline()
                    deals(person.deals)
                }
                if !companies.isEmpty {
                    Hairline()
                    self.companies(companies)
                }
            }
        }
    }

    private func who(_ contact: CrmContact?, companies: [CrmCompany]) -> some View {
        HStack(spacing: Theme.Space.m) {
            SenderAvatar(address: address, size: 44)
                .overlay(alignment: .bottomTrailing) {
                    // Whom they work for. Without a logo there's nothing to add to the initials.
                    if let company = companies.first, company.logoURL != nil {
                        CompanyLogo(hubspot: hubspot, company: company, size: 20, showsInitial: false).offset(x: 4, y: 4)
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(contact?.name ?? address.displayName).font(HubspotStyle.name).foregroundStyle(Theme.Palette.textPrimary)
                    .lineLimit(2)
                let subtitle = [contact?.jobTitle, contact?.company ?? companies.first?.name].compactMap { $0 }.joined(separator: " · ")
                if contact != nil, !subtitle.isEmpty {
                    Text(subtitle).font(HubspotStyle.text).foregroundStyle(Theme.Palette.textSecondary).lineLimit(2)
                }
            }
            .textSelection(.enabled)
            Spacer(minLength: 0)
            if let url = contact?.url {
                FlatIconButton(systemImage: "arrow.up.right", help: "Open in HubSpot", tint: Theme.Palette.textTertiary) {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    private var create: some View {
        let isCreating = hubspot.creating.contains(address.email.lowercased())
        return PanelNote(message: "\(address.email) isn’t in HubSpot yet.") {
            Button("Create Contact") { hubspot.createContact(address) }
                .buttonStyle(HubspotSmallButtonStyle())
                .disabled(isCreating)
                .padding(.top, Theme.Space.s)
        }
    }

    private func details(_ contact: CrmContact) -> some View {
        let email = contact.email.isEmpty ? address.email : contact.email
        return VStack(alignment: .leading, spacing: 9) {
            Button { session.compose(to: EmailAddress(name: contact.name, email: email)) } label: {
                Field(label: "Email", value: email, tint: Theme.Palette.accentText)
            }
            .buttonStyle(FlatButtonStyle(overhang: Theme.Space.xs))
            .help("Write to \(contact.name)")
            if let phone = contact.phone {
                if let url = URL(string: "tel:" + phone.filter { !$0.isWhitespace }) {
                    Button { NSWorkspace.shared.open(url) } label: { Field(label: "Phone", value: phone, tint: Theme.Palette.accentText) }
                        .buttonStyle(FlatButtonStyle(overhang: Theme.Space.xs))
                } else {
                    Field(label: "Phone", value: phone)
                }
            }
            if let stage = contact.lifecycleStage { Field(label: "Lifecycle", value: stage, dot: Self.tone(stage)) }
            if let status = contact.leadStatus { Field(label: "Lead status", value: status, dot: Self.tone(status)) }
            if let owner = contact.owner { Field(label: "Owner", value: owner) }
            if let date = contact.lastContacted { Field(label: "Last contacted", value: Self.day(date)) }
        }
    }

    private func deals(_ deals: [CrmDeal]) -> some View {
        PanelBlock("Deals", count: deals.count) {
            ForEach(deals) { deal in
                if deal.id != deals.first?.id { Hairline() }
                LinkRow(url: deal.url, inset: 10) {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text(deal.name).font(HubspotStyle.rowTitle).foregroundStyle(Theme.Palette.textPrimary).lineLimit(2)
                            Spacer(minLength: 0)
                            if let amount = deal.amount {
                                Text(amount.formatted(.currency(code: deal.currency ?? "USD").precision(.fractionLength(0))))
                                    .font(HubspotStyle.amount).foregroundStyle(Theme.Palette.textPrimary).fixedSize()
                            }
                        }
                        // HubSpot gives the stage's name, not its place in the pipeline, so only a closed deal
                        // has a bar: all of it won, or all of it lost.
                        if deal.closed {
                            StageBar(tint: deal.won ? Theme.Palette.accent : Theme.Palette.danger).padding(.top, 2)
                        }
                        if deal.stage != nil || deal.closeDate != nil {
                            HStack(alignment: .firstTextBaseline, spacing: Theme.Space.s) {
                                if let stage = deal.stage {
                                    Text(stage).font(HubspotStyle.metaMedium)
                                        .foregroundStyle(deal.won ? Theme.Palette.accentText : Theme.Palette.textSecondary).lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                if let date = deal.closeDate {
                                    Text("\(deal.closed ? "Closed" : "Closes") \(Self.day(date))").font(HubspotStyle.meta)
                                        .foregroundStyle(Theme.Palette.textTertiary).lineLimit(1).fixedSize()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    private func companies(_ companies: [CrmCompany]) -> some View {
        PanelBlock(companies.count > 1 ? "Companies" : "Company", count: companies.count > 1 ? companies.count : nil) {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(companies) { company in
                    LinkRow(url: company.url, inset: 6) {
                        HStack(spacing: 10) {
                            CompanyLogo(hubspot: hubspot, company: company)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(company.name).font(HubspotStyle.rowTitle).foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                                if let domain = company.domain {
                                    Text(domain).font(HubspotStyle.meta).foregroundStyle(Theme.Palette.textTertiary).lineLimit(1)
                                }
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "arrow.up.right").font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.textTertiary)
                                .accessibilityHidden(true)
                        }
                    }
                }
            }
            .padding(.vertical, Theme.Space.xs)
        }
    }

    private static func day(_ date: Date) -> String { date.formatted(.dateTime.day().month(.abbreviated).year()) }

    /// The colour of the dot beside a lifecycle stage or a lead status, by what its name says: a customer is
    /// good, someone being worked on is warm, the rest is neutral.
    private static func tone(_ value: String) -> Color {
        let name = value.lowercased()
        if name.contains("unqualified") || name.contains("bad ") || name.contains("lost") { return Theme.Palette.textTertiary }
        if ["customer", "evangelist", "won"].contains(where: { name.contains($0) }) { return Theme.Palette.accent }
        if ["progress", "opportunity", "qualified", "open", "connected", "attempt", "new"].contains(where: { name.contains($0) }) {
            return Theme.Palette.flag
        }
        return Theme.Palette.textTertiary
    }
}

// MARK: - Parts

/// A titled section of the panel: a small head, then rows that bring their own vertical padding.
private struct PanelBlock<Content: View>: View {
    let title: String
    var count: Int?
    let content: Content

    init(_ title: String, count: Int? = nil, @ViewBuilder content: () -> Content) {
        self.title = title; self.count = count; self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text(title).font(HubspotStyle.head).foregroundStyle(Theme.Palette.textSecondary).accessibilityAddTraits(.isHeader)
                if let count { Text("\(count)").font(Theme.Font.count).foregroundStyle(Theme.Palette.textTertiary) }
            }
            content
        }
        .padding(.horizontal, Theme.Space.l)
        .padding(.top, Theme.Space.l)
        // The last row adds its own padding to this.
        .padding(.bottom, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// One property: the label in a fixed column, then the value, optionally with a status dot.
private struct Field: View {
    let label: String
    let value: String
    var tint: Color = Theme.Palette.textPrimary
    var dot: Color?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).font(HubspotStyle.text).foregroundStyle(Theme.Palette.textTertiary).lineLimit(1)
                .frame(width: HubspotStyle.labelWidth, alignment: .leading)
            HStack(spacing: 6) {
                if let dot { Circle().fill(dot).frame(width: 6, height: 6).accessibilityHidden(true) }
                Text(value).font(HubspotStyle.text).foregroundStyle(tint).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// The pipeline as equal segments in one colour.
private struct StageBar: View {
    let tint: Color
    private static let segments = 6

    var body: some View {
        HStack(spacing: 3) {
            ForEach(0..<Self.segments, id: \.self) { _ in
                Capsule().fill(tint).frame(height: 4)
            }
        }
        .accessibilityHidden(true)
    }
}

/// A row that opens the record in HubSpot. The hover fill reaches a little past the text on both sides.
private struct LinkRow<Content: View>: View {
    let url: URL
    var inset: CGFloat = Theme.Space.s
    @ViewBuilder let content: Content

    var body: some View {
        Button { NSWorkspace.shared.open(url) } label: {
            content
                .padding(.vertical, inset)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(FlatButtonStyle(radius: HubspotStyle.radius, overhang: Theme.Space.s))
        .help("Open in HubSpot")
    }
}
