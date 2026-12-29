import SwiftUI

@main
struct HeelerWatchApp: App {
    @State private var store: WatchAppStore
    @State private var selectedTab: WatchRootTab
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let store = WatchAppStore()
        _store = State(initialValue: store)
        _selectedTab = State(initialValue: store.preferredInitialTab)
    }

    var body: some Scene {
        let store = store
        WindowGroup {
            TabView(selection: $selectedTab) {
                NavigationStack {
                    WatchActionQueueView(store: store)
                }
                .tag(WatchRootTab.needsYou)

                NavigationStack {
                    WatchAgentsView(store: store)
                }
                .tag(WatchRootTab.agents)

                NavigationStack {
                    WatchUsageView(store: store)
                }
                .tag(WatchRootTab.usage)
            }
            .tabViewStyle(.page)
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active, store.isPhoneReachable {
                    Task { await store.refresh(enrichAgentID: nil) }
                }
            }
        }
        .backgroundTask(.watchConnectivity) {
            await store.drainWatchConnectivityBackgroundTask()
        }
    }
}
