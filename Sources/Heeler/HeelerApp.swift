import Darwin
import SwiftUI

@_silgen_name("heeler_repair_environ_for_ghostty")
func heelerRepairEnvironForGhostty() -> Int

/// App entry point. M0 ships only the buildable skeleton; the Console UI
/// arrives in M1 once the Transport underneath it exists.
@main
struct HeelerApp: App {
    /// APNs delivers device tokens through UIApplicationDelegate callbacks
    /// only, so push bootstrap (#71) needs this adaptor.
    @UIApplicationDelegateAdaptor(PushRegistrationDelegate.self)
    private var pushDelegate
    @State private var demoSession = InteractiveDemoSession()
    /// The aggregate phase across every window: active while any one is.
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // Ensure TERM_PROGRAM is present before libghostty caches
        // global.environ so ghostty_config_finalize's TERM_PROGRAM scan always
        // hits a match and exits before reaching a trailing NULL entry
        // (build 155 crash AGpua5ayTWb6lLoZ1WT0jXA: x8=17, x9=16, x12=0x0).
        setenv("TERM_PROGRAM", "kevin", 0)
        // Pick the first locale accepted by libc on this device so libghostty's
        // ensureLocale() succeeds on setlocale(LC_ALL, "") and never reaches
        // unsetenv("LANG"), which shrinks Darwin's environ without updating
        // Zig's cached std.os.environ.len and crashes ghostty_config_finalize
        // with a NULL deref (Lakr233/libghostty-spm#131, #132).
        let localeCandidates = ["en_US.UTF-8", "C.UTF-8", "C"]
        var workingLocale = localeCandidates.first { setlocale(LC_ALL, $0) != nil } ?? "C"
        setenv("LC_ALL", workingLocale, 1)
        setenv("LANG", workingLocale, 1)
        if setlocale(LC_ALL, "") == nil {
            workingLocale = "C"
            setenv("LC_ALL", "C", 1)
            setenv("LANG", "C", 1)
            _ = setlocale(LC_ALL, "C")
        }
        PerfTrace.startIfEnabled()
        DiagnosticsRuntime.start()
        _ = heelerRepairEnvironForGhostty()
        AppLog.event(.info, .app, "Configured libc locale before Ghostty init", fields: ["locale": workingLocale])
        Task.detached(priority: .utility) {
            try? ImagePreparer.cleanupRemnants()
            try? FilePreparer.cleanupRemnants()
        }
    }

    var body: some Scene {
        // Valued by the Agent a window shows, so Open in New Window and a
        // dragged Console row each get a window restored to their Agent. A
        // cold launch opens the Console with no value.
        WindowGroup(for: AgentRoute.self) { $route in
            #if DEBUG && targetEnvironment(simulator)
                if DemoScreenshotMode.isEnabled {
                    DemoScreenshotRootView()
                } else if demoSession.isActive {
                    DemoScreenshotRootView(isInteractive: true) {
                        demoSession.exit()
                    }
                } else {
                    productionContent(route: $route)
                }
            #else
                if demoSession.isActive {
                    DemoScreenshotRootView(isInteractive: true) {
                        demoSession.exit()
                    }
                } else {
                    productionContent(route: $route)
                }
            #endif
        }
        .handlesExternalEvents(matching: ["*"])
        .commands { ConsoleCommands() }
        // Keeps the Usage widgets current while the app is closed.
        .backgroundTask(.appRefresh(AgentUsageBackgroundRefresh.identifier)) { [pushDelegate] in
            #if DEBUG && targetEnvironment(simulator)
                guard !DemoScreenshotMode.isEnabled else { return }
            #endif
            await pushDelegate.appModel.refreshUsageInBackground()
        }
        .onChange(of: scenePhase, initial: true) {
            MainThreadStallMonitor.shared.setActive(scenePhase == .active)
        }
        .onChange(of: scenePhase) {
            #if DEBUG && targetEnvironment(simulator)
                guard !DemoScreenshotMode.isEnabled else { return }
            #endif
            guard !demoSession.isActive else { return }
            pushDelegate.appModel.scenePhaseDidChange(scenePhase)
        }
    }

    private func productionContent(route: Binding<AgentRoute?>) -> some View {
        ContentView(app: pushDelegate.appModel, windowRoute: route)
            .environment(demoSession)
    }
}
