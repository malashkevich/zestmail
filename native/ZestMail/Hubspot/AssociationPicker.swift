import ZestHubspot
import SwiftUI

/// Picks the HubSpot records a message is associated with. Nothing changes until Save.
struct AssociationPicker: View {
    let hubspot: HubspotModel
    /// Offered with nothing typed, checked or not.
    let suggestions: [CrmRecord]
    let saveLabel: String
    /// A message that isn't logged yet needs something to be logged to.
    let requiresRecords: Bool
    /// The logged message in HubSpot.
    let url: URL?
    let close: () -> Void

    @State private var chosen: [CrmRecord]
    @State private var query = ""
    @State private var results: [CrmRecord] = []
    @State private var isSearching = false
    @State private var problem: String?
    /// nil: what is chosen, of every type.
    @State private var type: CrmRecordType?
    @FocusState private var isFieldFocused: Bool

    private static let order: [CrmRecordType] = [.companies, .contacts, .deals]

    init(hubspot: HubspotModel, initial: [CrmRecord], suggestions: [CrmRecord], saveLabel: String, requiresRecords: Bool,
         url: URL? = nil, close: @escaping () -> Void) {
        self.hubspot = hubspot; self.suggestions = suggestions; self.saveLabel = saveLabel
        self.requiresRecords = requiresRecords; self.url = url; self.close = close
        _chosen = State(initialValue: initial)
    }

    private var text: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Search results while typing, otherwise what's chosen and suggested.
    private var shown: [CrmRecord] {
        var seen: Set<CrmRecord.Key> = []
        let pool = (text.isEmpty ? chosen + suggestions : results).filter { seen.insert($0.id).inserted }
        // While typing, the first category lists everything found.
        guard let type else { return text.isEmpty ? pool.filter(isChosen) : pool }
        return pool.filter { $0.type == type }
    }

    private func isChosen(_ record: CrmRecord) -> Bool { chosen.contains { $0.id == record.id } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(spacing: 2) {
                    category(nil, "Selected", chosen.count)
                    ForEach(Self.order, id: \.self) { type in category(type, type.title, chosen.count { $0.type == type }) }
                    Spacer(minLength: 0)
                }
                .padding(Theme.Space.s)
                .frame(width: 130)
                Hairline(vertical: true)
                VStack(spacing: 0) {
                    HStack(spacing: Theme.Space.s) {
                        Image(systemName: "magnifyingglass").font(Theme.Font.smallIcon).foregroundStyle(Theme.Palette.textTertiary)
                        TextField("Search contacts, companies and deals", text: $query)
                            .textFieldStyle(.plain).font(Theme.Font.body).focused($isFieldFocused)
                        if isSearching { ProgressView().controlSize(.mini) }
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 30)
                    .background(RoundedRectangle(cornerRadius: HubspotStyle.radius).fill(Theme.Palette.field))
                    .padding(Theme.Space.s)
                    Hairline()
                    list
                }
            }
            .frame(height: 280)
            Hairline()
            HStack(spacing: Theme.Space.s) {
                if let url {
                    Button { NSWorkspace.shared.open(url) } label: {
                        HStack(spacing: 5) {
                            HubspotMark(size: 13).foregroundStyle(Theme.Palette.hubspot)
                            Text("Open in HubSpot")
                        }
                    }
                    .buttonStyle(HubspotSmallButtonStyle())
                }
                Spacer()
                Button("Cancel", action: close).buttonStyle(HubspotSmallButtonStyle()).keyboardShortcut(.cancelAction)
                Button {
                    hubspot.save(chosen)
                    close()
                } label: {
                    // Logging shows the mark instead of spelling out "to HubSpot".
                    if saveLabel == "Save" {
                        Text(saveLabel)
                    } else {
                        HStack(spacing: 5) {
                            HubspotMark(size: 13)
                            Text("Log")
                        }
                    }
                }
                .accessibilityLabel(saveLabel)
                // The style fades a disabled button itself.
                .buttonStyle(HubspotSmallButtonStyle(prominent: true))
                .disabled(requiresRecords && chosen.isEmpty)
            }
            .padding(Theme.Space.s)
        }
        .frame(width: 460)
        .onAppear { isFieldFocused = true }
        .task(id: text) { await search() }
    }

    private func search() async {
        problem = nil
        guard !text.isEmpty else {
            results = []
            isSearching = false
            return
        }
        isSearching = true
        try? await Task.sleep(for: .milliseconds(250))
        guard !Task.isCancelled else { return }
        do {
            let found = try await hubspot.search(text)
            guard !Task.isCancelled else { return }
            results = found
        } catch {
            guard !Task.isCancelled else { return }
            results = []
            problem = ErrorText.describe(error)
        }
        isSearching = false
    }

    private func category(_ type: CrmRecordType?, _ title: String, _ count: Int) -> some View {
        CategoryRow(title: title, count: count, isSelected: self.type == type) { self.type = type }
    }

    @ViewBuilder private var list: some View {
        let shown = self.shown
        if shown.isEmpty {
            Text(emptyText).font(HubspotStyle.text).foregroundStyle(Theme.Palette.textTertiary).multilineTextAlignment(.center)
                .padding(Theme.Space.l).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Space.m) {
                    ForEach(Self.order, id: \.self) { type in
                        let records = shown.filter { $0.type == type }
                        if !records.isEmpty {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(type.title).font(HubspotStyle.head).foregroundStyle(Theme.Palette.textSecondary)
                                    .padding(.horizontal, Theme.Space.s).padding(.bottom, Theme.Space.xs)
                                ForEach(records, content: row)
                            }
                        }
                    }
                }
                .padding(Theme.Space.s)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private var emptyText: String {
        if isSearching { return "Searching…" }
        if let problem { return problem }
        if !text.isEmpty { return "Nothing in HubSpot matches that." }
        return type == nil ? "Nothing chosen yet. Search to add contacts, companies or deals." : "None chosen. Search to add some."
    }

    private func row(_ record: CrmRecord) -> some View {
        Toggle(isOn: Binding(get: { isChosen(record) }, set: { isOn in
            chosen.removeAll { $0.id == record.id }
            if isOn { chosen.append(record) }
        })) {
            VStack(alignment: .leading, spacing: 1) {
                Text(record.label).font(HubspotStyle.text).foregroundStyle(Theme.Palette.textPrimary).lineLimit(1)
                if let description = record.description {
                    Text(description).font(HubspotStyle.meta).foregroundStyle(Theme.Palette.textTertiary).lineLimit(1)
                }
            }
        }
        .toggleStyle(RecordToggleStyle())
    }
}

/// A category on the left: a fill on hover, the soft accent when it's the one shown.
private struct CategoryRow: View {
    let title: String
    let count: Int
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack {
                Text(title).font(Theme.Font.smallMedium)
                Spacer(minLength: 0)
                Text("\(count)").font(Theme.Font.count).foregroundStyle(Theme.Palette.textTertiary)
            }
            .foregroundStyle(isSelected ? Theme.Palette.textPrimary : Theme.Palette.textSecondary)
            .padding(.horizontal, Theme.Space.s)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: HubspotStyle.radius)
                .fill(isSelected ? Theme.Palette.accentSoft : (isHovered ? Theme.Palette.hover : Color.clear)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A record as a whole row to click: the soft accent when chosen, a fill on hover. VoiceOver still gets a
/// checkbox.
private struct RecordToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration)
    }

    private struct Face: View {
        let configuration: ToggleStyleConfiguration
        @State private var isHovered = false

        var body: some View {
            let isOn = configuration.isOn
            Button { configuration.$isOn.wrappedValue.toggle() } label: {
                HStack(spacing: Theme.Space.s) {
                    Image(systemName: isOn ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 14, weight: .regular))
                        .foregroundStyle(isOn ? Theme.Palette.accent : Theme.Palette.textTertiary)
                    configuration.label
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Theme.Space.s)
                .padding(.vertical, 5)
                .background(RoundedRectangle(cornerRadius: HubspotStyle.radius)
                    .fill(isOn ? Theme.Palette.accentSoft : (isHovered ? Theme.Palette.hover : Color.clear)))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }.toggleStyle(.checkbox)
            }
        }
    }
}
