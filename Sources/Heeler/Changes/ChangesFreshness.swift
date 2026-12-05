import Foundation
import os

private final class ChangesFreshnessFormatters: @unchecked Sendable {
    let time: DateFormatter
    let date: DateFormatter

    init() {
        let time = DateFormatter()
        time.timeStyle = .short
        time.dateStyle = .none
        let date = DateFormatter()
        date.timeStyle = .none
        date.dateStyle = .medium
        self.time = time
        self.date = date
    }
}

/// A read time describes the content on screen, never a refresh attempt.
struct ChangesFreshness: Equatable {
    private static let formatters = OSAllocatedUnfairLock(initialState: ChangesFreshnessFormatters())

    let readAt: Date

    func text(
        relativeTo now: Date, locale: Locale = .current,
        calendar: Calendar = .current, timeZone: TimeZone = .current
    ) -> String {
        let readTime = Self.readTime(
            readAt, relativeTo: now, locale: locale, calendar: calendar, timeZone: timeZone)
        return String(localized: "Possibly incomplete · \(readTime)")
    }

    func accessibilitySummary(relativeTo now: Date, locale: Locale = .current) -> String {
        let readTime = Self.readTime(readAt, relativeTo: now, locale: locale)
        return String(localized: "Possibly incomplete. \(readTime).")
    }

    static func readTime(
        _ readAt: Date, relativeTo now: Date, locale: Locale = .current,
        calendar: Calendar = .current, timeZone: TimeZone = .current
    ) -> String {
        var mutableCalendar = calendar
        mutableCalendar.timeZone = timeZone
        let resolvedCalendar = mutableCalendar
        let isSameDay = resolvedCalendar.isDate(readAt, inSameDayAs: now)
        let (time, day): (String, String?) = formatters.withLock { formatters in
            if formatters.time.locale != locale { formatters.time.locale = locale }
            if formatters.time.calendar != resolvedCalendar { formatters.time.calendar = resolvedCalendar }
            if formatters.time.timeZone != timeZone { formatters.time.timeZone = timeZone }
            let time = formatters.time.string(from: readAt)
            if isSameDay { return (time, nil) }
            if formatters.date.locale != locale { formatters.date.locale = locale }
            if formatters.date.calendar != resolvedCalendar { formatters.date.calendar = resolvedCalendar }
            if formatters.date.timeZone != timeZone { formatters.date.timeZone = timeZone }
            return (time, formatters.date.string(from: readAt))
        }
        if let day {
            return String(localized: "Read \(day) at \(time)")
        }
        return String(localized: "Read at \(time)")
    }
}
