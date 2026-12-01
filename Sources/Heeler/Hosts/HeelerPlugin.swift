import Foundation

/// A Heeler plugin release number, `major.minor.patch`.
struct PluginVersion: Comparable, Hashable, Sendable, CustomStringConvertible {
    let major: Int
    let minor: Int
    let patch: Int

    init(_ major: Int, _ minor: Int, _ patch: Int) {
        self.major = major
        self.minor = minor
        self.patch = patch
    }

    /// Parses a manifest `version` such as `0.6.0`. A missing patch reads as
    /// 0; a pre-release or build suffix (`-beta.1`, `+abc`) is ignored, so a
    /// pre-release compares equal to its release. Anything else is nil.
    init?(_ string: String) {
        let core = string.prefix { $0 != "-" && $0 != "+" }
        let parts = core.split(separator: ".", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count) else { return nil }
        var numbers: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isASCII), let value = Int(part), value >= 0
            else { return nil }
            numbers.append(value)
        }
        self.init(numbers[0], numbers[1], numbers.count == 3 ? numbers[2] : 0)
    }

    var description: String { "\(major).\(minor).\(patch)" }

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.major, lhs.minor, lhs.patch) < (rhs.major, rhs.minor, rhs.patch)
    }
}

/// The plugin version this app build ships alongside, and the app features
/// that need a newer plugin than earlier releases had.
enum HeelerPluginCompatibility {
    /// `plugin/herdr-plugin.toml`'s version when this app was built. The
    /// shared `plugin/test-vectors/plugin-version-v1.json` pins both sides,
    /// so a plugin release must update this constant too. A Host with a newer
    /// plugin (the plugin branch moved ahead of this build) counts as current.
    static let bundled = PluginVersion(0, 10, 1)
}

/// An app feature that only works with a recent enough Heeler plugin.
/// The sidebar and session thresholds are exact. 0.3.0 gained the Live
/// Activity hook and 0.4.0 its row layout without a version change, so
/// those two notes only say the feature may be missing.
enum HeelerPluginFeature: CaseIterable, Hashable, Sendable {
    /// `sidebar.json`: Sync from plugin and herdr's sidebar fields.
    case sidebarFields
    /// The activity hook pushes Live Activity updates while Heeler is
    /// suspended.
    case liveActivityUpdates
    /// Pushed Live Activity updates carry the Host's Agent List Fields.
    case liveActivityRows
    /// Registrations scoped to a herdr session (ADR 0020).
    case sessionScopedNotifications
    /// Host-side Usage Limits and Token Usage.
    case usage
    /// Usage per Claude Code Account, and the Account file the app edits
    /// (ADR 0030).
    case claudeAccounts
    /// Usage per Codex Account, from the Account file's `programs` (#621).
    case codexAccounts
    /// Antigravity Token Usage, Usage Limits, and Accounts.
    case antigravityUsage

    var minimumVersion: PluginVersion {
        switch self {
        case .sidebarFields, .liveActivityUpdates: PluginVersion(0, 4, 0)
        case .liveActivityRows: PluginVersion(0, 5, 0)
        case .sessionScopedNotifications: PluginVersion(0, 6, 0)
        case .usage: PluginVersion(0, 7, 0)
        case .claudeAccounts: PluginVersion(0, 8, 0)
        case .codexAccounts: PluginVersion(0, 9, 0)
        case .antigravityUsage: PluginVersion(0, 10, 0)
        }
    }

    func isSupported(by version: PluginVersion) -> Bool {
        version >= minimumVersion
    }

    /// What the user loses with `installed`, and which version restores it.
    func requirementNote(installed: PluginVersion) -> String {
        switch self {
        case .usage:
            String(localized: "Usage needs plugin \(String(describing: minimumVersion)) or newer; this Host has \(String(describing: installed)).")
        case .claudeAccounts:
            String(localized: "Claude Code Accounts need plugin \(String(describing: minimumVersion)) or newer; this Host has \(String(describing: installed)).")
        case .codexAccounts:
            String(localized: "Usage counts Codex Accounts from plugin \(String(describing: minimumVersion)); this Host has \(String(describing: installed)).")
        case .antigravityUsage:
            String(localized: "Usage counts Antigravity from plugin \(String(describing: minimumVersion)); this Host has \(String(describing: installed)).")
        case .sidebarFields:
            String(localized: "Sync from plugin and Herdr's sidebar fields need plugin \(String(describing: minimumVersion)) or newer; this Host has \(String(describing: installed)).")
        case .liveActivityUpdates:
            String(localized: "Live Activity updates while Kevin is in the background may need plugin \(String(describing: minimumVersion)) or newer; this Host has \(String(describing: installed)).")
        case .liveActivityRows:
            String(localized: "Background Live Activity updates may not follow your Agent List Fields before plugin \(String(describing: minimumVersion)); this Host has \(String(describing: installed)).")
        case .sessionScopedNotifications:
            String(localized: "Notifications from your other Herdr sessions on this Host may reach this device until the plugin is \(String(describing: minimumVersion)) or newer; this Host has \(String(describing: installed)).")
        }
    }

    /// The notes for the `features` that `installed` lacks. A plugin without
    /// background Live Activity updates has no row layout for them either,
    /// so that second note is left out.
    static func requirements(
        _ features: [HeelerPluginFeature] = allCases, installed: PluginVersion
    ) -> [HeelerPluginRequirement] {
        let missing = features.filter { !$0.isSupported(by: installed) }
        return missing
            .filter { $0 != .liveActivityRows || !missing.contains(.liveActivityUpdates) }
            .map { HeelerPluginRequirement(feature: $0, note: $0.requirementNote(installed: installed)) }
    }
}

/// A feature a Host's plugin is too old for, with the sentence that says so.
struct HeelerPluginRequirement: Hashable, Sendable {
    let feature: HeelerPluginFeature
    let note: String
}

/// The plugin is Herdr TUI's: it cannot be installed into the core daemon,
/// and a tmux or Rex server takes none.
enum HeelerPluginUnavailableError: Error, Sendable {
    case herdrCore
    case tmux
    case rex
}

/// What one Host's plugin read established.
enum HeelerPluginStatus: Equatable, Sendable {
    case checking
    /// The plugin does not run on native Windows Hosts.
    case unsupportedPlatform
    case unsupportedServerKind
    /// The Host could not be asked or did not answer usefully; nothing is
    /// known about the plugin, which is not the same as it being absent.
    case unavailable
    case notInstalled
    case installed(HeelerPluginInstallation)

    /// Maps one `Transport.readHeelerPlugin()` outcome.
    init(_ result: Result<HeelerPluginInstallation?, any Error>) {
        switch result {
        case .success(let installation?): self = .installed(installation)
        case .success(nil): self = .notInstalled
        case .failure(is HeelerPluginUnavailableError): self = .unsupportedServerKind
        case .failure(TransportError.hostFeatureUnavailable): self = .unsupportedPlatform
        case .failure: self = .unavailable
        }
    }

    /// One read over a transport the caller owns.
    static func read(over transport: any Transport) async -> HeelerPluginStatus {
        do {
            return HeelerPluginStatus(.success(try await transport.readHeelerPlugin()))
        } catch {
            return HeelerPluginStatus(.failure(error))
        }
    }

    /// The installed version when it is known to be current: enabled, read
    /// from a fresh manifest, and parseable.
    var confirmedVersion: PluginVersion? {
        guard case .installed(let installation) = self, installation.isEnabled,
            !installation.hasManifestWarning
        else { return nil }
        return installation.parsedVersion
    }

    /// The `features` this Host's confirmed plugin lacks; empty when they
    /// all work or the version is not known well enough to say.
    func requirements(for features: [HeelerPluginFeature]) -> [HeelerPluginRequirement] {
        guard let version = confirmedVersion else { return [] }
        return HeelerPluginFeature.requirements(features, installed: version)
    }

    /// Notification settings' notes for one registered Host. Live Activity
    /// notes apply only while its Live Activity is on.
    func notificationRequirements(liveActivityEnabled: Bool) -> [HeelerPluginRequirement] {
        requirements(
            for: [.sessionScopedNotifications]
                + (liveActivityEnabled ? [.liveActivityUpdates, .liveActivityRows] : []))
    }
}

/// Host detail's text for the plugin row: what the Host's plugin read found.
struct HeelerPluginPresentation: Equatable {
    let value: String

    init(_ status: HeelerPluginStatus) {
        switch status {
        case .checking:
            value = String(localized: "Checking…")
        case .unsupportedPlatform:
            value = String(localized: "Not supported on Windows")
        case .unsupportedServerKind:
            value = String(localized: "Not supported on Herdr Core")
        case .unavailable:
            value = String(localized: "Unknown")
        case .notInstalled:
            value = String(localized: "Not installed")
        case .installed(let installation):
            value = Self.value(of: installation)
        }
    }

    private static func value(of installation: HeelerPluginInstallation) -> String {
        let version =
            installation.version.isEmpty ? String(localized: "Unknown version") : installation.version
        if installation.isLegacyID { return version }
        if installation.leftoverLegacyIDs.isEmpty, !installation.isEnabled {
            return String(localized: "\(version) · Disabled")
        }
        return installation.source == .local ? String(localized: "\(version) · Linked locally") : version
    }
}
