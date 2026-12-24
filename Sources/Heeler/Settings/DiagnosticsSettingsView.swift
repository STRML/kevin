import SwiftUI

/// Settings › Diagnostics: remote log streaming to a connected host's `~/.kevin/logs`,
/// plus the crashes and hangs MetricKit reported and the stalls the watchdog noticed.
struct DiagnosticsSettingsView: View {
    let store: DiagnosticsStore
    var hosts: [Host] = []
    var connectedHostIDs: Set<Host.ID> = []
    var streamer: RemoteLogStreamer? = nil

    @State private var isFlushing = false

    var body: some View {
        List {
            if let streamer {
                remoteLogStreamSection(streamer)
            }
            if store.reports.isEmpty {
                Section("Crash & Hang Reports") {
                    Text("No crashes or hangs reported yet. iOS delivers them the next time Kevin launches.")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("diagnostics.empty")
                }
            } else {
                Section {
                    ForEach(store.reports) { report in
                        DiagnosticReportRow(report: report, fileURL: store.url(for: report))
                    }
                } header: {
                    Text("Crash & Hang Reports")
                } footer: {
                    Text("Each report is also copied to ~/Library/Logs/Kevin/diagnostics on a connected Mac.")
                }
            }
        }
        .navigationTitle("Diagnostics")
        .navigationBarTitleDisplayMode(.inline)
    }

    @ViewBuilder
    private func remoteLogStreamSection(_ streamer: RemoteLogStreamer) -> some View {
        @Bindable var settings = streamer.settings
        Section {
            Toggle("Stream App & Crash Logs", isOn: $settings.isEnabled)
                .accessibilityIdentifier("diagnostics.stream.toggle")
            if settings.isEnabled {
                if hosts.isEmpty {
                    Text("Add a host first to stream logs to ~/.kevin/logs.")
                        .foregroundStyle(.secondary)
                } else {
                    let connectedMachines = Set(
                        hosts.filter { connectedHostIDs.contains($0.id) }.map(HostMachine.Connection.init))
                    let uniqueHosts = Self.deduplicatedHosts(
                        hosts, connectedHostIDs: connectedHostIDs, selectedID: settings.targetHostID)
                    Picker("Host", selection: $settings.targetHostID) {
                        Text("Select a Host").tag(Host.ID?.none)
                        ForEach(uniqueHosts) { host in
                            let connected = connectedHostIDs.contains(host.id)
                                || connectedMachines.contains(HostMachine.Connection(host))
                            Text(connected ? "\(host.hostName) (Connected)" : host.hostName)
                                .tag(Optional(host.id))
                        }
                    }
                    .accessibilityIdentifier("diagnostics.stream.hostPicker")
                }
                Toggle("Include System Logs (OSLog)", isOn: $settings.includeOSLog)
                    .accessibilityIdentifier("diagnostics.stream.oslogToggle")
                LabeledContent("Destination") {
                    Text("~/.kevin/logs")
                        .font(.footnote.monospaced())
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Status") {
                    statusLabel(streamer.status)
                }
                .accessibilityIdentifier("diagnostics.stream.status")
                if let synced = streamer.lastSyncedAt {
                    LabeledContent("Last Synced") {
                        Text(synced.formatted(date: .omitted, time: .standard))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if streamer.bytesSent > 0 || streamer.crashReportsSent > 0 {
                    LabeledContent("Streamed") {
                        let bytes = ByteCountFormatter.string(
                            fromByteCount: Int64(clamping: streamer.bytesSent), countStyle: .file)
                        let summary =
                            streamer.crashReportsSent > 0
                            ? "\(bytes) · \(streamer.crashReportsSent) crash reports"
                            : bytes
                        Text(summary)
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                if settings.targetHostID != nil {
                    HStack {
                        Button("Flush Now") {
                            Task {
                                isFlushing = true
                                await streamer.flushNow()
                                isFlushing = false
                            }
                        }
                        .disabled(isFlushing)
                        .accessibilityIdentifier("diagnostics.stream.flush")
                        Spacer()
                        Button("Write Test Log") {
                            AppLog.event(
                                .info, .app, "Diagnostic test log entry from Settings",
                                fields: ["trigger": "manual"])
                            Task {
                                isFlushing = true
                                await streamer.flushNow()
                                isFlushing = false
                            }
                        }
                        .disabled(isFlushing)
                        .accessibilityIdentifier("diagnostics.stream.test")
                    }
                }
            }
        } header: {
            Text("Stream Logs to Host")
        } footer: {
            Text("Appends structured NDJSON app logs (cmux, composer, dialog, terminal, and SSH errors) to ~/.kevin/logs/kevin-YYYY-MM-DD.jsonl and copies crash/hang/stall reports to ~/.kevin/logs/crashes/ on the selected host.")
        }
    }

    @ViewBuilder
    private func statusLabel(_ status: RemoteLogStreamer.Status) -> some View {
        switch status {
        case .disabled:
            Text("Off").foregroundStyle(.secondary)
        case .noHostSelected:
            Text("Choose a host").foregroundStyle(.orange)
        case .waitingForHost:
            Text("Waiting for host").foregroundStyle(.secondary)
        case .streaming:
            Text("Streaming").foregroundStyle(.green)
        case .failed(let message):
            Text(message)
                .font(.caption)
                .foregroundStyle(.red)
                .multilineTextAlignment(.trailing)
        }
    }

    /// Deduplicates multiple server records on the same machine (e.g. cmux + herdr
    /// sharing `hostName`) so each machine appears once in the log-stream picker.
    /// Prefers the currently selected record, then a connected record, then first seen.
    private static func deduplicatedHosts(
        _ hosts: [Host], connectedHostIDs: Set<Host.ID>, selectedID: Host.ID?
    ) -> [Host] {
        var byName: [String: Host] = [:]
        var order: [String] = []
        for host in hosts {
            let key = host.hostName.lowercased()
            guard let existing = byName[key] else {
                byName[key] = host
                order.append(key)
                continue
            }
            if existing.id == selectedID { continue }
            if host.id == selectedID {
                byName[key] = host
                continue
            }
            if !connectedHostIDs.contains(existing.id), connectedHostIDs.contains(host.id) {
                byName[key] = host
            }
        }
        return order.compactMap { byName[$0] }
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
