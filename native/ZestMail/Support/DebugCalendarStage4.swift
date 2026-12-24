#if DEBUG
import AppKit
import ZestCore
import ZestDesktop
import ZestStore

// The part of `-debug-calendar` about the settings, the reminders and events made from messages.
extension DebugSupport {
    static func calendarStage4(model: AppModel, calendar: CalendarModel) async {
        let editor = calendar.editor, realAsk = editor.ask, realOpen = model.openURL, preferences = calendar.preferences
        defer {
            editor.ask = realAsk
            model.openURL = realOpen
            calendar.preferences = preferences
        }
        for account in calendar.statuses.keys { calendar.dismissWriteFailure(of: account) }
        model.section = .calendar
        calendar.showToday()
        calendar.mode = .week
        await calendarPreferences(model: model, calendar: calendar)
        calendar.preferences = preferences
        await calendarSettings(model: model, calendar: calendar)
        await eventReminders(model: model, calendar: calendar)
        await reminderRow(model: model, calendar: calendar)
        await eventFromMessage(model: model, calendar: calendar)
        await quickAdd(model: model, calendar: calendar)
        await eventSearch(model: model, calendar: calendar)
        await guestTimes(model: model, calendar: calendar)
    }

    static func pause() async { try? await Task.sleep(for: .milliseconds(500)) }

    static func closeEditor(_ calendar: CalendarModel) async {
        calendar.editor.cancelForm()
        _ = await wait(seconds: 3) { mainWindow?.attachedSheet == nil }
    }

    static func views<V: NSView>(_ type: V.Type, in view: NSView?) -> [V] {
        guard let view else { return [] }
        return (view as? V).map { [$0] } ?? view.subviews.flatMap { views(type, in: $0) }
    }

    private static func calendarPreferences(model: AppModel, calendar: CalendarModel) async {
        let editor = calendar.editor, system = calendar.calendar
        guard let team = calendar.calendars.first(where: { $0.name == "Product team" }) else { return check("preferences: demo calendars", false) }
        func weekday(_ date: Date?) -> Int { date.map { system.component(.weekday, from: $0) } ?? 0 }

        // The first day of the week, in every place that draws one.
        for (choice, day) in [(CalendarPreferences.FirstWeekday.saturday, 7), (.sunday, 1), (.monday, 2)] {
            calendar.preferences.firstWeekday = choice
            let week = calendar.days
            calendar.mode = .month
            let month = calendar.days
            calendar.mode = .week
            check("preferences: the week starts on \(choice.rawValue)", weekday(week.first) == day && week.count == 7 && weekday(month.first) == day
                  && week.contains(calendar.anchor))
        }
        calendar.preferences.firstWeekday = .saturday
        await pause()
        snapshotWindows(named: "stage4-week-from-saturday")
        editor.newEvent()
        _ = await wait(seconds: 3) { mainWindow?.attachedSheet != nil }
        await pause()
        let pickers = views(NSDatePicker.self, in: mainWindow?.attachedSheet?.contentView)
        check("preferences: the date pickers follow", !pickers.isEmpty && pickers.allSatisfy { $0.calendar?.firstWeekday == 7 },
              pickers.map { "\($0.calendar?.firstWeekday ?? 0)" }.joined(separator: " "))
        await closeEditor(calendar)
        calendar.preferences.firstWeekday = .monday

        // Where a new event goes and how long it is. One that is drawn keeps its length.
        calendar.preferences.defaultCalendar = team.reference
        calendar.preferences.eventDuration = 30
        editor.newEvent(on: calendar.days[1], minute: 600)
        check("preferences: a new event has the default length and calendar",
              editor.form.map { $0.end.timeIntervalSince($0.start) == 1800 && $0.calendar == team.id } == true)
        await closeEditor(calendar)
        editor.draw(on: calendar.days[1], from: 600, to: 690)
        await editor.drop()
        check("preferences: a drawn event keeps its length", editor.form.map { $0.end.timeIntervalSince($0.start) == 5400 } == true)
        await closeEditor(calendar)
        check("preferences: they are saved", CalendarPreferences(from: model.environment.settings) == calendar.preferences)
        calendar.preferences.defaultCalendar = CalendarReference(accountEmail: "gone@northwind.example", calendar: .init("gone"))
        check("preferences: a calendar that is gone is not used", editor.defaultCalendar?.isPrimary == true)

        // The hours: where the grid opens, and what it dims.
        calendar.preferences.workingHours = WorkingHours(start: 7, end: 16)
        calendar.step(.next)
        editor.newEvent()
        check("preferences: another week offers the start of the working hours", editor.form.map { system.component(.hour, from: $0.start) } == 7)
        await closeEditor(calendar)
        calendar.mode = .month
        await pause()
        calendar.mode = .week
        await pause()
        // Early hours, so that a tall window can scroll that far. The label of the hour stands a little above its line.
        let offset = editor.mouse.scrollView?.contentView.bounds.minY ?? -1
        check("preferences: the grid opens at the working hours", abs(offset - 7 * editor.mouse.layout.hourHeight) < 12, "\(offset)")
        // Both ends of the day.
        if let scroll = editor.mouse.scrollView {
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 5 * editor.mouse.layout.hourHeight))
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        await pause()
        snapshotWindows(named: "stage4-working-hours-light")
        await snapshotDark(named: "stage4-working-hours-dark")
        calendar.showToday()
    }

    /// The real window, opened with its key.
    private static func calendarSettings(model: AppModel, calendar: CalendarModel) async {
        guard let window = mainWindow, let comma = key(43, ",", .command, in: window) else { return check("settings: open", false) }
        let before = Set(NSApp.windows.filter(\.isVisible).map(ObjectIdentifier.init))
        _ = NSApp.mainMenu?.performKeyEquivalent(with: comma)
        func settings() -> NSWindow? { NSApp.windows.first { $0.isVisible && !before.contains(ObjectIdentifier($0)) && $0.toolbar != nil } }
        guard await wait(seconds: 5, { settings() != nil }), let settings = settings() else { return check("settings: open", false) }
        await pause()
        snapshotWindows(named: "stage4-settings-general")
        let items = settings.toolbar?.items ?? []
        if let tab = items.first(where: { $0.label == "Calendar" }), let action = tab.action { NSApp.sendAction(action, to: tab.target, from: tab) }
        // The window is named after the tab it shows.
        let isShown = await wait(seconds: 3) { settings.title == "Calendar" }
        check("settings: the calendar tab", isShown, "\(items.map(\.label)), \(settings.title)")
        await pause()
        snapshotWindows(named: "stage4-settings-calendar-light")
        await snapshotDark(named: "stage4-settings-calendar-dark")
        settings.close()
        window.makeKeyAndOrderFront(nil)
    }

    private static func eventReminders(model: AppModel, calendar: CalendarModel) async {
        guard let center = model.environment.notifications as? FakeNotificationCenter, let mailbox = model.environment.fakeConnector?.mailboxes.first else {
            return check("reminders: demo", false)
        }
        let backend = mailbox.calendar, place = RemoteCalendarID(mailbox.email)
        // Within the ten minutes of the calendar's default.
        let start = Date().addingTimeInterval(6 * 60)
        func put(_ id: String, _ title: String) async {
            await backend.put(RemoteEvent(id: .init(id), title: title, time: .timed(start: start, end: start.addingTimeInterval(1800), timeZone: calendar.zone.identifier),
                                          conferenceURL: "https://meet.example/\(id)"), in: place)
            calendar.refresh()
        }
        func shown(_ title: String) -> MailNotification? { center.visible.last { $0.title == title } }

        await put("debug-reminder", "Debug reminder")
        let posted = await wait(seconds: 10) { shown("Debug reminder") != nil }
        guard let reminder = shown("Debug reminder") else { return check("reminders: one is posted", false) }
        check("reminders: one is posted", posted && reminder.actions == [.join] && reminder.url?.absoluteString == "https://meet.example/debug-reminder", reminder.subtitle)

        model.section = .mail
        var opened: [URL] = []
        model.openURL = { opened.append($0) }
        model.respond(to: NotificationResponse(target: reminder.target, action: .join, url: reminder.url))
        check("reminders: Join opens the call and leaves the app alone", opened == [reminder.url].compactMap(\.self) && model.section == .mail)

        // From another week and view.
        calendar.show(Date().addingTimeInterval(-21 * 86_400), mode: .month)
        model.respond(to: NotificationResponse(target: reminder.target, action: nil, url: reminder.url))
        let isOpen = await wait(seconds: 5) { model.section == .calendar && calendar.selectedOccurrence?.title == "Debug reminder" }
        check("reminders: a click opens the event", isOpen && calendar.calendar.isDate(calendar.anchor, inSameDayAs: start)
              && calendar.revealedHour?.hour == calendar.calendar.component(.hour, from: start) && opened.count == 1)
        await pause()
        snapshotWindows(named: "stage4-reminder-card")
        calendar.selection = nil

        calendar.preferences.remindersEnabled = false
        await put("debug-quiet", "Debug quiet")
        _ = await wait(seconds: 5) { calendar.occurrences.contains { $0.title == "Debug quiet" } }
        try? await Task.sleep(for: .seconds(1))
        let isQuiet = shown("Debug quiet") == nil
        calendar.preferences.remindersEnabled = true
        check("reminders: the setting turns them off and on", await wait(seconds: 3) { shown("Debug quiet") != nil } && isQuiet)

        for id in ["debug-reminder", "debug-quiet"] { await backend.remove(.init(id), from: place) }
        calendar.refresh()
        check("reminders: a deleted event takes its reminder back", await wait(seconds: 5) { shown("Debug reminder") == nil && shown("Debug quiet") == nil })
        model.respond(to: NotificationResponse(target: reminder.target, action: nil))
        check("reminders: a click on a reminder of a deleted event explains itself", await wait(seconds: 3) { calendar.editor.notice?.contains("no longer") == true })
        calendar.showToday()
        calendar.mode = .week
    }

    private static func reminderRow(model: AppModel, calendar: CalendarModel) async {
        let editor = calendar.editor
        guard let mailbox = model.environment.fakeConnector?.mailboxes.first else { return check("reminder row: demo", false) }
        let backend = mailbox.calendar, place = RemoteCalendarID(mailbox.email)
        func found(_ title: String) -> EventOccurrence? { calendar.occurrences.first { $0.title == title } }
        func onServer(_ id: String) async -> EventReminders? { await backend.events(in: place).first { $0.id.rawValue == id }?.reminders }
        _ = await wait(seconds: 5) { found("Dentist") != nil && found("Pricing sync") != nil && found("1:1 with Jonas") != nil }
        var asked: [Question] = []
        editor.ask = { asked.append($0); return 0 }

        // Several reminders of its own: they stay until the row is changed.
        if let dentist = found("Dentist") {
            await editor.edit(dentist)
            check("reminder row: several reminders are kept", editor.form?.reminders == .custom([60, 1440]) && editor.form?.patch == EventPatch())
            await pause()
            snapshotWindows(named: "stage4-editor-reminder-light")
            await snapshotDark(named: "stage4-editor-reminder-dark")
            editor.form?.reminders = .custom([15])
            check("reminder row: only the reminder is saved", editor.form?.patch == EventPatch(reminders: .custom([15])))
            await editor.save()
            let isSaved = await waitFor(seconds: 5) { await onServer("dentist") == .custom([15]) }
            check("reminder row: saved through the editor", isSaved && found("Dentist")?.reminders == [15] && editor.form == nil)
            _ = await wait(seconds: 3) { mainWindow?.attachedSheet == nil }
            await editor.undo()
            _ = await wait(seconds: 3) { found("Dentist")?.reminders == [60, 1440] }
        } else { check("reminder row: saved through the editor", false, "no event") }

        // Guests are not written to about something they do not see.
        if let own = found("1:1 with Jonas") {
            asked = []
            await editor.edit(own)
            editor.form?.reminders = .off
            await editor.save()
            let isOff = await wait(seconds: 3) { found("1:1 with Jonas")?.reminders == [] }
            check("reminder row: guests are not asked about", isOff && !asked.contains { if case .guests = $0 { true } else { false } }, "\(asked.count) questions")
            _ = await wait(seconds: 3) { mainWindow?.attachedSheet == nil }
            await editor.undo()
        } else { check("reminder row: guests are not asked about", false, "no event") }

        // Someone else's event: from the card.
        if let pricing = found("Pricing sync") {
            asked = []
            await editor.setReminders(of: pricing, .custom([30]))
            let isSaved = await waitFor(seconds: 5) { await onServer("pricing") == .custom([30]) }
            check("reminder row: someone else's event", isSaved && found("Pricing sync")?.reminders == [30] && asked.isEmpty)
            await calendar.reveal(pricing)
            await pause()
            snapshotWindows(named: "stage4-card-reminder-light")
            await snapshotDark(named: "stage4-card-reminder-dark")
            calendar.selection = nil
            await editor.undo()
        } else { check("reminder row: someone else's event", false, "no event") }
    }

    private static func eventFromMessage(model: AppModel, calendar: CalendarModel) async {
        guard let session = model.session, let mailbox = model.environment.fakeConnector?.mailboxes.first, let window = mainWindow else {
            return check("event from a message: demo", false)
        }
        let backend = mailbox.calendar, editor = calendar.editor
        model.section = .mail
        await pause()
        func open(_ subject: String) async -> Bool {
            guard let row = session.messageList.rows.first(where: { $0.subject == subject }) else { return false }
            session.selectedMessageID = row.id
            return await wait(seconds: 5) { session.reader.header?.id == row.id && session.reader.content != nil }
        }
        if await open("Invitation: Pricing sync") {
            check("event from a message: not from an invitation", await wait(seconds: 3) { session.eventCommand == .hasInvitation })
        } else { check("event from a message: not from an invitation", false, "no message") }

        // The conversation has several messages with this subject; any of them will do.
        guard let subject = session.messageList.rows.first(where: { $0.subject.hasPrefix("Re: ") && !$0.isDraft && !session.isOwn($0.from.first) })?.subject,
              await open(subject), let header = session.reader.header else { return check("event from a message: opens the editor", false, "no message") }
        let writes = await backend.writes.count, before = Date()
        // The key in the real menu.
        let isTaken = key(14, "e", [.command, .shift], in: window).map { NSApp.mainMenu?.performKeyEquivalent(with: $0) ?? false } ?? false
        let isOpen = await wait(seconds: 3) { editor.form != nil && model.section == .calendar }
        let people = Set((header.row.from + header.row.to + header.cc).filter { !session.isOwn($0) }.map { $0.email.lowercased() })
        let guests = Set(editor.form?.guests.map { $0.email.lowercased() } ?? [])
        check("event from a message: ⇧⌘E opens the editor", isTaken && isOpen && editor.form?.isNew == true)
        check("event from a message: the title and the guests", editor.form?.title == String(subject.dropFirst(4)) && guests == people && !guests.isEmpty,
              "\(editor.form?.title ?? "-") \(guests.sorted())")
        let start = calendar.preferences.workingHours.nextStart(after: before, in: calendar.calendar)
        check("event from a message: the time and the calendar", editor.form?.start == start && calendar.window.contains(start)
              && calendar.revealedHour?.hour == calendar.calendar.component(.hour, from: start)
              && editor.form.flatMap { calendar.calendar($0.calendar) }?.account == session.accountID)
        await pause()
        snapshotWindows(named: "stage4-event-from-message")
        await closeEditor(calendar)
        check("event from a message: nothing is saved before the user says so", await backend.writes.count == writes)

        // Nowhere to put an event.
        let calendars = (try? await backend.listCalendars()) ?? []
        await backend.setCalendars(calendars.map { item in
            var item = item
            item.canEdit = false
            return item
        })
        calendar.refresh()
        model.section = .mail
        let isUnavailable = await wait(seconds: 5) { if case .unavailable = session.eventCommand { true } else { false } }
        session.createEvent()
        check("event from a message: explains why there is no calendar", isUnavailable && session.notice?.contains("no calendar") == true && editor.form == nil)
        await backend.setCalendars(calendars)
        // A pass that is still going on has read the list already, and a new one would only join it.
        _ = await wait(seconds: 5) { !calendar.isSyncing }
        calendar.refresh()
        _ = await wait(seconds: 5) { editor.canCreate }
        session.selectedMessageID = nil
    }
}
#endif
