import SwiftUI

struct RootView: View {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Group {
            switch model.phase {
            case .launching:
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.Palette.sidebarBackground)
                    .environment(\.colorScheme, .dark)
            case let .failed(message):
                Text(message)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(Theme.Palette.textSecondary)
                    .padding(40)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.Palette.desk)
            case .signedOut:
                SignInView(model: model)
            case let .open(session):
                MainView(model: model, session: session)
                    // Another mailbox means new views, without leftovers of the previous one's state. What must
                    // survive the switch is kept in the session.
                    .id(ObjectIdentifier(session))
            }
        }
        .sheet(isPresented: Binding { model.isAddingAccount } set: { if !$0 { model.cancelAddingAccount() } }) {
            AddAccountSheet(model: model)
        }
        .frame(minWidth: 960, minHeight: 520)
        .ignoresSafeArea()
        .onAppear {
            let openWindow = self.openWindow
            model.showMainWindow = { openWindow(id: "main") }
            let openSettings = self.openSettings
            model.openSettings = { openSettings() }
            model.showWindow = { openWindow(id: $0) }
        }
        // Runs again when a closed window is reopened; both calls ignore a repeat.
        .task {
            #if DEBUG
            DebugSupport.run(model: model)
            #endif
            await model.start()
        }
    }
}

/// Three columns: the container sidebar, the message list, the reader. The column borders can be dragged. In the
/// calendar section the grid takes the place of the list and the reader.
struct MainView: View {
    let model: AppModel
    let session: MailSession

    @AppStorage("layout.sidebarWidth") private var sidebarWidth = Theme.Layout.sidebarDefaultWidth
    @AppStorage("layout.listWidth") private var listWidth = Theme.Layout.listDefaultWidth

    var body: some View {
        HStack(spacing: 0) {
            SidebarView(model: model, session: session)
                .frame(width: clamp(sidebarWidth, Theme.Layout.sidebarWidth))
            ColumnResizer(width: $sidebarWidth, range: Theme.Layout.sidebarWidth,
                          color: Theme.Palette.sidebarBackground)
            if model.section == .calendar, let calendar = model.calendar {
                CalendarView(model: model, calendar: calendar)
                    .frame(minWidth: Theme.Layout.readerMinWidth, maxWidth: .infinity)
            } else {
                Group {
                    if session.isShowingScreener { ScreenerView(session: session) } else { MessageListView(model: model, session: session) }
                }
                .frame(width: clamp(listWidth, Theme.Layout.listWidth))
                ColumnResizer(width: $listWidth, range: Theme.Layout.listWidth)
                ReaderView(model: model, session: session)
                    .frame(minWidth: Theme.Layout.readerMinWidth, maxWidth: .infinity)
            }
        }
        .modifier(DeletionAlert(session: session))
        .modifier(BlockAlert(session: session))
        .modifier(MailboxQuestionAlert(session: session))
        .modifier(SplitDialogs(session: session))
        .overlay(alignment: .bottom) {
            // In the middle of the window, where the eyes are. A message may have been sent from another mailbox's window: it can be
            // taken back from here too.
            VStack(spacing: Theme.Space.s) {
                // What went wrong, in the mail or in the calendar: in the same place as what was done.
                if let notice {
                    NoticeBanner(text: notice)
                        .id(notice)
                        .transition(.banner(from: .bottom))
                }
                if let toast = calendarToast {
                    CalendarToast(toast: toast) { Task { await model.calendar?.editor.undo() } }
                        .transition(.banner(from: .bottom))
                }
                if model.section == .mail, let toast = session.actionToast {
                    ActionToast(state: toast) { session.undoLastAction() }
                        .id(toast.id)
                        .transition(.banner(from: .bottom))
                }
                ForEach(outgoing) { sender in
                    if let toast = sender.toast {
                        OutgoingToast(state: toast, mailbox: sender === session ? nil : sender.name.text) { sender.undoSend($0) }
                            .transition(.banner(from: .bottom))
                    }
                }
            }
            .padding(.horizontal, Theme.Space.l)
            // Above the status line and the reply dock.
            .padding(.bottom, 72)
            // On the banners alone: the list and the reader change by the same action, and that is not theirs to animate.
            .motion(Motion.standard, value: outgoing.map(\.toast))
            .motion(Motion.standard, value: calendarToast)
            .motion(Motion.standard, value: session.actionToast)
            .motion(Motion.standard, value: notice)
        }
        .overlay { MailDragOverlay(drag: session.drag) }
        .overlay { PaletteOverlay(palette: model.palette) }
    }

    /// In the mail too: an invitation is answered there, and the way back must not disappear with the section.
    private var calendarToast: CalendarEditor.Toast? { model.calendar?.editor.toast }
    private var notice: String? { session.notice ?? model.calendar?.editor.notice }

    private var outgoing: [MailSession] { model.sessions.filter { $0.toast != nil } }

    private func clamp(_ value: Double, _ range: ClosedRange<Double>) -> CGFloat {
        CGFloat(min(max(value, range.lowerBound), range.upperBound))
    }
}
