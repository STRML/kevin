import SwiftUI
import WidgetKit

struct StartDriveModeControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: AppIdentity.qualified("control.drive-mode")) {
            ControlWidgetButton(action: StartDriveModeIntent()) {
                Label("Drive Mode", systemImage: "car.fill")
            }
        }
        .displayName("Start Drive Mode")
        .description("Opens Drive Mode in Kevin.")
    }
}

struct TriageNextBlockedControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: AppIdentity.qualified("control.next-blocked")) {
            ControlWidgetButton(action: TriageNextBlockedIntent()) {
                Label("Next Blocked", systemImage: "hand.raised.fill")
            }
        }
        .displayName("Triage Next Blocked")
        .description("Opens the next Agent waiting on you in Kevin.")
    }
}

struct OpenUsageControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: AppIdentity.qualified("control.usage")) {
            ControlWidgetButton(action: OpenUsageIntent()) {
                Label("Usage", systemImage: "chart.bar.fill")
            }
        }
        .displayName("Open Usage")
        .description("Opens Usage in Kevin.")
    }
}
