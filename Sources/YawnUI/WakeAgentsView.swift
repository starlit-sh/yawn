import Foundation

enum WakeAgentWords {
    /// "at 14:05", in the way this Mac shows the time.
    static func time(_ date: Date, in calendar: Calendar = .current, locale: Locale = .current) -> String {
        "at \(date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, calendar: calendar, timeZone: calendar.timeZone)))"
    }
}
