import SwiftUI

/// Why one Host cannot connect, for the Console's connection sheet. Exists
/// only while the Host is reconnecting, stopped on a failure, or dialing a
/// retry after one; its inventory is empty then, so the sheet replaces
/// expanding the Host.
struct HostConnectionDetailPresentation: Equatable {
    /// The Server whose failure is shown, by its catalog record.
    let hostID: Host.ID
    let hostName: String
    let address: String
    let title: String
    let tone: HostConnectionTone
    /// "Attempt 3" while automatic recovery runs.
    let attempt: String?
    /// The failure shown; while dialing, the one the retry answers.
    let failure: TransportError
    let summary: String
    let detail: String?
    /// Only once nothing but the user can change the outcome; see Transport
    /// Error Presentation in `CONTEXT.md`.
    let recoverySuggestion: String?
    /// A connection attempt is dialing right now. Automatic recovery instead
    /// spends most of its time waiting out a backoff, which Retry Now cuts
    /// short.
    let isDialing: Bool
    /// The Host is still trying (dialing, or reconnecting on its own), so
    /// the user can stop it instead of waiting for a timeout.
    private(set) var canStop: Bool

    /// Why a Host cannot connect, from the Servers it has on: the connection
    /// is the Host's (ADR 0058). Nil while any Server is connected, since
    /// the Host then is. Otherwise the Server the Host's condition reads as
    /// (`ConsoleHostStatusPresentation.ranked`) explains it, or the next one
    /// with a failure to show, under the Host's name alone. Stop Connecting
    /// reaches every Server, so it is offered while any of them is still
    /// trying, whichever one explains the Host.
    init?(
        group: ConsoleHostSectionGroup,
        statuses: [Host.ID: EventsSessionStatus],
        standingFailures: [Host.ID: TransportError],
        lastFailure: TransportError? = nil
    ) {
        guard !group.servers.contains(where: { statuses[$0.id] == .connected }) else { return nil }
        let explained = ConsoleHostStatusPresentation.ranked(
            group, statuses: statuses, standingFailures: standingFailures
        ).lazy.compactMap { condition -> Self? in
            guard let server = group.servers.first(where: { $0.id == condition.serverID }) else {
                return nil
            }
            return Self(
                host: server, named: group.name, status: statuses[server.id],
                standingFailure: standingFailures[server.id], lastFailure: lastFailure)
        }.first
        guard var explained else { return nil }
        explained.canStop = group.servers.contains { server in
            switch statuses[server.id] {
            case .connecting, .reconnecting: true
            default: false
            }
        }
        self = explained
    }

    /// `lastFailure` is what the sheet saw before its own Retry Now: a
    /// reconnecting Host's retry dials without a standing failure, and the
    /// sheet must stay to show it. `name` is the Host's, where the sheet
    /// speaks for the Host and not this one Server of it.
    init?(
        host: Host, named name: String? = nil, status: EventsSessionStatus?,
        standingFailure: TransportError?, lastFailure: TransportError? = nil
    ) {
        let failure: TransportError
        switch status {
        case .reconnecting(let attempt, _, let retrying):
            failure = retrying
            title = String(localized: "Reconnecting")
            tone = .reconnecting
            self.attempt = String(localized: "Attempt \(attempt)")
            isDialing = false
            canStop = true
        case .failed(let stopped):
            failure = stopped
            title = String(localized: "Can't Connect")
            tone = .unavailable
            attempt = nil
            isDialing = false
            canStop = false
        case .connecting:
            guard let previous = standingFailure ?? lastFailure else { return nil }
            failure = previous
            title = String(localized: "Connecting…")
            tone = .pending
            attempt = nil
            isDialing = true
            canStop = true
        default:
            return nil
        }
        hostID = host.id
        hostName = name ?? host.displayName
        address = host.connectionSummary
        self.failure = failure
        let presentation = failure.presentation(usesHerdrEndpoint: host.herdrEndpoint != nil)
        summary = presentation.summary
        detail = Self.readableDetail(presentation.detail)
        let isStopped = if case .failed = status { true } else { false }
        recoverySuggestion = isStopped ? presentation.recoverySuggestion : nil
    }

    /// Translates raw `SSHError` case names produced by `String(describing:)`
    /// into clear prose while leaving real messages and paths intact.
    static func readableDetail(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        switch trimmed {
        case "connectionFailed":
            return String(localized: "Could not reach the SSH server.")
        case "targetUnreachable":
            return String(localized: "The Host is unreachable on this network.")
        case "invalidEndpoint":
            return String(localized: "The Host address or port is invalid.")
        case "algorithmNegotiationFailed":
            return String(localized: "SSH key or cipher negotiation failed.")
        case "connectionInvalidated":
            return String(localized: "The SSH connection was interrupted.")
        default:
            return raw
        }
    }

    var isMonospacedDetail: Bool {
        guard let detail else { return false }
        return detail.contains("/") || detail.contains("\\") || detail.contains(":")
    }
}

/// The sheet a failing Host opens instead of expanding.
struct HostConnectionDetailView: View {
    let presentation: HostConnectionDetailPresentation
    let host: Host
    let catalog: HostStore
    /// The presenting Console's: inside the sheet, the size class describes
    /// the sheet, not the screen.
    let sheetPresentation: ConsoleSheetPresentation
    let isRetryInFlight: Bool
    /// Stops the Host's attempt; nil where stopping is not offered.
    var onStop: (() -> Void)? = nil
    /// Acknowledges this connection error until the next clean connection;
    /// nil when already acknowledged or not offered.
    var onAcknowledge: (() -> Void)? = nil
    let onRetry: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var measuredCompactHeight: CGFloat = 340

    var body: some View {
        NavigationStack {
            HostConnectionDetailContent(
                presentation: presentation, host: host, catalog: catalog,
                sheetPresentation: sheetPresentation,
                isRetryInFlight: isRetryInFlight, onStop: onStop,
                onAcknowledge: onAcknowledge, onRetry: onRetry,
                onMeasureCompactHeight: { height in
                    let clamped = min(max(height.rounded(.up), 270), 540)
                    if abs(clamped - measuredCompactHeight) >= 4 {
                        measuredCompactHeight = clamped
                    }
                }
            )
            .toolbar {
                // A form sheet has no grabber to pull down.
                if sheetPresentation == .form {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { dismiss() }
                    }
                }
            }
        }
        .modifier(
            ConsoleStatusSheetPresentationModifier(
                presentation: sheetPresentation,
                compactDetentHeight: measuredCompactHeight))
    }
}

/// One failing Host's failure and Retry Now, inside a navigation stack: its
/// own sheet's root, or pushed from the sheet listing several Hosts.
struct HostConnectionDetailContent: View {
    let presentation: HostConnectionDetailPresentation
    let host: Host
    let catalog: HostStore
    let sheetPresentation: ConsoleSheetPresentation
    let isRetryInFlight: Bool
    var onStop: (() -> Void)? = nil
    var onAcknowledge: (() -> Void)? = nil
    let onRetry: () -> Void
    var onMeasureCompactHeight: ((CGFloat) -> Void)? = nil

    @State private var isEditing = false
    @State private var cardHeight: CGFloat = 0
    @State private var footerHeight: CGFloat = 0

    var body: some View {
        ScrollView {
            statusCard
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, 12)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    cardHeight = height
                    reportCompactHeight()
                }
        }
        .consoleSheetPage()
        // Pinned: however long the failure's detail, the actions stay in reach.
        .safeAreaInset(edge: .bottom) {
            actionFooter
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height in
                    footerHeight = height
                    reportCompactHeight()
                }
        }
        .navigationTitle(presentation.hostName)
        .navigationBarTitleDisplayMode(.inline)
        .modifier(StatusFormPageBackground(presentation: sheetPresentation))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("Edit") { isEditing = true }
            }
        }
        .sheet(isPresented: $isEditing) {
            // A full form over the shorter one, so the stack reads as one
            // card rather than two sheet styles layered.
            HostFormView(store: catalog, editing: catalog.machine(containing: host.id)?.formRecord ?? host)
                .modifier(ConsoleSheetPresentationModifier(presentation: sheetPresentation))
        }
    }

    private func reportCompactHeight() {
        guard cardHeight > 0, footerHeight > 0 else { return }
        // Reserve inline navigation bar + grabber chrome (~68 pt).
        onMeasureCompactHeight?(cardHeight + footerHeight + 68)
    }

    private var statusCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                HostStatusGlyph(tone: presentation.tone)
                Text(presentation.title)
                    .font(.headline)
                Spacer(minLength: 8)
                if let attempt = presentation.attempt {
                    Text(attempt)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(.quaternary, in: Capsule())
                }
            }

            HStack(spacing: 6) {
                Image(systemName: "network")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
                Text(
                    presentation.isDialing
                        ? String(localized: "Connecting to \(presentation.address)…")
                        : presentation.address
                )
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            }

            Divider()
                .opacity(0.45)

            VStack(alignment: .leading, spacing: 5) {
                if presentation.isDialing {
                    Text("Previous attempt")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .textCase(.uppercase)
                }
                Text(presentation.summary)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(presentation.isDialing ? .secondary : .primary)
                if let detail = presentation.detail {
                    Text(detail)
                        .font(presentation.isMonospacedDetail ? .footnote.monospaced() : .footnote)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if let suggestion = presentation.recoverySuggestion {
                    Text(suggestion)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.5)
        )
    }

    private var actionFooter: some View {
        let maxButtonWidth: CGFloat = sheetPresentation == .form ? 360 : .infinity
        let showStop = presentation.canStop && onStop != nil
        let showAck = onAcknowledge != nil
        return VStack(spacing: 10) {
            retryButton
                .frame(maxWidth: maxButtonWidth)

            if showStop || showAck {
                HStack(spacing: 10) {
                    if let onStop, presentation.canStop {
                        Button(role: .cancel, action: onStop) {
                            Text("Stop Connecting")
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(.secondary)
                        .controlSize(.large)
                        .accessibilityHint(
                            String(localized: "Stops trying to connect without waiting for a timeout. The Host stays paused until you retry."))
                    }
                    if let onAcknowledge {
                        Button(action: onAcknowledge) {
                            Text("Acknowledge")
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .tint(.secondary)
                        .controlSize(.large)
                        .accessibilityIdentifier("host.connection.acknowledge")
                        .accessibilityHint(
                            String(localized: "Hides this connection error until the Host connects and disconnects again."))
                    }
                }
                .frame(maxWidth: maxButtonWidth)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 20)
        .padding(.top, 10)
        // A form has no home indicator below it: the button sits as
        // far from the sheet's bottom edge as from its sides.
        .padding(.bottom, sheetPresentation == .form ? 20 : 12)
    }

    @ViewBuilder
    private var retryButton: some View {
        let busy = isRetryInFlight || presentation.isDialing
        Button(action: onRetry) {
            Text(busy ? "Connecting…" : "Retry Now")
                .font(.body.weight(.semibold))
                // An overlay, not a sibling: the spinner is taller than the
                // label and would grow the button.
                .overlay(alignment: .leading) {
                    if busy {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                            .offset(x: -26)
                    }
                }
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        // Busy keeps the prominent look rather than a disabled gray, so the
        // spinner reads as work under way.
        .allowsHitTesting(!busy)
        .accessibilityAddTraits(busy ? .updatesFrequently : [])
    }
}

/// A regular-width status sheet's page ground, the same whether the page is
/// the sheet's root or pushed from its list, where navigation would
/// otherwise back the pushed page with its own.
private struct StatusFormPageBackground: ViewModifier {
    let presentation: ConsoleSheetPresentation

    @ViewBuilder
    func body(content: Content) -> some View {
        switch presentation {
        case .form:
            content.containerBackground(
                ConsoleStatusSheetPresentationModifier.formBackground, for: .navigation)
        case .inheritedSheet:
            content
        }
    }
}
