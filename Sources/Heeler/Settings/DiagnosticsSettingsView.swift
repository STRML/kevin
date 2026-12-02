import SwiftUI

/// Settings › Diagnostics: the crashes and hangs MetricKit reported and the stalls the
/// watchdog noticed, each shareable as the JSON file that is also copied to a Mac Host.
struct DiagnosticsSettingsView: View {
    let store: DiagnosticsStore

    var body: some View {
        List {
            if store.reports.isEmpty {
                Section {
                    Text("No crashes or hangs reported yet. iOS delivers them the next time Kevin launches.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("diagnostics.empty")
                }
            } else {
                Section {
                    ForEach(store.reports) { report in
                        DiagnosticReportRow(report: report, fileURL: store.url(for: report))
                    }
                } footer: {
                    Text("Each report is also copied to ~/Library/Logs/Kevin/diagnostics on a connected Mac.")
                }
            }
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DiagnosticReportRow: View {
    let report: DiagnosticReport
    let fileURL: URL

    private static let shownFrames = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(report.kind.title).font(.headline)
                Spacer()
                Text(report.date.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                ShareLink(item: fileURL) {
                    Image(systemName: "square.and.arrow.up")
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Share \(report.kind.title)")
                .accessibilityIdentifier("diagnostics.share.\(report.id)")
            }
            Text(report.headline).font(.subheadline)
            ForEach(Array(report.frames.prefix(Self.shownFrames).enumerated()), id: \.offset) { _, frame in
                Text(frame)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("diagnostics.row.\(report.id)")
    }
}

extension DiagnosticReport.Kind {
    var title: String {
        switch self {
        case .crash: String(localized: "Crash")
        case .hang: String(localized: "Hang")
        case .cpu: String(localized: "CPU exception")
        case .diskWrite: String(localized: "Disk writes")
        case .watchdog: String(localized: "Stall")
        case .memory: String(localized: "Memory")
        }
    }
}
