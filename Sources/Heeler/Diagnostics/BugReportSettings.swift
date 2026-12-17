import Foundation
import Observation

/// Persisted user preferences for in-app Bug Reports sent from the Composer `+` menu.
@MainActor
@Observable
final class BugReportSettings {
    static let shared = BugReportSettings()

    private enum Keys {
        static let preferredHostID = "kevin.bugReport.preferredHostID"
        static let sessionMatchQuery = "kevin.bugReport.sessionMatchQuery"
        static let createDirectory = "kevin.bugReport.createDirectory"
        static let defaultAgentKind = "kevin.bugReport.defaultAgentKind"
        static let includeScreenshot = "kevin.bugReport.includeScreenshot"
    }

    nonisolated static let defaultSessionMatchQuery = "kevin"
    nonisolated static let defaultKind: SupportedAgentKind = .claude

    /// Remembered Host for bug reports. When nil (or disconnected), target
    /// resolution falls back to the Remote Log Stream host or a connected Host
    /// that already has a matching `kevin` session/workspace.
    var preferredHostID: Host.ID? {
        didSet {
            guard preferredHostID != oldValue else { return }
            if let preferredHostID {
                defaults.set(preferredHostID.uuidString, forKey: Keys.preferredHostID)
            } else {
                defaults.removeObject(forKey: Keys.preferredHostID)
            }
        }
    }

    /// Case-insensitive name used to match an existing repo, workspace, or
    /// agent session on the target Host (defaults to `"kevin"`).
    var sessionMatchQuery: String {
        didSet {
            guard sessionMatchQuery != oldValue else { return }
            let trimmed = sessionMatchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
            defaults.set(trimmed.isEmpty ? Self.defaultSessionMatchQuery : trimmed, forKey: Keys.sessionMatchQuery)
        }
    }

    /// Remembered remote repository directory used when creating a new `kevin`
    /// workspace/session on a Host that does not have one open yet. Blank lets
    /// Kevin probe common checkout locations on the Host.
    var createDirectory: String {
        didSet {
            guard createDirectory != oldValue else { return }
            defaults.set(createDirectory, forKey: Keys.createDirectory)
        }
    }

    /// Agent harness used when spinning up a new `kevin` session for a bug report.
    var defaultAgentKind: SupportedAgentKind {
        didSet {
            guard defaultAgentKind != oldValue else { return }
            defaults.set(defaultAgentKind.rawValue, forKey: Keys.defaultAgentKind)
        }
    }

    /// Whether to attach the pre-sheet window screenshot to bug reports.
    var includeScreenshot: Bool {
        didSet {
            guard includeScreenshot != oldValue else { return }
            defaults.set(includeScreenshot, forKey: Keys.includeScreenshot)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let raw = defaults.string(forKey: Keys.preferredHostID) {
            self.preferredHostID = UUID(uuidString: raw)
        } else {
            self.preferredHostID = nil
        }
        let storedQuery = defaults.string(forKey: Keys.sessionMatchQuery)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        self.sessionMatchQuery = (storedQuery?.isEmpty == false) ? storedQuery! : Self.defaultSessionMatchQuery
        self.createDirectory = defaults.string(forKey: Keys.createDirectory) ?? ""
        if let rawKind = defaults.string(forKey: Keys.defaultAgentKind),
            let kind = SupportedAgentKind(rawValue: rawKind)
        {
            self.defaultAgentKind = kind
        } else {
            self.defaultAgentKind = Self.defaultKind
        }
        if defaults.object(forKey: Keys.includeScreenshot) != nil {
            self.includeScreenshot = defaults.bool(forKey: Keys.includeScreenshot)
        } else {
            self.includeScreenshot = true
        }
    }
}
