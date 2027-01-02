import AppIntents

struct KevinAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: StartDriveModeIntent(),
            phrases: ["Start Drive Mode in \(.applicationName)", "Start \(.applicationName) Drive Mode"],
            shortTitle: "Start Drive Mode", systemImageName: "car.fill")
        AppShortcut(
            intent: TriageNextBlockedIntent(),
            phrases: ["Triage next blocked in \(.applicationName)", "Show my next blocked agent in \(.applicationName)"],
            shortTitle: "Triage Next Blocked", systemImageName: "hand.raised.fill")
        AppShortcut(
            intent: OpenUsageIntent(),
            phrases: ["Open usage in \(.applicationName)", "Show \(.applicationName) usage"],
            shortTitle: "Open Usage", systemImageName: "chart.bar.fill")
    }
}
