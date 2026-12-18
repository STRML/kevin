import Foundation

/// What the user last chose or launched, so the new-agent sheet opens on it
/// (#12, #601): launching several agents on the same Host and into the same
/// project, with the same Agent, is the common case, and re-picking them every
/// time is pure tax.
///
/// Hosts are kept in recency order by Server record ID, so both the last Host
/// and the last Server picked on each multi-Server Host are remembered. The
/// Workspace is remembered per Server record because a workspace ID only means
/// something inside one session. Browsed directories belong to the Host's
/// filesystem and are remembered per Host machine across its Servers. The Agent
/// kind and each kind's Launch Preset are device preferences across Hosts: a
/// Host that lacks the kind or a deleted preset falls back cleanly.
struct RecentLaunchStore {
    enum PresetChoice: Equatable, Sendable {
        case noPreset
        case preset(LaunchPreset.ID)
    }

    struct RecentLaunch: Codable, Equatable, Hashable, Identifiable, Sendable {
        enum TargetKind: String, Codable, Equatable, Hashable, Sendable {
            case existingWorkspace
            case newWorkspace
        }

        var id: UUID
        var hostID: Host.ID
        var agentKind: SupportedAgentKind
        var directory: String
        var workspaceID: String?
        var workspaceLabel: String?
        var targetKind: TargetKind
        var presetID: LaunchPreset.ID?
        var accountAliasName: String?
        var launchedAt: Date

        init(
            id: UUID = UUID(),
            hostID: Host.ID,
            agentKind: SupportedAgentKind,
            directory: String,
            workspaceID: String? = nil,
            workspaceLabel: String? = nil,
            targetKind: TargetKind = .existingWorkspace,
            presetID: LaunchPreset.ID? = nil,
            accountAliasName: String? = nil,
            launchedAt: Date = Date()
        ) {
            self.id = id
            self.hostID = hostID
            self.agentKind = agentKind
            self.directory = RecentLaunchStore.normalizedPath(directory)
            self.workspaceID = workspaceID
            self.workspaceLabel = workspaceLabel
            self.targetKind = targetKind
            self.presetID = presetID
            self.accountAliasName = accountAliasName
            self.launchedAt = launchedAt
        }

        var dedupKey: String {
            let alias = accountAliasName ?? ""
            return "\(hostID.uuidString)|\(agentKind.rawValue)|\(alias)|\(RecentLaunchStore.normalizedPath(directory))"
        }
    }

    private struct RememberedDirectory: Codable, Equatable, Sendable {
        var connection: HostMachine.Connection
        var path: String
    }

    private struct RememberedDirectories: Codable, Equatable, Sendable {
        var connection: HostMachine.Connection
        var paths: [String]
    }

    static let defaultDirectoryKey = "agent-default-directory"
    static let maxRecentDirectories = 8
    static let maxRecentLaunches = 8
    private static let hostIDsKey = "recent-host-ids"
    private static let workspaceKey = "recent-workspace-by-host"
    private static let directoryKey = "recent-directory-by-host"
    private static let directoriesKey = "recent-directories-by-host"
    private static let launchesKey = "recent-agent-launches"
    private static let agentKindKey = "recent-agent-kind"
    private static let presetKey = "recent-preset-by-agent-kind"
    private static let accountAliasKey = "recent-account-alias-by-agent-kind"
    private static let nonePresetValue = "none"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// The most recently chosen Server among `hosts`, if any still exists.
    func preferredHostID(in hosts: [Host]) -> Host.ID? {
        let available = Set(hosts.map(\.id))
        return hostIDs.first { available.contains($0) }
    }

    func rememberHost(_ hostID: Host.ID) {
        let key = hostID.uuidString
        var updated = rawHostIDs.filter { $0 != key }
        updated.insert(key, at: 0)
        defaults.set(updated, forKey: Self.hostIDsKey)
    }

    /// Remove Host or turning a Server off forgets its remembered entry.
    func forgetHost(_ hostID: Host.ID) {
        let key = hostID.uuidString
        let current = rawHostIDs
        if current.contains(key) {
            let updated = current.filter { $0 != key }
            if updated.isEmpty {
                defaults.removeObject(forKey: Self.hostIDsKey)
            } else {
                defaults.set(updated, forKey: Self.hostIDsKey)
            }
        }
        let launches = storedLaunches
        let remaining = launches.filter { $0.hostID != hostID }
        if remaining.count != launches.count {
            saveLaunches(remaining)
        }
    }

    func workspaceID(for hostID: Host.ID) -> String? {
        workspacesByHost[hostID.uuidString]
    }

    func rememberWorkspace(_ workspaceID: String, for hostID: Host.ID) {
        var updated = workspacesByHost
        updated[hostID.uuidString] = workspaceID
        defaults.set(updated, forKey: Self.workspaceKey)
    }

    /// User-configured default starting directory from Settings › Agents & Accounts.
    var defaultDirectory: String? {
        guard let raw = defaults.string(forKey: Self.defaultDirectoryKey) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func setDefaultDirectory(_ path: String?) {
        let trimmed = path?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            defaults.removeObject(forKey: Self.defaultDirectoryKey)
        } else {
            defaults.set(trimmed, forKey: Self.defaultDirectoryKey)
        }
    }

    func directory(for connection: HostMachine.Connection) -> String? {
        guard let path = directoriesByHost.first(where: { $0.connection == connection })?.path,
            RemoteHostPath.isAbsolute(path)
        else { return nil }
        return path
    }

    /// Most recently used directories for `connection`, newest first.
    func recentDirectories(for connection: HostMachine.Connection) -> [String] {
        let stored = recentDirectoriesByHost.first(where: { $0.connection == connection })?.paths ?? []
        let valid = stored.filter { RemoteHostPath.isAbsolute($0) }
        if !valid.isEmpty { return valid }
        return directory(for: connection).map { [$0] } ?? []
    }

    func rememberDirectory(_ path: String, for connection: HostMachine.Connection) {
        guard RemoteHostPath.isAbsolute(path) else { return }
        let normalized = Self.normalizedPath(path)
        var updated = directoriesByHost
        if let index = updated.firstIndex(where: { $0.connection == connection }) {
            updated[index].path = normalized
        } else {
            updated.append(RememberedDirectory(connection: connection, path: normalized))
        }
        saveDirectories(updated)

        var lists = recentDirectoriesByHost
        if let index = lists.firstIndex(where: { $0.connection == connection }) {
            var paths = lists[index].paths.filter { Self.normalizedPath($0) != normalized }
            paths.insert(normalized, at: 0)
            lists[index].paths = Array(paths.prefix(Self.maxRecentDirectories))
        } else {
            lists.append(RememberedDirectories(connection: connection, paths: [normalized]))
        }
        saveRecentDirectories(lists)
    }

    func forgetDirectory(for connection: HostMachine.Connection) {
        var updated = directoriesByHost
        let before = updated.count
        updated.removeAll { $0.connection == connection }
        if updated.count != before {
            saveDirectories(updated)
        }

        var lists = recentDirectoriesByHost
        let beforeLists = lists.count
        lists.removeAll { $0.connection == connection }
        if lists.count != beforeLists {
            saveRecentDirectories(lists)
        }
    }

    /// Recent agent launches in MRU order, optionally filtered to still-configured Hosts.
    func recentLaunches(matching hosts: [Host]? = nil) -> [RecentLaunch] {
        let all = storedLaunches
        guard let hosts else { return all }
        let available = Set(hosts.map(\.id))
        return all.filter { available.contains($0.hostID) }
    }

    func rememberLaunch(_ entry: RecentLaunch) {
        guard RemoteHostPath.isAbsolute(entry.directory) else { return }
        var updated = storedLaunches.filter { $0.dedupKey != entry.dedupKey }
        updated.insert(entry, at: 0)
        saveLaunches(Array(updated.prefix(Self.maxRecentLaunches)))
    }

    func removeLaunch(id: RecentLaunch.ID) {
        let updated = storedLaunches.filter { $0.id != id }
        saveLaunches(updated)
    }

    static func normalizedPath(_ path: String) -> String {
        var trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    /// Nil until the first successful launch, or when a later version drops
    /// the stored kind.
    var agentKind: SupportedAgentKind? {
        defaults.string(forKey: Self.agentKindKey).flatMap(SupportedAgentKind.init(rawValue:))
    }

    func rememberAgentKind(_ kind: SupportedAgentKind) {
        defaults.set(kind.rawValue, forKey: Self.agentKindKey)
    }

    func presetChoice(for kind: SupportedAgentKind) -> PresetChoice? {
        guard let raw = presetsByAgentKind[kind.rawValue] else { return nil }
        if raw == Self.nonePresetValue { return .noPreset }
        return UUID(uuidString: raw).map(PresetChoice.preset)
    }

    func rememberPreset(_ presetID: LaunchPreset.ID?, for kind: SupportedAgentKind) {
        var updated = presetsByAgentKind
        updated[kind.rawValue] = presetID?.uuidString ?? Self.nonePresetValue
        defaults.set(updated, forKey: Self.presetKey)
    }

    func accountAliasName(for kind: SupportedAgentKind) -> String? {
        guard let raw = accountAliasesByAgentKind[kind.rawValue],
            raw != Self.nonePresetValue,
            !raw.isEmpty
        else { return nil }
        return raw
    }

    func rememberAccountAlias(_ aliasName: String?, for kind: SupportedAgentKind) {
        var updated = accountAliasesByAgentKind
        updated[kind.rawValue] = aliasName ?? Self.nonePresetValue
        defaults.set(updated, forKey: Self.accountAliasKey)
    }

    /// Remove Host forgets its workspace. Entries left by Hosts removed before it
    /// did stay, since nothing here knows which Hosts exist.
    func forgetWorkspace(for hostID: Host.ID) {
        var updated = workspacesByHost
        guard updated.removeValue(forKey: hostID.uuidString) != nil else { return }
        if updated.isEmpty {
            defaults.removeObject(forKey: Self.workspaceKey)
        } else {
            defaults.set(updated, forKey: Self.workspaceKey)
        }
    }

    private var hostIDs: [Host.ID] {
        rawHostIDs.compactMap(UUID.init(uuidString:))
    }

    private var rawHostIDs: [String] {
        defaults.stringArray(forKey: Self.hostIDsKey) ?? []
    }

    private var workspacesByHost: [String: String] {
        defaults.dictionary(forKey: Self.workspaceKey) as? [String: String] ?? [:]
    }

    private var directoriesByHost: [RememberedDirectory] {
        guard let data = defaults.data(forKey: Self.directoryKey) else { return [] }
        return (try? JSONDecoder().decode([RememberedDirectory].self, from: data)) ?? []
    }

    private func saveDirectories(_ directories: [RememberedDirectory]) {
        if directories.isEmpty {
            defaults.removeObject(forKey: Self.directoryKey)
        } else if let data = try? JSONEncoder().encode(directories) {
            defaults.set(data, forKey: Self.directoryKey)
        }
    }

    private var recentDirectoriesByHost: [RememberedDirectories] {
        guard let data = defaults.data(forKey: Self.directoriesKey) else { return [] }
        return (try? JSONDecoder().decode([RememberedDirectories].self, from: data)) ?? []
    }

    private func saveRecentDirectories(_ lists: [RememberedDirectories]) {
        if lists.isEmpty {
            defaults.removeObject(forKey: Self.directoriesKey)
        } else if let data = try? JSONEncoder().encode(lists) {
            defaults.set(data, forKey: Self.directoriesKey)
        }
    }

    private var storedLaunches: [RecentLaunch] {
        guard let data = defaults.data(forKey: Self.launchesKey) else { return [] }
        return (try? JSONDecoder().decode([RecentLaunch].self, from: data)) ?? []
    }

    private func saveLaunches(_ launches: [RecentLaunch]) {
        if launches.isEmpty {
            defaults.removeObject(forKey: Self.launchesKey)
        } else if let data = try? JSONEncoder().encode(launches) {
            defaults.set(data, forKey: Self.launchesKey)
        }
    }

    private var presetsByAgentKind: [String: String] {
        defaults.dictionary(forKey: Self.presetKey) as? [String: String] ?? [:]
    }

    private var accountAliasesByAgentKind: [String: String] {
        defaults.dictionary(forKey: Self.accountAliasKey) as? [String: String] ?? [:]
    }
}
