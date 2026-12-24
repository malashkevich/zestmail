#if DEBUG
import AppKit
import ZestCore
import ZestEngine
import ZestStore

// The part of `-debug-calendar` about typing an event as text, finding events, and the busy time of guests.
extension DebugSupport {
    /// Shows the window at this size while something is checked or shot.
    private static func resized(_ width: CGFloat, _ height: CGFloat, _ body: () async -> Void) async {
        guard let window = mainWindow else { return }
        let frame = window.frame
        window.setFrame(NSRect(x: frame.minX, y: frame.maxY - height, width: width, height: height), display: true)
        await pause()
        await body()
        window.setFrame(frame, display: true)
        await pause()
    }

    private static func both(_ name: String) async {
        snapshotWindows(named: "\(name)-light")
        await snapshotDark(named: "\(name)-dark")
    }

    /// The text field with the cursor in it, in the main window.
    private static var typing: NSTextView? { mainWindow?.firstResponder as? NSTextView }

    private static func type(_ text: String) async {
        guard let editor = typing else { return }
        editor.selectAll(nil)
        editor.insertText(text, replacementRange: editor.selectedRange())
        await pause()
    }

    private static func press(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) {
        guard let window = mainWindow, let event = key(code, characters, modifiers, in: window) else { return }
        window.sendEvent(event)
    }

    // MARK: - Quick add

    static func quickAdd(model: AppModel, calendar: CalendarModel) async {
        guard let window = mainWindow, let menu = NSApp.mainMenu, let mailbox = model.environment.fakeConnector?.mailboxes.first else {
            return check("quick add: demo", false)
        }
        let quick = calendar.quickAdd, editor = calendar.editor, system = calendar.calendar, backend = mailbox.calendar
        func found(_ title: String) -> EventOccurrence? { calendar.occurrences.first { $0.title == title } }
        func day(_ offset: Int, _ hour: Int) -> Date {
            let day = system.date(byAdding: .day, value: offset, to: system.startOfDay(for: Date())) ?? Date()
            return system.date(bySettingHour: hour, minute: 0, second: 0, of: day) ?? day
        }
        /// The parts of the text drawn as understood.
        func highlighted() -> [String] {
            guard let storage = typing?.textStorage else { return [] }
            var parts: [String] = []
            storage.enumerateAttribute(.backgroundColor, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
                if value != nil { parts.append((storage.string as NSString).substring(with: range)) }
            }
            return parts
        }

        // From the mail, with the key of the menu.
        calendar.showToday()
        calendar.mode = .week
        model.section = .mail
        await pause()
        // Made the way the keyboard does it: ⌘N differs only by Shift, and an event made of characters is taken for it.
        let source = CGEvent(keyboardEventSource: nil, virtualKey: 45, keyDown: true)
        source?.flags = [.maskCommand, .maskShift]
        let isTaken = source.flatMap(NSEvent.init(cgEvent:)).map { menu.performKeyEquivalent(with: $0) } ?? false
        let hasCursor = await wait(seconds: 3) { model.section == .calendar && quick.isOpen && typing != nil }
        check("quick add: ⇧⌘N works from the mail", isTaken && hasCursor,
              "taken=\(isTaken) section=\(model.section) open=\(quick.isOpen) responder=\(window.firstResponder.map { String(describing: Swift.type(of: $0)) } ?? "-")")

        let anchor = calendar.anchor
        await type("Lunch with Maya tomorrow at 1pm")
        check("quick add: the grid shows where the event will be", editor.preview?.start == day(1, 13) && editor.preview?.title == "Lunch with Maya"
              && calendar.window.contains(day(1, 13)))
        check("quick add: what was understood is marked", highlighted() == ["tomorrow", "at 1pm"] || highlighted() == ["tomorrow at 1pm"], "\(highlighted())")
        press(36, "\r")
        let isEnglish = await wait(seconds: 3) { found("Lunch with Maya")?.start == day(1, 13) }
        check("quick add: Return creates the event", isEnglish && found("Lunch with Maya")?.end == day(1, 13).addingTimeInterval(editor.defaultLength)
              && editor.toast?.text == "Event created" && quick.text.isEmpty && typing?.string == "" && editor.preview == nil)

        await type("Обед с Майей послезавтра в 13")
        press(36, "\r")
        if calendar.window.end <= day(2, 13) { calendar.show(day(2, 13)) }
        check("quick add: in Russian", await wait(seconds: 3) { found("Обед с Майей")?.start == day(2, 13) }, "\(found("Обед с Майей")?.start.formatted() ?? "-")")
        check("quick add: it is sent to the server", await waitFor(seconds: 5) {
            await backend.events(in: .init(mailbox.email)).filter { ["Lunch with Maya", "Обед с Майей"].contains($0.title) }.count == 2
        })
        await editor.undo()
        await editor.undo()
        check("quick add: undo takes the events back", await wait(seconds: 3) { found("Обед с Майей") == nil && found("Lunch with Maya") == nil })

        // Only the time: the ghost and the event have the same name.
        await type("tomorrow at 8")
        let ghost = editor.preview?.title
        press(36, "\r")
        check("quick add: an event without a title", await wait(seconds: 3) { found("New event") != nil } && ghost == "New event")
        await editor.undo()

        // Far away and back.
        calendar.showToday()
        await type("Trip in 40 days")
        let isAway = calendar.anchor == day(40, 0) && editor.preview?.isAllDay == true
        press(53, "\u{1b}")
        let isBack = await wait(seconds: 2) { !quick.isOpen && calendar.anchor == anchor }
        check("quick add: Esc returns the grid and removes the ghost", isAway && isBack && editor.preview == nil)

        // The pictures: a repeat and a place, in an ordinary and in the narrowest window.
        let line = "Swimming every Thursday at 6pm at Riverside Pool"
        quick.open()
        _ = await wait(seconds: 3) { typing != nil }
        await resized(1240, 780) {
            await both("stage4-quick-add-empty")
            await type(line)
            await pause()
            await both("stage4-quick-add")
        }
        await resized(900, 600) { await both("stage4-quick-add-narrow") }
        calendar.mode = .month
        await pause()
        snapshotWindows(named: "stage4-quick-add-month")
        calendar.mode = .week
        await pause()

        let writes = await backend.writes.count
        press(36, "\r", .option)
        let isOpen = await wait(seconds: 3) { editor.form != nil }
        let form = editor.form
        check("quick add: ⌥Return opens the editor filled in", isOpen && !quick.isOpen && form?.title == "Swimming" && form?.repeats == .weekly
              && form?.location == "Riverside Pool" && form.map { system.component(.weekday, from: $0.start) == 5 && system.component(.hour, from: $0.start) == 18 } == true,
              "\(form?.title ?? "-") \(form?.repeats.rawValue ?? "-") \(form?.location ?? "-")")
        await closeEditor(calendar)
        check("quick add: nothing is saved before the user says so", await backend.writes.count == writes)

        // Nowhere to add to.
        let calendars = (try? await backend.listCalendars()) ?? []
        await backend.setCalendars(calendars.map { item in
            var item = item
            item.canEdit = false
            return item
        })
        calendar.refresh()
        _ = await wait(seconds: 5) { !editor.canCreate }
        quick.open()
        await pause()
        let fields = views(NSTextField.self, in: window.contentView).filter { $0.accessibilityLabel() == "Quick Add" }
        check("quick add: without a calendar the field is disabled", fields.count == 1 && fields.allSatisfy { !$0.isEnabled })
        snapshotWindows(named: "stage4-quick-add-disabled")
        await backend.setCalendars(calendars)
        // A pass that is still going on has read the list already, and a new one would only join it.
        _ = await wait(seconds: 5) { !calendar.isSyncing }
        calendar.refresh()
        _ = await wait(seconds: 5) { editor.canCreate }
        quick.close()
        calendar.showToday()
    }

    // MARK: - Search

    static func eventSearch(model: AppModel, calendar: CalendarModel) async {
        guard let window = mainWindow, let commandF = key(3, "f", .command, in: window) else { return check("search events: window", false) }
        let search = calendar.search
        func titles() -> [String] { search.results.map(\.title) }
        func settled() async -> Bool { await wait(seconds: 5) { !search.isSearching } }
        model.section = .calendar
        calendar.mode = .week
        // Somewhere of the user's own choice, to come back to.
        calendar.step(.next)
        await pause()
        let anchor = calendar.anchor
        let isTaken = calendar.handleKey(commandF, in: window)
        check("search events: ⌘F puts the cursor in the field", await wait(seconds: 3) { typing != nil } && isTaken)

        await type("dent")
        let hasFound = await settled()
        check("search events: a part of a Latin word", hasFound && titles().contains("Dentist"), titles().joined(separator: ", "))
        await type("КНИЖН")
        let isCyrillic = await settled()
        check("search events: a Cyrillic word", isCyrillic && titles() == ["Встреча книжного клуба"], titles().joined(separator: ", "))
        await type("nothing like this")
        _ = await settled()
        check("search events: nothing is found", search.isActive && search.results.isEmpty)
        await resized(1240, 780) { snapshotWindows(named: "stage4-search-empty") }

        // A quick typist: only the last text counts.
        for text in ["l", "lu", "lun", "jonas"] { search.query = text }
        _ = await settled()
        check("search events: a new text cancels the old search", search.terms == ["jonas"] && titles().contains("1:1 with Jonas"), titles().joined(separator: ", "))

        await type("a")
        _ = await settled()
        let first = search.selectedID
        press(125, "\u{F701}", [.function, .numericPad])
        await pause()
        let second = search.selectedID
        press(126, "\u{F700}", [.function, .numericPad])
        await pause()
        check("search events: arrows move the selection", first == search.results.first?.id && second == search.results.dropFirst().first?.id && search.selectedID == first)
        await resized(1240, 780) {
            await type("on")
            _ = await settled()
            await pause()
            await both("stage4-search")
        }
        await resized(900, 600) { await both("stage4-search-narrow") }

        press(53, "\u{1b}")
        check("search events: Esc returns to the grid", await wait(seconds: 3) { !search.isActive && typing == nil } && calendar.anchor == anchor)

        _ = calendar.handleKey(commandF, in: window)
        _ = await wait(seconds: 3) { typing != nil }
        await type("книжного")
        _ = await settled()
        press(36, "\r")
        let isOpen = await wait(seconds: 5) { calendar.selectedOccurrence?.title == "Встреча книжного клуба" }
        check("search events: Return opens the card of the event", isOpen && !search.isActive && calendar.selectedOccurrence.map { calendar.window.contains($0.start) } == true)
        await pause()
        snapshotWindows(named: "stage4-search-opened")
        calendar.selection = nil
        calendar.showToday()
    }

    // MARK: - Guests' time

    static func guestTimes(model: AppModel, calendar: CalendarModel) async {
        guard let backend = model.environment.fakeConnector?.mailboxes.first?.calendar else { return check("guests' time: demo", false) }
        let editor = calendar.editor, system = calendar.calendar
        let maya = EmailAddress(name: "Maya Chen", email: "maya@northwind.example"), jonas = EmailAddress(name: "Jonas Weber", email: "jonas@northwind.example")
        let sam = EmailAddress(name: "Sam O'Neil", email: "sam@contoso.example")
        // A Tuesday at eleven, when everyone is at the design review; far enough for the demo week not to be in the way.
        let monday = (0..<7).lazy.compactMap { system.date(byAdding: .day, value: -$0, to: system.startOfDay(for: Date())) }.first { system.component(.weekday, from: $0) == 2 }
        guard let tuesday = monday.flatMap({ system.date(byAdding: .day, value: 15, to: $0) }),
              let start = system.date(bySettingHour: 11, minute: 0, second: 0, of: tuesday) else { return check("guests' time: demo", false) }
        func open(_ guests: [EmailAddress]) async -> (EventForm, GuestTimesModel)? {
            let draft = EventDraft(title: "Roadmap", time: .timed(start: start, end: start.addingTimeInterval(3600), timeZone: calendar.zone.identifier),
                                   attendees: guests.map { EventAttendee(email: $0.email, name: $0.name) })
            guard editor.newEvent(draft), let form = editor.form, let times = editor.guestTimes else { return nil }
            return (form, times)
        }
        func states(_ times: GuestTimesModel) -> [GuestTimesModel.State] { times.guests.map(\.state) }

        guard let (form, times) = await open([maya, jonas]) else { return check("guests' time: the editor opens", false) }
        let isBusy = await wait(seconds: 5) { states(times) == [.busy, .busy] }
        check("guests' time: busy guests", isBusy && GuestTimesModel.summary(times.guests) == "Everyone is busy")
        form.guests.append(sam)
        let isUnknown = await wait(seconds: 5) { states(times) == [.busy, .busy, .unknown] }
        check("guests' time: a guest nobody knows about", isUnknown && GuestTimesModel.summary(times.guests) == "2 guests are busy")
        await pause()
        await both("stage4-guest-times")

        let offered = times.suggestions
        check("guests' time: suggests three times", offered.count == 3 && offered.allSatisfy { calendar.preferences.workingHours.interval(on: $0.start, in: system)?.contains($0.end) == true },
              offered.map { $0.start.formatted() }.joined(separator: ", "))
        // The standup is the owner's own and nobody else's.
        check("guests' time: the owner's events count", !offered.contains { $0.start < start.addingTimeInterval(-75 * 60) && $0.end > start.addingTimeInterval(-90 * 60) })
        form.guests.removeLast()
        if let slot = offered.first {
            times.choose(slot)
            let isFree = await wait(seconds: 5) { states(times) == [.free, .free] }
            check("guests' time: at a suggested time everyone is free", isFree && form.end.timeIntervalSince(form.start) == 3600
                  && GuestTimesModel.summary(times.guests) == "Everyone is free")
            await pause()
            await both("stage4-guest-times-free")
        }
        form.isAllDay = true
        check("guests' time: not for an all-day event", !times.isShown)
        await closeEditor(calendar)

        // The meeting that is being moved is not in its own way.
        calendar.showToday()
        _ = await wait(seconds: 5) { calendar.occurrences.contains { $0.title == "1:1 with Jonas" } }
        if let own = calendar.occurrences.first(where: { $0.title == "1:1 with Jonas" }) {
            await editor.edit(own)
            check("guests' time: the event itself does not count", await wait(seconds: 5) { editor.guestTimes.map(states) == [.free] })
            await closeEditor(calendar)
        } else { check("guests' time: the event itself does not count", false, "no event") }

        await backend.fail(with: BackendError.offline)
        if let (_, times) = await open([maya]) {
            check("guests' time: without a network it says so", await wait(seconds: 5) { times.problem?.contains("offline") == true })
            await pause()
            snapshotWindows(named: "stage4-guest-times-offline")
            await closeEditor(calendar)
        }
        await backend.fail(with: CalendarError.accessNotGranted)
        if let (_, times) = await open([maya]) {
            check("guests' time: without access nothing is shown", await wait(seconds: 5) { !times.isShown } && times.problem == nil)
            await closeEditor(calendar)
        }
        await backend.fail(with: nil)
        calendar.refresh()
        calendar.showToday()
    }
}
#endif
