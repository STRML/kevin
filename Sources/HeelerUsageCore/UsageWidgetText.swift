import Foundation

// Selection and copy every Usage widget shares, on iOS and the Watch.

/// Which windows a size with room for one or two shows.
enum UsageLimitsPick {
    /// The entries a size with every program shows: those not left out, or
    /// all of them when every one is, so the widget still says why.
    static func visibleEntries(_ limits: [UsageWidgetSnapshot.Limits]) -> [UsageWidgetSnapshot.Limits] {
        let visible = limits.filter { $0.leftOut == nil }
        return visible.isEmpty ? limits : visible
    }

    /// The chosen program, left out or not, or with none chosen the shown
    /// one whose running window is closest to its limit, so a program with
    /// its limits off is not the default.
    static func program(
        _ limits: [UsageWidgetSnapshot.Limits], preferring program: String?, now: Date
    ) -> UsageWidgetSnapshot.Limits? {
        if let program { return limits.first { $0.program == program } }
        let visible = visibleEntries(limits)
        let reporting = visible.filter { tightest($0.windows, now: now) != nil }
        return reporting.max {
            (tightest($0.windows, now: now)?.usedPercent ?? 0) < (tightest($1.windows, now: now)?.usedPercent ?? 0)
        } ?? visible.first
    }

    /// Every entry of that program: its own, or each of its Accounts'.
    static func entries(
        _ limits: [UsageWidgetSnapshot.Limits], preferring program: String?, now: Date
    ) -> [UsageWidgetSnapshot.Limits] {
        guard let chosen = self.program(limits, preferring: program, now: now)?.program else { return [] }
        let entries = limits.filter { $0.program == chosen }
        return program == nil ? visibleEntries(entries) : entries
    }

    /// The one reading the circular and inline sizes hold: a program's
    /// soonest window, or with several Accounts the running window closest
    /// to its limit, so the Account it names is the one to watch.
    static func reading(
        _ entries: [UsageWidgetSnapshot.Limits], now: Date
    ) -> (limits: UsageWidgetSnapshot.Limits, window: UsageWidgetSnapshot.Window)? {
        if entries.count > 1 {
            let closest = entries.compactMap { limits in
                running(limits.windows, now: now).max(by: lessUsed).map { (limits: limits, window: $0) }
            }
            .max { lessUsed($0.window, $1.window) }
            if let closest { return closest }
        }
        return entries.lazy.compactMap { limits in
            shortest(limits.windows, now: now).map { (limits: limits, window: $0) }
        }.first
    }

    /// The most used window still running; an ended window only when no
    /// other is left.
    static func tightest(_ windows: [UsageWidgetSnapshot.Window], now: Date) -> UsageWidgetSnapshot.Window? {
        running(windows, now: now).max(by: lessUsed) ?? windows.first
    }

    /// The window that resets soonest, the one an agent runs into first.
    static func shortest(_ windows: [UsageWidgetSnapshot.Window], now: Date) -> UsageWidgetSnapshot.Window? {
        running(windows, now: now).min { ($0.resetsAt ?? .distantFuture) < ($1.resetsAt ?? .distantFuture) }
            ?? windows.first
    }

    private static func running(_ windows: [UsageWidgetSnapshot.Window], now: Date) -> [UsageWidgetSnapshot.Window] {
        windows.filter { !$0.isExpired(at: now) && $0.usedPercent != nil }
    }

    private static func lessUsed(_ lhs: UsageWidgetSnapshot.Window, _ rhs: UsageWidgetSnapshot.Window) -> Bool {
        (lhs.usedPercent ?? 0) < (rhs.usedPercent ?? 0)
    }

    /// The running window closest to its limit on any Host, for a surface
    /// with no Host to choose. Entries left out and ended windows do not
    /// count, so an ended full window cannot hide a running one.
    static func highestPressureAcrossHosts(
        snapshot: UsageWidgetSnapshot, now: Date
    ) -> (host: UsageWidgetSnapshot.Host, limits: UsageWidgetSnapshot.Limits, window: UsageWidgetSnapshot.Window)? {
        snapshot.hosts
            .flatMap { host in
                host.limits.filter { $0.leftOut == nil }.flatMap { limits in
                    running(limits.windows, now: now).map { (host: host, limits: limits, window: $0) }
                }
            }
            .max { lessUsed($0.window, $1.window) }
    }

    /// The soonest window, then the most used of the rest.
    static func lockScreen(_ windows: [UsageWidgetSnapshot.Window], now: Date) -> [UsageWidgetSnapshot.Window] {
        guard let first = shortest(windows, now: now) else { return [] }
        let rest = windows.filter { $0.id != first.id }
        return [first] + (tightest(rest, now: now).map { [$0] } ?? [])
    }
}

enum UsageWidgetText {
    static var windowReset: String { String(localized: "Reset · usage unknown") }

    static var noLimits: String { String(localized: "No Usage Limits reported.") }

    /// After an hour a reading reads as stale.
    static let staleAfter: TimeInterval = 3_600

    static func isStale(_ readAt: Date, now: Date) -> Bool {
        now.timeIntervalSince(readAt) >= staleAfter
    }

    /// "Updated 5:38 PM", or the day for an older reading.
    static func updated(_ readAt: Date, now: Date) -> String {
        let when = Calendar.current.isDate(readAt, inSameDayAs: now)
            ? readAt.formatted(date: .omitted, time: .shortened)
            : readAt.formatted(.dateTime.month(.abbreviated).day())
        return String(localized: "Updated \(when)")
    }

    static func range(_ range: AgentUsageRange) -> String {
        switch range {
        case .today: String(localized: "Today")
        case .last7Days: String(localized: "Last 7 days")
        case .last30Days: String(localized: "Last 30 days")
        }
    }

    static func rangeShort(_ range: AgentUsageRange) -> String {
        switch range {
        case .today: String(localized: "Today")
        case .last7Days: String(localized: "7 days")
        case .last30Days: String(localized: "30 days")
        }
    }

    /// The inline Lock Screen figure with its range: "$12 last 7 days".
    static func inline(_ figure: String, range: AgentUsageRange) -> String {
        switch range {
        case .today: String(localized: "\(figure) today")
        case .last7Days: String(localized: "\(figure) last 7 days")
        case .last30Days: String(localized: "\(figure) last 30 days")
        }
    }

    static func cost(_ value: Double?, locale: Locale) -> String {
        AgentUsageStyle.cost(value, locale: locale)
    }

    /// "$12.40 est.", beside a token figure.
    static func estimated(_ value: Double?, locale: Locale) -> String {
        String(localized: "\(cost(value, locale: locale)) est.")
    }

    /// A cost from its cents, or with `cents` off its whole dollars, down
    /// to "US$1.23M", for a figure that shortens rather than truncates.
    static func costVariants(_ value: Double?, cents: Bool = true, locale: Locale) -> [String] {
        guard let value else { return [cost(nil, locale: locale)] }
        let compact = value.formatted(
            .currency(code: "USD").notation(.compactName).precision(.significantDigits(1...3)).locale(locale))
        let whole = AgentUsageStyle.shortCost(value, locale: locale)
        return cents ? [cost(value, locale: locale), whole, compact] : [whole, compact]
    }

    static func tokens(_ value: Int64, locale: Locale) -> String {
        String(localized: "\(AgentUsageStyle.tokens(value, locale: locale)) tokens")
    }

    static func value(_ summary: UsageWidgetSnapshot.Summary, metric: AgentUsageMetric, locale: Locale) -> String {
        switch metric {
        case .cost: AgentUsageStyle.cost(summary.cost, locale: locale)
        case .tokens: AgentUsageStyle.tokens(summary.tokens, locale: locale)
        }
    }

    /// A Lock Screen figure: whole dollars past $1,000.
    static func short(_ summary: UsageWidgetSnapshot.Summary, metric: AgentUsageMetric, locale: Locale) -> String {
        switch metric {
        case .cost: AgentUsageStyle.shortCost(summary.cost, locale: locale)
        case .tokens: AgentUsageStyle.tokens(summary.tokens, locale: locale)
        }
    }

    static func axis(_ value: Double, metric: AgentUsageMetric, locale: Locale) -> String {
        switch metric {
        // Compact, so thousands do not squeeze the plot: "$2K".
        case .cost:
            value.formatted(
                .currency(code: "USD").notation(.compactName).precision(.significantDigits(1...2)).locale(locale))
        case .tokens:
            AgentUsageStyle.tokens(Int64(value), locale: locale)
        }
    }

    static func percent(_ value: Double?) -> String {
        guard let value else { return "–" }
        return (value / 100).formatted(.percent.precision(.fractionLength(0)))
    }

    static func countdown(to reset: Date, now: Date) -> String {
        AgentUsageStyle.countdown(to: reset, now: now, locale: .current)
    }

    /// "resets in 1h 48m · 7:26 PM", the day added when it is not today.
    static func resetLine(_ window: UsageWidgetSnapshot.Window, now: Date) -> String {
        guard let reset = window.resetsAt else { return window.isExpired(at: now) ? windowReset : "" }
        if window.isExpired(at: now) { return windowReset }
        return String(localized: "resets in \(countdown(to: reset, now: now)) · \(clock(reset, now: now))")
    }

    /// "resets 7:26 PM", or "resets Oct 30" when it is not today, beside a
    /// countdown that gives the rest; nil once the window has ended.
    static func resetDay(_ window: UsageWidgetSnapshot.Window, now: Date) -> String? {
        guard let reset = window.resetsAt, !window.isExpired(at: now) else { return nil }
        let when = Calendar.current.isDate(reset, inSameDayAs: now)
            ? reset.formatted(date: .omitted, time: .shortened)
            : reset.formatted(.dateTime.month(.abbreviated).day())
        return String(localized: "resets \(when)")
    }

    /// Where a program's windows came from, as clock times that a widget
    /// does not have to keep redrawing.
    static func source(_ limits: UsageWidgetSnapshot.Limits) -> String? {
        guard let observed = limits.observedAt else { return nil }
        let time = observed.formatted(date: .omitted, time: .shortened)
        if limits.isLastReading { return String(localized: "Last reading · as of \(time)") }
        switch limits.source {
        case .lastSession: return String(localized: "Last session · as of \(time)")
        case .program: return String(localized: "From \(limits.name) · as of \(time)")
        case nil: return nil
        }
    }

    /// A medium widget's foot: only a reading that is not the program's
    /// own current answer is called out.
    static func shortSource(_ limits: UsageWidgetSnapshot.Limits, now: Date) -> String? {
        guard let observed = limits.observedAt else { return nil }
        let time = clock(observed, now: now)
        if limits.isLastReading { return String(localized: "Last reading · \(time)") }
        return limits.source == .lastSession ? String(localized: "Last session · \(time)") : nil
    }

    static func clock(_ date: Date, now: Date) -> String {
        Calendar.current.isDate(date, inSameDayAs: now)
            ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.month(.abbreviated).day().hour().minute())
    }

    /// A chart's `YYYY-MM-DD` day, read in UTC so it never shifts again.
    static func day(_ day: String, weekday: Bool, locale: Locale) -> String {
        let parts = day.split(separator: "-").compactMap { Int($0) }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        guard parts.count == 3,
            let date = calendar.date(from: DateComponents(year: parts[0], month: parts[1], day: parts[2]))
        else { return day }
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: .gmt)
        return weekday
            ? date.formatted(style.weekday(.abbreviated))
            : date.formatted(style.month(.abbreviated).day())
    }
}
