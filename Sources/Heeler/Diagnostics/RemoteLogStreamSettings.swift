import Foundation
import Observation

/// User preference for streaming application and crash logs to a connected
/// host at `~/.kevin/logs`.
@MainActor
@Observable
final class RemoteLogStreamSettings {
    static let shared = RemoteLogStreamSettings()

    private enum Keys {
        static let enabled = "kevin.remoteLogStream.enabled"
        static let targetHostID = "kevin.remoteLogStream.targetHostID"
        static let includeOSLog = "kevin.remoteLogStream.includeOSLog"
    }

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Keys.enabled)
            onChanged?()
        }
    }

    var targetHostID: Host.ID? {
        didSet {
            guard targetHostID != oldValue else { return }
            if let targetHostID {
                defaults.set(targetHostID.uuidString, forKey: Keys.targetHostID)
            } else {
                defaults.removeObject(forKey: Keys.targetHostID)
            }
            onChanged?()
        }
    }

    var includeOSLog: Bool {
        didSet {
            guard includeOSLog != oldValue else { return }
            defaults.set(includeOSLog, forKey: Keys.includeOSLog)
            onChanged?()
        }
    }

    @ObservationIgnored var onChanged: (@MainActor () -> Void)?
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.isEnabled = defaults.bool(forKey: Keys.enabled)
        if let raw = defaults.string(forKey: Keys.targetHostID) {
            self.targetHostID = UUID(uuidString: raw)
        } else {
            self.targetHostID = nil
        }
        if defaults.object(forKey: Keys.includeOSLog) != nil {
            self.includeOSLog = defaults.bool(forKey: Keys.includeOSLog)
        } else {
            self.includeOSLog = true
        }
    }
}
