import AppKit
import Observation
import ZestCore

/// The settings that are the same for all mailboxes. One per app: the settings window changes them, everything else looks
/// here when it needs them. Every change is saved at once.
@Observable @MainActor
final class PreferencesModel {
    var value: AppPreferences {
        didSet {
            guard value != oldValue else { return }
            value.save(to: settings)
            onChange(oldValue)
        }
    }

    /// For what has to be done at the moment of the change. The argument is the previous value.
    @ObservationIgnored var onChange: (AppPreferences) -> Void = { _ in }
    @ObservationIgnored private let settings: UserDefaults

    init(settings: UserDefaults) {
        self.settings = settings
        value = AppPreferences(from: settings)
    }

    var undoSendDelay: Duration { .seconds(value.undoSendDelay) }

    /// With the first day of the week from the calendar's settings.
    var calendar: Calendar { CalendarPreferences(from: settings).firstWeekday.applied(to: .current) }

    /// nil: as in System Settings. The colours are dynamic and the message pages follow the views, so the app's own
    /// appearance is all there is to change.
    var appearance: NSAppearance? {
        switch value.appearance {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}
