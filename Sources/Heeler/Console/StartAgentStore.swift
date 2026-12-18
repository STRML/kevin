import Foundation
import Observation

/// One Host in a launch sheet's Host picker: the Host's name alone, and the
/// Servers it offers there (ADR 0047).
struct LaunchHostChoice: Identifiable, Equatable, Sendable {
    let id: HostMachine.Connection
    let name: String
    let servers: [Host]

    static func grouped(_ hosts: [Host]) -> [Self] {
        var seen: Set<Host.ID> = []
        let unique = hosts.filter { seen.insert($0.id).inserted }
        return HostMachine.grouped(unique).map { machine in
            Self(
                id: machine.id,
                name: machine.members.compactMap(\.sharedHostName).first ?? machine.name,
                servers: machine.members)
        }
    }

    static func serverLabel(for server: Host) -> String {
        server.serverKey?.label ?? server.serverKind.displayName
    }
}

/// The new-agent flow's form logic (#12, User Story 8): pick a Host, pick a
/// launch target (an existing Workspace, or a new one at a remote directory),
/// detect and select an installed Agent, parse its native arguments, and
/// dispatch it via the Transport launch flow. The started pane surfaces in
/// the Console through the store's normal snapshot/delta machinery; on
/// success the store reports the started Agent's Console identity so the
/// owning screen can open it right away.
///
/// Kept off the SSH types (standing repo rule): it talks to injected closures
/// over the `ConsoleStore`, so it is testable against a scripted transport.
@MainActor
@Observable
final class StartAgentStore {
    enum State: Equatable {
        /// Editing the form; no start in flight.
        case editing
        /// An `agent.start` RPC is in flight.
        case starting
        /// The last start failed; the message is user-facing.
        case failed(String)
        /// The start succeeded; the payload is the started Agent's Console
        /// identity, which the owner opens after the screen dismisses.
        case started(ConsoleAgent.ID)
        /// A Template started a program that is running and is no Agent until it
        /// reports. Its row is in the Terminals list, and an Agent detail would
        /// read as gone.
        case startedAsTerminal
    }

    enum AgentDiscoveryState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    /// What the form's Agent picker can hold. Choosing a preset jumps the
    /// picker to that preset's harness and selects the preset.
    enum AgentChoice: Hashable {
        case kind(SupportedAgentKind)
        case preset(LaunchPreset.ID)
        case template(AgentTemplate)
    }

    /// A complete choice, with what it starts under, read once at submit.
    private enum Launch {
        case kind(SupportedAgentKind, arguments: [String], name: String)
        case template(AgentTemplate, name: String?)

        var kind: SupportedAgentKind? {
            if case .kind(let kind, _, _) = self { kind } else { nil }
        }
    }

    /// Context inherited when the flow opens from an agent's own screen: the
    /// launch reuses that agent's Host, workspace, and working directory
    /// instead of asking for all three again. The new agent lands in a fresh
    /// tab beside the one it was started from, in the same directory.
    struct LaunchOrigin: Equatable, Sendable {
        let hostID: Host.ID
        let workspaceID: String
        let cwd: String
    }

    /// New Agent from Send to Agent on a pull request or an issue (ADR 0065):
    /// where the form opens, and how its Worktree follows the item while the
    /// chosen Workspace is a checkout of the item's repository. The message
    /// goes to the new Agent's Composer from the sheet, not from here.
    struct GitHubLaunch {
        /// A checkout of the item's repository that one of the Host's Agents
        /// works in, from Send to Agent's checkout read.
        struct Checkout: Equatable, Sendable {
            let hostID: Host.ID
            let workspaceID: String
            /// The Agent that works in it, as its row names it.
            let agentName: String
            /// git's top level, where the starting commit is fetched.
            let topLevel: String
            /// The remote that names the item's repository.
            let remote: String
            /// Each branch checked out in one of the repository's
            /// Worktrees, this checkout among them, with that Worktree's
            /// directory as the Agent's row shows one.
            let checkedOut: [String: String]
        }

        /// `owner/name`.
        let repository: String
        /// The Host's name, for the Workspace footer.
        let hostName: String
        /// The Server the form opens on.
        let hostID: Host.ID?
        /// The Workspace the form opens on; nil leaves the form's own choice.
        let workspaceID: String?
        /// What a Worktree starts from; nil leaves the Worktree to the
        /// form's own rules, as for an issue whose repository's default
        /// branch is unknown.
        let source: GitHubWorktreeStart.Source?
        /// The repository's default branch, when the detail read it.
        let defaultBranch: String?
        /// Every checkout of the repository the Host's Agents work in.
        let checkouts: [Checkout]
        /// Fetches the starting commit on a Server
        /// (`GitHubStore.worktreeStart`).
        let worktreeStart: (GitHubWorktreeStart, Host.ID) async throws -> String
    }

    /// Where a Console-originated launch should create the Agent (#230).
    /// Origin launches skip this choice: they inherit the origin Workspace.
    enum LaunchTarget: Equatable, Hashable {
        case existingWorkspace
        case newWorkspace
    }

    /// The Transport variant `submit()` dispatches. Invalid combinations
    /// (a Worktree of a Workspace that does not exist yet) cannot be
    /// represented.
    enum LaunchDestination: Equatable, Sendable {
        case existingWorkspace
        case newWorktree(WorktreeSpec)
        case newWorkspace(NewWorkspaceSpec)
    }

    enum ArgumentError: Error, Equatable {
        case danglingEscape
        case unclosedSingleQuote
        case unclosedDoubleQuote
        case controlCharacter

        var message: String {
            switch self {
            case .danglingEscape:
                String(localized: "Arguments end with an unfinished escape.")
            case .unclosedSingleQuote:
                String(localized: "Arguments contain an unclosed single quote.")
            case .unclosedDoubleQuote:
                String(localized: "Arguments contain an unclosed double quote.")
            case .controlCharacter:
                String(localized: "Arguments contain an unsupported control character.")
            }
        }
    }

    /// The Servers the user can dispatch to, grouped into `hostChoices`.
    private(set) var hosts: [Host]
    /// Each Host once, by its name alone, holding the Servers it offers here.
    var hostChoices: [LaunchHostChoice] { LaunchHostChoice.grouped(hosts) }

    /// Non-nil when the flow was opened from an agent rather than the
    /// Console: Host, workspace, and working directory are already decided,
    /// so the form collapses to the agent fields.
    let origin: LaunchOrigin?

    /// Non-nil when the flow was opened from a pull request or an issue.
    let gitHubLaunch: GitHubLaunch?

    /// Whether a change of `selectedHostID` is someone's pick, to remember.
    /// The pick `init` makes is a default: remembered, it would write the
    /// defaults each time a sheet's parent builds the form again, and on
    /// iOS 27.3 that write invalidates the parent's `@AppStorage`, which
    /// builds the form again, without end.
    @ObservationIgnored private var remembersHostPicks = false
    @ObservationIgnored private var isApplyingAutomaticPreset = false
    @ObservationIgnored private var pendingRecentSelection: RecentLaunchStore.RecentLaunch?
    private(set) var launchingRecentID: RecentLaunchStore.RecentLaunch.ID?
    private(set) var recentsRevision: UInt64 = 0

    var selectedHostID: Host.ID? {
        didSet {
            // A workspace belongs to one Host; switching Hosts drops a stale
            // pick so it can never target the wrong session.
            if selectedHostID != oldValue {
                if remembersHostPicks, origin == nil, let selectedHostID,
                    hosts.contains(where: { $0.id == selectedHostID })
                {
                    recents.rememberHost(selectedHostID)
                }
                pickedWorkspaceID = nil
                availableAgentKinds = []
                availableAccountAliases = []
                withAutomaticPreset {
                    selectedAgentKind = nil
                    selectedPresetID = nil
                    selectedAccountAliasID = nil
                }
                availableTemplates = []
                selectedTemplate = nil
                agentDiscoveryState = .idle
                launchTarget = .existingWorkspace
                let seededDir = selectedHost?.serverKind == .cmux ? (recents.defaultDirectory ?? "") : ""
                existingWorkspaceDirectory = seededDir
                newWorkspaceDirectory = seededDir
                newWorkspaceLabel = ""
                startsInNewWorktree = false
                worktreeBranch = ""
                worktreeBase = ""
            }
        }
    }

    var selectedHostChoice: LaunchHostChoice? {
        guard let selectedHostID else { return nil }
        return hostChoices.first { choice in
            choice.servers.contains { $0.id == selectedHostID }
        }
    }

    var serversForSelectedHost: [Host] {
        selectedHostChoice?.servers ?? []
    }

    /// Shown only when the selected Host offers more than one Server here.
    var offersServerChoice: Bool {
        serversForSelectedHost.count > 1
    }

    var selectedHostConnection: HostMachine.Connection? {
        get { selectedHostChoice?.id }
        set {
            guard let newValue else {
                selectedHostID = nil
                return
            }
            selectHost(newValue)
        }
    }

    var launchUnavailableMessage: String? { selectedHost.flatMap { capabilities($0).rexAgentLaunchUnavailable } }

    var discoveryHostID: Host.ID? {
        guard let selectedHost, capabilities(selectedHost).rexAgentLaunchUnavailable == nil else { return nil }
        return selectedHost.id
    }

    func updateHosts(_ next: [Host]) {
        guard next != hosts else { return }
        hosts = next
        if let selectedHostID, !next.contains(where: { $0.id == selectedHostID }) {
            self.selectedHostID = nil
        }
    }

    func selectHost(_ connection: HostMachine.Connection) {
        guard let choice = hostChoices.first(where: { $0.id == connection }),
            selectedHostChoice?.id != connection
        else { return }
        selectedHostID = recents.preferredHostID(in: choice.servers) ?? choice.servers.first?.id
    }

    /// The existing Workspace the agent starts in: what the user picked, else
    /// the one they last started an agent in on this Host, else the Host's
    /// first.
    ///
    /// Nil while the Host reports no Workspaces at all. Existing-Workspace
    /// and origin launches cannot submit until a concrete Workspace is
    /// available; New Workspace does not use this pick.
    var selectedWorkspaceID: String? {
        get {
            // The origin agent is living proof its workspace exists, so it
            // wins outright rather than being filtered against a snapshot
            // that may not have landed yet.
            if let origin { return origin.workspaceID }
            let available = workspaces
            if let pickedWorkspaceID,
                available.contains(where: { $0.id == pickedWorkspaceID })
            {
                return pickedWorkspaceID
            }
            if let selectedHostID, let remembered = recents.workspaceID(for: selectedHostID),
                available.contains(where: { $0.id == remembered })
            {
                return remembered
            }
            return available.first?.id
        }
        set { pickedWorkspaceID = newValue }
    }

    /// The user's explicit pick; nil means "follow the default above". Kept
    /// separate so a snapshot arriving after the sheet opens still gets to
    /// supply the default.
    private var pickedWorkspaceID: String?
    /// The unique live-agent name required by herdr protocol 17. Optional in
    /// the form: empty falls back to a kind-derived name (`claude`,
    /// `claude-2`, …), mirroring how the herdr TUI labels unnamed agents.
    var name: String = ""
    /// The canonical kind selected from the Host availability probe. Each
    /// probe defaults it to the kind last started, when this Host has it,
    /// else the Host's first. Switching harnesses restores that harness's
    /// remembered Launch Preset when available.
    var selectedAgentKind: SupportedAgentKind? {
        didSet {
            if selectedAgentKind != nil { selectedTemplate = nil }
            guard selectedAgentKind != oldValue else { return }
            if let selectedPreset, selectedPreset.kind == selectedAgentKind {
                applyRememberedAccountAlias(for: selectedAgentKind)
                return
            }
            applyRememberedPreset(for: selectedAgentKind)
            applyRememberedAccountAlias(for: selectedAgentKind)
        }
    }
    /// Selected account alias (e.g. `claude-rush`, `claude-sigint`, `agy-sigint`) for the
    /// chosen harness; nil launches the harness's default account.
    var selectedAccountAliasID: AgentAccountAlias.ID? {
        didSet {
            guard !isApplyingAutomaticPreset else { return }
            guard let selectedAgentKind else { return }
            recents.rememberAccountAlias(selectedAccountAlias?.name, for: selectedAgentKind)
        }
    }
    /// The Launch Preset the Agent starts from (#622); nil starts the
    /// harness as the form describes it. Picking one picks its harness and
    /// remembers the choice for that harness.
    var selectedPresetID: LaunchPreset.ID? {
        didSet {
            guard !isApplyingAutomaticPreset else { return }
            if selectedPresetID == nil {
                if oldValue != nil, let selectedAgentKind {
                    recents.rememberPreset(nil, for: selectedAgentKind)
                }
                return
            }
            guard let selectedPreset else {
                withAutomaticPreset { selectedPresetID = nil }
                return
            }
            if selectedAgentKind != selectedPreset.kind {
                selectedAgentKind = selectedPreset.kind
            }
            recents.rememberPreset(selectedPreset.id, for: selectedPreset.kind)
        }
    }

    private func withAutomaticPreset(_ body: () -> Void) {
        let previous = isApplyingAutomaticPreset
        isApplyingAutomaticPreset = true
        defer { isApplyingAutomaticPreset = previous }
        body()
    }

    private func applyRememberedPreset(for kind: SupportedAgentKind?) {
        let chosen: LaunchPreset.ID?
        if let kind {
            let matching = availablePresets.filter { $0.kind == kind }
            switch recents.presetChoice(for: kind) {
            case .preset(let id) where matching.contains(where: { $0.id == id }):
                chosen = id
            case .noPreset:
                chosen = nil
            case .preset, nil:
                chosen = matching.count == 1 ? matching[0].id : nil
            }
        } else {
            chosen = nil
        }
        withAutomaticPreset {
            selectedPresetID = chosen
        }
    }

    private func applyRememberedAccountAlias(for kind: SupportedAgentKind?) {
        let chosen: AgentAccountAlias.ID?
        if let kind, let rememberedName = recents.accountAliasName(for: kind) {
            chosen = availableAccountAliases.first {
                $0.kind == kind && $0.name.caseInsensitiveCompare(rememberedName) == .orderedSame
            }?.id
        } else {
            chosen = nil
        }
        withAutomaticPreset {
            selectedAccountAliasID = chosen
        }
    }
    /// The Template selected in place of a kind.
    var selectedTemplate: AgentTemplate? {
        didSet { if selectedTemplate != nil { selectedAgentKind = nil } }
    }
    /// Either one, as the form's picker holds it. Choosing a preset from the
    /// menu selects both the preset and its harness, so the picker reads back
    /// as `.kind(preset.kind)`.
    var selectedAgent: AgentChoice? {
        get {
            selectedTemplate.map(AgentChoice.template) ?? selectedAgentKind.map(AgentChoice.kind)
        }
        set {
            switch newValue {
            case .kind(let kind): selectedAgentKind = kind
            case .preset(let id): selectedPresetID = id
            case .template(let template): selectedTemplate = template
            case nil:
                selectedAgentKind = nil
                selectedTemplate = nil
            }
        }
    }
    /// Optional native arguments, parsed into argv without invoking a shell.
    /// The editor disables smart punctuation at the UIKit input-trait layer;
    /// parsing still normalizes any smart characters supplied by paste or a
    /// third-party keyboard without mutating the live editing buffer.
    var arguments: String = ""
    /// Existing Workspace vs New Workspace on the Console-originated form.
    /// Switching target drops an incompatible Worktree request so it cannot
    /// ride along with a launch that has no source Workspace.
    var launchTarget: LaunchTarget = .existingWorkspace {
        didSet {
            if launchTarget != oldValue {
                startsInNewWorktree = false
                worktreeBranch = ""
                worktreeBase = ""
            }
        }
    }
    /// Optional raw directory for an Existing Workspace launch. On cmux,
    /// workspaces are pane groups with no directory of their own, so this is
    /// the agent's working directory (seeded from Settings › Default Directory).
    var existingWorkspaceDirectory: String = ""
    /// Remote directory for a New Workspace launch. Optional: empty resolves
    /// to Default Directory or the Host's home directory at submit.
    var newWorkspaceDirectory: String = ""
    var defaultDirectory: String? { recents.defaultDirectory }
    /// Whether existing workspaces on the selected Host own a directory.
    /// On cmux, workspaces are pane groups and the directory is chosen independently.
    var workspacesHaveDirectories: Bool { selectedHost?.serverKind != .cmux }

    var initialBrowseDirectory: String? {
        if let current = Self.nonEmptyTrimmed(newWorkspaceDirectory), RemoteHostPath.isAbsolute(current) {
            return current
        }
        if let configured = recents.defaultDirectory, RemoteHostPath.isAbsolute(configured) {
            return configured
        }
        guard let connection = selectedHostConnection else { return nil }
        return recents.directory(for: connection)
    }

    var initialExistingWorkspaceBrowseDirectory: String? {
        if let current = Self.nonEmptyTrimmed(existingWorkspaceDirectory), RemoteHostPath.isAbsolute(current) {
            return current
        }
        if workspacesHaveDirectories,
           let workspaceDir = workspaces.first(where: { $0.id == selectedWorkspaceID })?.launchDirectory,
           RemoteHostPath.isAbsolute(workspaceDir) {
            return workspaceDir
        }
        if let configured = recents.defaultDirectory, RemoteHostPath.isAbsolute(configured) {
            return configured
        }
        guard let connection = selectedHostConnection else { return nil }
        return recents.directory(for: connection)
    }

    /// Selecting a directory switches the draft destination without starting
    /// an Agent, and remembers the path for this Host. Dismissing the browser
    /// never changes the current selection.
    func applyBrowsedDirectory(_ path: String, forExistingWorkspace: Bool = false) {
        guard RemoteHostPath.isAbsolute(path) else { return }
        if forExistingWorkspace {
            guard origin == nil else { return }
            existingWorkspaceDirectory = path
            if !workspacesHaveDirectories {
                newWorkspaceDirectory = path
            }
            if let connection = selectedHostConnection {
                recents.rememberDirectory(path, for: connection)
                recentsRevision &+= 1
            }
            return
        }
        guard offersNewWorkspace else { return }
        newWorkspaceDirectory = path
        if !workspacesHaveDirectories {
            existingWorkspaceDirectory = path
        }
        if let connection = selectedHostConnection {
            recents.rememberDirectory(path, for: connection)
            recentsRevision &+= 1
        }
        selectNewWorkspace()
    }

    // MARK: Recents

    /// Recent agent launches across configured Hosts, newest first.
    var recentLaunches: [RecentLaunchStore.RecentLaunch] {
        _ = recentsRevision
        return Array(recents.recentLaunches(matching: hosts).prefix(6))
    }

    /// Recent directories for the selected Host, combining saved launch/browse
    /// history with currently open Agent and Workspace directories on that Host.
    var recentDirectories: [String] {
        _ = recentsRevision
        var seen: Set<String> = []
        var result: [String] = []
        func append(_ raw: String) {
            guard RemoteHostPath.isAbsolute(raw) else { return }
            let normalized = RecentLaunchStore.normalizedPath(raw)
            if seen.insert(normalized).inserted {
                result.append(normalized)
            }
        }
        if let connection = selectedHostConnection {
            for path in recents.recentDirectories(for: connection) {
                append(path)
            }
        }
        if let hostID = selectedHostID {
            for path in liveDirectoriesProvider(hostID) {
                append(path)
            }
        }
        return Array(result.prefix(RecentLaunchStore.maxRecentDirectories))
    }

    /// Disambiguated display labels for `recentDirectories` (`parent/leaf` when two share a leaf name).
    func displayLabel(forRecentDirectory path: String) -> String {
        let leaf = RemoteHostPath.lastComponent(of: path)
        let duplicates = recentDirectories.filter { RemoteHostPath.lastComponent(of: $0) == leaf }
        guard duplicates.count > 1, let parent = RemoteHostPath.parentPath(of: path), parent != "/" else {
            return leaf
        }
        let parentLeaf = RemoteHostPath.lastComponent(of: parent)
        return parentLeaf.isEmpty ? leaf : "\(parentLeaf)/\(leaf)"
    }

    func isRecentDirectoryActive(_ path: String) -> Bool {
        let current = launchTarget == .newWorkspace ? newWorkspaceDirectory : existingWorkspaceDirectory
        guard !current.isEmpty else { return false }
        return RecentLaunchStore.normalizedPath(current) == RecentLaunchStore.normalizedPath(path)
    }

    func applyRecentDirectory(_ path: String) {
        guard RemoteHostPath.isAbsolute(path) else { return }
        let normalized = RecentLaunchStore.normalizedPath(path)
        existingWorkspaceDirectory = normalized
        newWorkspaceDirectory = normalized
    }

    func isRecentLaunchSelected(_ entry: RecentLaunchStore.RecentLaunch) -> Bool {
        guard selectedHostID == entry.hostID, selectedAgentKind == entry.agentKind else { return false }
        let activeDir = launchTarget == .newWorkspace ? newWorkspaceDirectory : existingWorkspaceDirectory
        guard !activeDir.isEmpty else { return false }
        return RecentLaunchStore.normalizedPath(activeDir) == RecentLaunchStore.normalizedPath(entry.directory)
    }

    func hostName(for hostID: Host.ID) -> String? {
        hosts.first(where: { $0.id == hostID })?.displayName
    }

    func presetName(for presetID: LaunchPreset.ID?) -> String? {
        guard let presetID else { return nil }
        return presetsProvider().first(where: { $0.id == presetID })?.name
    }

    /// Populates the form with `entry`'s Host, workspace, directory, agent kind, and preset.
    func applyRecentLaunch(_ entry: RecentLaunchStore.RecentLaunch) {
        guard state != .starting, hosts.contains(where: { $0.id == entry.hostID }) else { return }
        pendingRecentSelection = entry
        if selectedHostID != entry.hostID {
            selectedHostID = entry.hostID
        }
        let target: LaunchTarget
        if entry.targetKind == .newWorkspace, offersNewWorkspace {
            target = .newWorkspace
        } else if !workspaces.isEmpty {
            target = .existingWorkspace
        } else if offersNewWorkspace {
            target = .newWorkspace
        } else {
            target = .existingWorkspace
        }
        launchTarget = target
        existingWorkspaceDirectory = entry.directory
        newWorkspaceDirectory = entry.directory
        newWorkspaceLabel = ""
        startsInNewWorktree = false
        if target == .existingWorkspace,
           let wsID = entry.workspaceID,
           workspaces.contains(where: { $0.id == wsID })
        {
            pickedWorkspaceID = wsID
        }
        if agentDiscoveryState == .loaded {
            applyPendingRecentAgentSelection(for: entry.hostID)
        }
    }

    /// Applies `entry` and immediately starts the Agent (awaiting Host discovery first if needed).
    func launchRecent(_ entry: RecentLaunchStore.RecentLaunch) async {
        guard !isStarting, state != .starting, hosts.contains(where: { $0.id == entry.hostID }) else { return }
        launchingRecentID = entry.id
        defer { launchingRecentID = nil }
        applyRecentLaunch(entry)
        if agentDiscoveryState != .loaded {
            await discoverAgents()
        }
        guard selectedHostID == entry.hostID, agentDiscoveryState == .loaded else { return }
        if !availableAgentKinds.contains(entry.agentKind) {
            state = .failed(String(localized: "\(entry.agentKind.displayName) is not installed on this Host."))
            return
        }
        if selectedAgentKind != entry.agentKind {
            selectedAgentKind = entry.agentKind
        }
        if let presetID = entry.presetID,
           selectedAgentPresets.contains(where: { $0.id == presetID })
        {
            selectedPresetID = presetID
        } else {
            selectedPresetID = nil
        }
        if let aliasName = entry.accountAliasName,
           let matched = selectedAgentAliases.first(where: {
               $0.name.caseInsensitiveCompare(aliasName) == .orderedSame
           })
        {
            selectedAccountAliasID = matched.id
        } else {
            selectedAccountAliasID = nil
        }
        await submit()
    }

    func removeRecentLaunch(_ entry: RecentLaunchStore.RecentLaunch) {
        recents.removeLaunch(id: entry.id)
        recentsRevision &+= 1
    }

    private func applyPendingRecentAgentSelection(for hostID: Host.ID) {
        guard let pending = pendingRecentSelection, pending.hostID == hostID else { return }
        pendingRecentSelection = nil
        guard availableAgentKinds.contains(pending.agentKind) else { return }
        withAutomaticPreset {
            selectedAgentKind = pending.agentKind
            if let presetID = pending.presetID,
               availablePresets.contains(where: { $0.id == presetID && $0.kind == pending.agentKind })
            {
                selectedPresetID = presetID
            } else {
                selectedPresetID = nil
            }
            if let aliasName = pending.accountAliasName,
               let matched = availableAccountAliases.first(where: {
                   $0.kind == pending.agentKind
                       && $0.name.caseInsensitiveCompare(aliasName) == .orderedSame
               })
            {
                selectedAccountAliasID = matched.id
            } else {
                selectedAccountAliasID = nil
            }
        }
    }

    /// Switches the draft destination to a New Workspace launch. Allowed
    /// without a browsed directory: a name-only workspace resolves to the
    /// Default Directory or Host's home directory at submit.
    func selectNewWorkspace() {
        guard offersNewWorkspace else { return }
        launchTarget = .newWorkspace
    }

    func selectExistingWorkspace(_ id: String) {
        guard origin == nil, workspaces.contains(where: { $0.id == id }) else { return }
        if workspacesHaveDirectories, selectedWorkspaceID != id {
            existingWorkspaceDirectory = ""
        }
        selectedWorkspaceID = id
        launchTarget = .existingWorkspace
    }
    /// Optional label for a New Workspace launch. Empty or whitespace
    /// becomes nil so herdr applies its default.
    var newWorkspaceLabel: String = ""
    /// Optional label for the tab the launch creates. Empty or whitespace
    /// becomes nil so herdr or a title plugin names the tab. Unlike the
    /// agent's name it is free text: herdr's slug rule applies to agents,
    /// not tabs.
    var tabLabel: String = ""
    /// Whether the launch targets a fresh git worktree of the selected
    /// workspace's repository instead of the workspace itself (#97).
    /// Turning it on populates an empty branch with a generated
    /// `<adjective>-<noun>-<4hex>` name.
    var startsInNewWorktree = false {
        didSet {
            if startsInNewWorktree, !oldValue, offersWorktree,
                Self.nonEmptyTrimmed(worktreeBranch) == nil
            {
                worktreeBranch = suggestedGitHubBranch ?? generateWorktreeBranch()
            }
        }
    }
    /// Branch for the new worktree, pre-filled with a generated
    /// `<adjective>-<noun>-<4hex>` name when enabled; empty on Herdr TUI still
    /// falls back to herdr's server-generated branch. Validated client-side
    /// because herdr folds every git failure into one raw-stderr error code.
    var worktreeBranch: String = ""
    /// Optional base commit-ish for the new branch; empty branches off HEAD.
    /// Not validated: any rev syntax is legal here, so the server's message
    /// passthrough is the honest feedback.
    var worktreeBase: String = ""

    /// Replaces the worktree branch with a fresh random
    /// `<adjective>-<noun>-<4hex>` name, avoiding repeating the current value
    /// when the generator produces another.
    func regenerateWorktreeBranch() {
        let previous = Self.nonEmptyTrimmed(worktreeBranch)
        var candidate = generateWorktreeBranch()
        if let previous, candidate == previous {
            candidate = generateWorktreeBranch()
        }
        worktreeBranch = candidate
    }

    private(set) var state: State = .editing
    private(set) var agentDiscoveryState: AgentDiscoveryState = .idle
    private(set) var availableAgentKinds: [SupportedAgentKind] = []
    /// Discovered and configured account aliases on the selected Host.
    private(set) var availableAccountAliases: [AgentAccountAlias] = []
    /// The Host's Templates, offered beside the kinds.
    private(set) var availableTemplates: [AgentTemplate] = []

    private let workspacesProvider: (Host.ID) -> [ConsoleWorkspace]
    /// The names already live on a Host, so a generated default never collides
    /// with them. A herdr-core Host's Terminals hold theirs whether or not they
    /// are Agents. herdr's duplicate check ignores detected kind labels, but the
    /// Console reports those as names too, and skipping them merely bumps the
    /// suffix.
    private let existingAgentNames: (Host.ID) -> Set<String>
    private let discoverAgentKinds: (Host.ID) async throws -> [SupportedAgentKind]
    private let discoverAgentDiscovery: ((Host.ID) async throws -> HerdrCoreLaunch.InstalledAgents)?
    private let discoverTemplates: (Host.ID) async throws -> [AgentTemplate]
    /// Resolves the Host's home directory for a name-only New Workspace
    /// launch; fetched at submit so an unreachable Host never blocks editing.
    private let remoteHome: (Host.ID) async throws -> String
    /// Whether a Host's desktop app could apply a typed Workspace name now.
    private let offersDesktopAppNames: (Host.ID) -> Bool
    /// Whether a connected Host serves Worktrees, which a herdr-core Host's
    /// platform decides.
    private let offersConnectedWorktrees: (Host.ID) -> Bool
    private let capabilities: (Host) -> HostCapabilities
    /// Dispatches the assembled request through the matching Transport
    /// launch variant.
    private let start: (AgentLaunchRequest, LaunchDestination, Host.ID) async throws -> Agent
    private let startTemplate: (TemplateLaunchRequest, Host.ID) async throws -> Agent
    /// Suspends (bounded) until the started Agent is visible in the Console.
    /// The row the owner navigates to exists only after the post-start resync
    /// lands; waiting here keeps the opened detail from flashing its
    /// missing-Agent placeholder over a launch that just succeeded.
    private let awaitAgentVisible: (ConsoleAgent.ID) async -> Void
    private let isAgentListed: (ConsoleAgent.ID) -> Bool
    private let programExit: (ConsoleAgent.ID) -> ProgramExit?
    @ObservationIgnored private let recents: RecentLaunchStore
    /// Live directories from active Agents and Workspaces on a Host, used to seed Recent Folders.
    private let liveDirectoriesProvider: (Host.ID) -> [String]
    /// The device's Launch Presets, read when the form shows them.
    private let presetsProvider: () -> [LaunchPreset]
    /// The variable a harness's Accounts set on a Host (its Accounts'
    /// `variable`, else the harness's own); nil when neither is known.
    private let accountVariable: (Host.ID, SupportedAgentKind) async throws -> String?
    /// Generates a random default worktree branch matching herdr TUI.
    private let generateWorktreeBranch: () -> String
    /// In-flight guard flipped synchronously before the first await, so a
    /// double-tap cannot dispatch the same command twice through the window
    /// before `state == .starting` disables the button.
    private var isStarting = false

    init(
        hosts: [Host],
        workspaces: @escaping (Host.ID) -> [ConsoleWorkspace],
        existingAgentNames: @escaping (Host.ID) -> Set<String>,
        discoverAgentKinds: @escaping (Host.ID) async throws -> [SupportedAgentKind],
        discoverAgentDiscovery: ((Host.ID) async throws -> HerdrCoreLaunch.InstalledAgents)? = nil,
        discoverTemplates: @escaping (Host.ID) async throws -> [AgentTemplate] = { _ in [] },
        startTemplate: @escaping (TemplateLaunchRequest, Host.ID) async throws -> Agent = { _, _ in
            throw TransportError.hostFeatureUnavailable(feature: String(localized: "Templates"))
        },
        remoteHome: @escaping (Host.ID) async throws -> String,
        start: @escaping (AgentLaunchRequest, LaunchDestination, Host.ID) async throws -> Agent,
        awaitAgentVisible: @escaping (ConsoleAgent.ID) async -> Void,
        isAgentListed: @escaping (ConsoleAgent.ID) -> Bool = { _ in true },
        programExit: @escaping (ConsoleAgent.ID) -> ProgramExit? = { _ in nil },
        origin: LaunchOrigin? = nil,
        gitHubLaunch: GitHubLaunch? = nil,
        recents: RecentLaunchStore = RecentLaunchStore(),
        offersDesktopAppNames: @escaping (Host.ID) -> Bool = { _ in false },
        offersConnectedWorktrees: @escaping (Host.ID) -> Bool = { _ in false },
        capabilities: @escaping (Host) -> HostCapabilities = \.capabilities,
        presets: @escaping () -> [LaunchPreset] = { [] },
        accountVariable: @escaping (Host.ID, SupportedAgentKind) async throws -> String? = { _, kind in
            kind.configDirectoryVariable
        },
        generateWorktreeBranch: @escaping () -> String = { GitBranchName.generatedWorktreeBranch() },
        liveDirectories: @escaping (Host.ID) -> [String] = { _ in [] }
    ) {
        self.offersDesktopAppNames = offersDesktopAppNames
        self.offersConnectedWorktrees = offersConnectedWorktrees
        self.presetsProvider = presets
        self.accountVariable = accountVariable
        self.generateWorktreeBranch = generateWorktreeBranch
        self.liveDirectoriesProvider = liveDirectories
        let hostChoices = LaunchHostChoice.grouped(hosts)
        self.hosts = hosts
        self.capabilities = capabilities
        self.origin = origin
        self.gitHubLaunch = gitHubLaunch
        self.workspacesProvider = workspaces
        self.existingAgentNames = existingAgentNames
        self.discoverAgentKinds = discoverAgentKinds
        self.discoverAgentDiscovery = discoverAgentDiscovery
        self.discoverTemplates = discoverTemplates
        self.remoteHome = remoteHome
        self.start = start
        self.startTemplate = startTemplate
        self.awaitAgentVisible = awaitAgentVisible
        self.isAgentListed = isAgentListed
        self.programExit = programExit
        self.recents = recents
        // Origin wins; else the item's Server; else the Server last chosen
        // here; else the one Host's first Server when there is only one Host.
        self.selectedHostID =
            origin?.hostID
            ?? gitHubLaunch?.hostID
            ?? recents.preferredHostID(in: hosts)
            ?? (hostChoices.count == 1 ? hostChoices.first?.servers.first?.id : nil)
        pickedWorkspaceID = gitHubLaunch?.workspaceID
        if origin == nil, selectedHost?.serverKind == .cmux, let configured = recents.defaultDirectory {
            existingWorkspaceDirectory = configured
            newWorkspaceDirectory = configured
        }
        remembersHostPicks = true
    }

    // MARK: From a pull request or an issue

    /// The checkout of the item's repository that the chosen Workspace is,
    /// while the Agent starts in an existing Workspace.
    var gitHubCheckout: GitHubLaunch.Checkout? {
        guard let gitHubLaunch, origin == nil, launchTarget == .existingWorkspace,
            let selectedHostID, let selectedWorkspaceID
        else { return nil }
        return gitHubLaunch.checkouts.first { $0.hostID == selectedHostID && $0.workspaceID == selectedWorkspaceID }
    }

    /// The Worktree follows the item: its branch, what it starts from, and
    /// what the footer says. Only in a checkout of the item's repository.
    var followsGitHubItem: Bool {
        offersWorktree && gitHubWorktreeSource != nil
    }

    private var gitHubWorktreeSource: GitHubWorktreeStart.Source? {
        guard gitHubCheckout != nil else { return nil }
        return gitHubLaunch?.source
    }

    /// The directory on the Host where a checkout of the repository has
    /// `branch` checked out, where git would refuse it a second time.
    private func gitHubHolder(of branch: String) -> String? {
        gitHubLaunch?.checkouts.lazy.compactMap { $0.checkedOut[branch] }.first
    }

    /// The pull request's branch, which a Worktree can check out at the pull
    /// request's commits. A fork's branch named as the repository's default
    /// one is not: on the Host that name is the user's own branch.
    private var gitHubPullRequestBranch: String? {
        guard case .pullRequest(_, let head, let isCrossRepository) = gitHubWorktreeSource, !head.isEmpty,
            !(isCrossRepository && head == gitHubLaunch?.defaultBranch)
        else { return nil }
        return head
    }

    /// A pull request's own branch while no checkout on the Host holds it,
    /// else a generated one; nil when the Worktree does not follow the item.
    private var suggestedGitHubBranch: String? {
        guard followsGitHubItem else { return nil }
        if let head = gitHubPullRequestBranch, gitHubHolder(of: head) == nil {
            return head
        }
        return generateWorktreeBranch()
    }

    /// The Workspace footer when opened from an item: which Agent's
    /// checkout of the repository it is, or that the Host has none.
    var gitHubWorkspaceNote: String? {
        guard let gitHubLaunch, origin == nil, launchTarget == .existingWorkspace else { return nil }
        if let checkout = gitHubCheckout {
            return String(localized: "The checkout of \(gitHubLaunch.repository) that \(checkout.agentName) works in.")
        }
        guard gitHubLaunch.checkouts.isEmpty else { return nil }
        return String(localized: "No Agent on \(gitHubLaunch.hostName) works in \(gitHubLaunch.repository) yet. Choose a folder.")
    }

    /// The Worktree footer while it follows the item and the branch is
    /// usable; `worktreeBranchErrorMessage` says what is wrong otherwise.
    var gitHubWorktreeNote: String? {
        guard followsGitHubItem, let gitHubLaunch, let source = gitHubWorktreeSource else { return nil }
        guard startsInNewWorktree else {
            return String(localized: "Run the Agent in a clean checkout instead of the one above.")
        }
        let repository = gitHubLaunch.repository
        let branch = worktreeBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        switch source {
        case .pullRequest(_, let head, _):
            if branch == gitHubPullRequestBranch {
                return String(localized: "A fresh checkout of \(repository) on this pull request's branch.")
            }
            // The new branch starts from the commits fetched at Start, never
            // from a local branch of the same name, which may have diverged.
            if let holder = gitHubHolder(of: head) {
                return String(localized: "\(head) is checked out in \(holder), so the worktree gets a new branch that starts from the pull request's latest commits.")
            }
            return String(localized: "A fresh checkout of \(repository) on a new branch that starts from the pull request's latest commits.")
        case .defaultBranch(let name):
            return String(localized: "A fresh checkout of \(repository) on a new branch that starts from \(name).")
        }
    }

    /// The Agent footer when opened from an item.
    var gitHubAgentNote: String? {
        guard gitHubLaunch != nil else { return nil }
        return String(localized: "The message goes into the new Agent's Composer once it starts. Nothing is sent until you send it.")
    }

    /// What `submit()` fetches before it makes a Worktree that follows the
    /// item.
    private var pendingGitHubWorktreeStart: GitHubWorktreeStart? {
        guard followsGitHubItem, startsInNewWorktree, let checkout = gitHubCheckout,
            let source = gitHubWorktreeSource, let branch = Self.nonEmptyTrimmed(worktreeBranch)
        else { return nil }
        return GitHubWorktreeStart(
            directory: checkout.topLevel, remote: checkout.remote, source: source, branch: branch,
            isPullRequestBranch: branch == gitHubPullRequestBranch)
    }

    /// Whether the fresh-worktree variant is offered. An origin launch is
    /// defined by landing in the origin agent's directory, and a worktree
    /// launch lands in a brand-new checkout instead — the two cannot both
    /// hold, so the origin flow drops the option rather than silently
    /// ignoring the requested directory.
    var offersWorktree: Bool {
        origin == nil
            && (selectedHost?.capabilities.worktrees != false
                || selectedHostID.map(offersConnectedWorktrees) == true)
    }

    var canStartInNewWorktree: Bool {
        switch launchTarget {
        case .existingWorkspace: selectedWorkspaceID != nil
        case .newWorkspace: worktreeSourceDirectory != nil
        }
    }

    private var worktreeSourceDirectory: String? {
        guard launchTarget == .newWorkspace else { return nil }
        return Self.nonEmptyTrimmed(newWorkspaceDirectory)
    }

    /// Whether the form asks for Workspace and tab names. Its Agent name is
    /// independent of them.
    var offersWorkspaceAndTabNames: Bool {
        selectedHost.map { capabilities($0).tabNames } != false
    }

    /// Whether New Workspace asks for a name. A herdr-core Host has none of its
    /// own, so only while its desktop app can apply one.
    var offersWorkspaceName: Bool {
        offersWorkspaceAndTabNames
            || selectedHost.map { capabilities($0).namesNewWorkspaces } == true
            || selectedHostID.map(offersDesktopAppNames) == true
    }

    /// A herdr-core Host, and a tmux Host, find Agents through the user's
    /// interactive shell (ADR 0032), not the Host's PATH.
    var discoversThroughUserShell: Bool {
        [.herdrCore, .tmux, .rex, .cmux].contains(selectedHost?.serverKind)
    }

    private var selectedHost: Host? {
        hosts.first(where: { $0.id == selectedHostID })
    }

    /// Whether the form offers Existing vs New Workspace. Origin launches
    /// inherit the origin agent's Workspace and directory, so the choice
    /// would contradict that inheritance.
    var offersNewWorkspace: Bool { origin == nil }

    var directoryErrorMessage: String? {
        guard origin == nil else { return nil }
        let raw: String? = switch launchTarget {
        case .newWorkspace:
            Self.nonEmptyTrimmed(newWorkspaceDirectory)
        case .existingWorkspace:
            startsInNewWorktree ? nil : Self.nonEmptyTrimmed(existingWorkspaceDirectory)
        }
        guard let raw else { return nil }
        if RemoteHostPath.isAbsolute(raw) || raw == "~" || raw.hasPrefix("~/") {
            return nil
        }
        return String(localized: "Enter an absolute directory path (e.g. /path/to/repo or ~/repo).")
    }

    /// The workspaces the selected Host knows; empty when no Host is picked.
    var workspaces: [ConsoleWorkspace] {
        guard let selectedHostID else { return [] }
        return workspacesProvider(selectedHostID)
    }

    var parsedArguments: Result<[String], ArgumentError> {
        Self.parseArguments(Self.normalizeSmartPunctuation(arguments))
    }

    var argumentErrorMessage: String? {
        guard case .failure(let error) = parsedArguments else { return nil }
        return error.message
    }

    /// User-facing name feedback; nil while the field is empty (empty means
    /// "use the generated default").
    var nameErrorMessage: String? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return AgentName.validationError(trimmed)
    }

    /// The name `submit()` falls back to while the field is empty; nil until
    /// a Host and Agent are selected. Shown as the field's placeholder so the
    /// fallback is never a surprise.
    var defaultAgentName: String? {
        guard let selectedHostID else { return nil }
        let taken = existingAgentNames(selectedHostID)
        if let selectedTemplate {
            return Self.defaultAgentName(forTemplate: selectedTemplate.name, taken: taken)
        }
        guard let kind = selectedAgentKind else { return nil }
        let aliasBase = selectedAccountAlias.flatMap { alias -> String? in
            let lower = alias.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return AgentName.validationError(lower) == nil ? lower : nil
        }
        let base = selectedPreset.flatMap(Self.agentNameBase) ?? aliasBase ?? kind.rawValue
        return Self.defaultAgentName(base: base, taken: taken)
    }

    /// Account aliases available for the currently selected harness on the selected Host.
    var selectedAgentAliases: [AgentAccountAlias] {
        guard let selectedAgentKind else { return [] }
        return availableAccountAliases.filter { $0.kind == selectedAgentKind }
    }

    var selectedAccountAlias: AgentAccountAlias? {
        guard let selectedAccountAliasID else { return nil }
        return selectedAgentAliases.first { $0.id == selectedAccountAliasID }
    }

    /// The presets of the harnesses the selected Host has, offered in the
    /// Agent picker to jump straight to a preset and its harness.
    var availablePresets: [LaunchPreset] {
        presetsProvider().filter { availableAgentKinds.contains($0.kind) }
    }

    /// The presets for the currently selected harness, offered by the Preset
    /// picker so another harness's presets never appear under it.
    var selectedAgentPresets: [LaunchPreset] {
        guard let selectedAgentKind else { return [] }
        return availablePresets.filter { $0.kind == selectedAgentKind }
    }

    var selectedPreset: LaunchPreset? {
        guard let selectedPresetID else { return nil }
        return availablePresets.first { $0.id == selectedPresetID }
    }

    /// A preset's name as an Agent name when herdr accepts it lowercased
    /// (`Work` gives `work`); nil otherwise.
    private static func agentNameBase(_ preset: LaunchPreset) -> String? {
        let name = preset.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return AgentName.validationError(name) == nil ? name : nil
    }

    /// A Template's command is its own, so the form asks for no arguments.
    var offersArguments: Bool { selectedTemplate == nil }

    /// A Template's start can wait out the program's first report, long enough
    /// for the form to say so.
    var isStartingTemplate: Bool { state == .starting && selectedTemplate != nil }

    /// User-facing branch feedback; nil while the toggle is off or the field
    /// is empty (empty means "use herdr's generated branch").
    var worktreeBranchErrorMessage: String? {
        guard startsInNewWorktree else { return nil }
        let branch = worktreeBranch.trimmingCharacters(in: .whitespacesAndNewlines)
        // Following an item, the branch is the user's to name: there is no
        // generated one to fall back to, and one checked out on the Host
        // cannot be checked out again.
        if followsGitHubItem {
            if let problem = GitBranchName.validationError(branch) { return problem }
            if let holder = gitHubHolder(of: branch) {
                return String(localized: "\(branch) is already checked out in \(holder).")
            }
            return nil
        }
        guard !branch.isEmpty else { return nil }
        return GitBranchName.validationError(branch)
    }

    /// Whether the form is complete enough to dispatch.
    var canSubmit: Bool {
        discoveryHostID != nil && hasLaunchTarget
            && directoryErrorMessage == nil
            && nameErrorMessage == nil
            && hasCompleteAgentChoice
            && worktreeBranchErrorMessage == nil
            && state != .starting
    }

    /// A Template goes through no shell, so it stays open when discovery failed.
    private var hasCompleteAgentChoice: Bool {
        if selectedTemplate != nil { return true }
        return selectedAgentKind != nil && parsedArguments.isSuccess
            && agentDiscoveryState == .loaded
    }

    private var pendingLaunch: Launch? {
        let typed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedName = typed.isEmpty ? nil : typed
        if let selectedTemplate {
            return .template(selectedTemplate, name: typedName ?? defaultAgentName)
        }
        guard let selectedAgentKind, case .success(let arguments) = parsedArguments,
            let agentName = typedName ?? defaultAgentName
        else { return nil }
        return .kind(selectedAgentKind, arguments: arguments, name: agentName)
    }

    /// Existing Workspace and origin launches need a reported Workspace;
    /// a New Workspace launch is complete as chosen, because a name-only
    /// launch resolves its directory at submit.
    private var hasLaunchTarget: Bool {
        if origin != nil { return selectedWorkspaceID != nil }
        switch launchTarget {
        case .existingWorkspace:
            return selectedWorkspaceID != nil
        case .newWorkspace:
            // Directory is optional: a name-only launch falls back to the
            // Host's home directory at submit.
            return true
        }
    }

    /// Whether the sheet may be dismissed without abandoning an in-flight
    /// launch whose server-side outcome may already be committed.
    var canDismiss: Bool {
        state != .starting
    }

    func discoverAgents() async {
        availableAgentKinds = []
        availableAccountAliases = []
        withAutomaticPreset {
            selectedAgentKind = nil
            selectedPresetID = nil
            selectedAccountAliasID = nil
        }
        availableTemplates = []
        selectedTemplate = nil
        guard let hostID = discoveryHostID else {
            agentDiscoveryState = .idle
            return
        }
        agentDiscoveryState = .loading
        // Heeler's own list does not depend on this one, so an ask that fails
        // leaves the form with Heeler's agents.
        let templates = (try? await discoverTemplates(hostID)) ?? []
        guard !Task.isCancelled, discoveryHostID == hostID else { return }
        availableTemplates = templates
        do {
            let kinds: [SupportedAgentKind]
            let aliases: [AgentAccountAlias]
            if let discoverAgentDiscovery {
                let installed = try await discoverAgentDiscovery(hostID)
                kinds = installed.kinds
                aliases = installed.aliases
            } else {
                kinds = try await discoverAgentKinds(hostID)
                aliases = []
            }
            guard !Task.isCancelled, discoveryHostID == hostID else { return }
            availableAgentKinds = kinds
            availableAccountAliases = aliases
            if let pending = pendingRecentSelection, pending.hostID == hostID, kinds.contains(pending.agentKind) {
                applyPendingRecentAgentSelection(for: hostID)
            } else if let remembered = recents.agentKind, kinds.contains(remembered) {
                pendingRecentSelection = nil
                selectedAgentKind = remembered
            } else {
                pendingRecentSelection = nil
                selectedAgentKind = kinds.first
            }
            if kinds.isEmpty { selectedTemplate = templates.first }
            agentDiscoveryState = .loaded
        } catch is CancellationError {
            guard !Task.isCancelled, discoveryHostID == hostID else { return }
            agentDiscoveryState = .idle
        } catch {
            guard !Task.isCancelled, discoveryHostID == hostID else { return }
            selectedTemplate = templates.first
            agentDiscoveryState = .failed(Self.discoveryMessage(for: error))
        }
    }

    /// Dispatches the command via `agent.start`. Incomplete forms are ignored;
    /// on success the state flips to `.started` carrying the new Agent's
    /// Console identity for the screen to dismiss and open.
    func submit() async {
        guard
            !isStarting,
            let hostID = discoveryHostID,
            let launch = pendingLaunch,
            directoryErrorMessage == nil,
            worktreeBranchErrorMessage == nil,
            nameErrorMessage == nil
        else { return }
        let preset = selectedPreset
        let accountAlias = selectedAccountAlias
        isStarting = true
        defer { isStarting = false }
        // Resolve an empty or `~`-prefixed directory against Default Directory
        // and the Host's home directory at submit so an unreachable Host reports
        // here instead of blocking editing.
        if origin == nil, launchTarget == .newWorkspace {
            let typed = Self.nonEmptyTrimmed(newWorkspaceDirectory)
            let candidate = typed ?? recents.defaultDirectory
            if candidate == nil || candidate == "~" || candidate?.hasPrefix("~/") == true {
                state = .starting
                do {
                    let home = try await remoteHome(hostID)
                    guard selectedHostID == hostID,
                        launchTarget == .newWorkspace,
                        Self.nonEmptyTrimmed(newWorkspaceDirectory) == typed
                    else {
                        state = .editing
                        return
                    }
                    guard RemoteHostPath.isAbsolute(home) else {
                        state = .failed(
                            String(localized: "The Host's home directory is not a usable path: \(home)"))
                        return
                    }
                    newWorkspaceDirectory = Self.expandTilde(candidate, home: home)
                } catch {
                    state = .failed(Self.homeProbeMessage(for: error))
                    return
                }
            } else if let candidate, typed == nil {
                newWorkspaceDirectory = candidate
            }
        }
        var resolvedExistingDirectory: String?
        if origin == nil, launchTarget == .existingWorkspace, !startsInNewWorktree {
            let typed = Self.nonEmptyTrimmed(existingWorkspaceDirectory)
            let candidate = typed ?? (workspacesHaveDirectories ? nil : recents.defaultDirectory)
            if let candidate {
                if candidate == "~" || candidate.hasPrefix("~/") {
                    state = .starting
                    do {
                        let home = try await remoteHome(hostID)
                        guard selectedHostID == hostID,
                            launchTarget == .existingWorkspace,
                            Self.nonEmptyTrimmed(existingWorkspaceDirectory) == typed
                        else {
                            state = .editing
                            return
                        }
                        guard RemoteHostPath.isAbsolute(home) else {
                            state = .failed(
                                String(localized: "The Host's home directory is not a usable path: \(home)"))
                            return
                        }
                        resolvedExistingDirectory = Self.expandTilde(candidate, home: home)
                    } catch {
                        state = .failed(Self.homeProbeMessage(for: error))
                        return
                    }
                } else {
                    resolvedExistingDirectory = candidate
                }
            }
        }
        guard let formDestination = launchDestination else { return }
        // A preset may await the Host below while the form stays editable:
        // what the launch is sent to is fixed here, and a form changed
        // meanwhile is not launched.
        let target = SubmittedTarget(destination: formDestination, workspaceID: selectedWorkspaceID, tabLabel: tabLabel)
        let worktreeStart = pendingGitHubWorktreeStart
        state = .starting
        var launchSpec: AgentHarnessLaunchSpec?
        var resolvedHome: String?
        var resolvedAccountVariable: String?
        if case .kind(let kind, let formArgs, let agentName) = launch {
            let candidateSpec = AgentHarnessLaunchSpec(
                kind: kind,
                name: agentName,
                accountAlias: accountAlias,
                preset: preset,
                extraArguments: formArgs)
            do {
                if candidateSpec.needsHome {
                    resolvedHome = try await remoteHome(hostID)
                }
                if candidateSpec.needsAccountVariable {
                    do {
                        resolvedAccountVariable = try await accountVariable(hostID, kind)
                    } catch {
                        state = .failed(HostAccountsStore.changeMessage(for: error))
                        return
                    }
                }
                guard selectedHostID == hostID,
                    selectedPresetID == preset?.id,
                    selectedAccountAliasID == accountAlias?.id,
                    launchDestination.map({
                        SubmittedTarget(destination: $0, workspaceID: selectedWorkspaceID, tabLabel: tabLabel)
                    }) == target
                else {
                    state = .editing
                    return
                }
                // Validate early before any worktree creation side effects.
                _ = try AgentLaunchBuilder.buildRequest(
                    candidateSpec,
                    home: resolvedHome,
                    accountVariable: resolvedAccountVariable)
                launchSpec = candidateSpec
            } catch let problem as AgentLaunchBuilder.Problem {
                state = .failed(problem.message)
                return
            } catch {
                state = .failed(Self.homeProbeMessage(for: error))
                return
            }
        }
        // Following an item, the Worktree starts from the commit fetched now,
        // and the form must still say what was submitted once it arrives.
        var destination = formDestination
        if let worktreeStart, let gitHubLaunch, case .newWorktree(let spec) = formDestination {
            do {
                let commit = try await gitHubLaunch.worktreeStart(worktreeStart, hostID)
                guard selectedHostID == hostID, pendingGitHubWorktreeStart == worktreeStart,
                    launchDestination.map({
                        SubmittedTarget(destination: $0, workspaceID: selectedWorkspaceID, tabLabel: tabLabel)
                    }) == target
                else {
                    state = .editing
                    return
                }
                destination = .newWorktree(
                    WorktreeSpec(branch: spec.branch, base: commit, sourceDirectory: spec.sourceDirectory))
            } catch let failure as GitHubWorktreeStartFailure {
                state = .failed(failure.message)
                return
            } catch {
                state = .failed(
                    GitHubWorktreeStartFailure.unreachable(Self.ownWords(of: error) ?? String(describing: error)).message)
                return
            }
        }
        if case .newWorktree(let spec) = destination,
            spec.branch == nil,
            selectedHost?.serverKind != .herdrTUI
        {
            destination = .newWorktree(
                WorktreeSpec(
                    branch: "worktree/" + generateWorktreeBranch(),
                    base: spec.base,
                    sourceDirectory: spec.sourceDirectory))
        }
        let workspaceID: String?
        switch destination {
        case .newWorkspace:
            workspaceID = nil
        case .newWorktree(let spec) where spec.sourceDirectory != nil:
            workspaceID = nil
        case .existingWorkspace, .newWorktree:
            workspaceID = target.workspaceID
        }
        let launchCWD = origin?.cwd ?? resolvedExistingDirectory
        do {
            let agent: Agent
            switch launch {
            case .kind:
                guard var spec = launchSpec else { return }
                spec.workspaceID = workspaceID
                spec.cwd = launchCWD
                spec.tabLabel = offersWorkspaceAndTabNames ? Self.nonEmptyTrimmed(target.tabLabel) : nil
                let builtRequest: AgentLaunchRequest
                do {
                    builtRequest = try AgentLaunchBuilder.buildRequest(
                        spec,
                        home: resolvedHome,
                        accountVariable: resolvedAccountVariable)
                } catch {
                    state = .failed(error.message)
                    return
                }
                agent = try await start(builtRequest, destination, hostID)
            case .template(let template, let agentName):
                var newWorkspace: NewWorkspaceSpec?
                if case .newWorkspace(let spec) = destination { newWorkspace = spec }
                var worktree: WorktreeSpec?
                if case .newWorktree(let spec) = destination { worktree = spec }
                agent = try await startTemplate(
                    TemplateLaunchRequest(
                        template: template.name, name: agentName, workspaceID: workspaceID,
                        cwd: launchCWD, newWorkspace: newWorkspace, worktree: worktree),
                    hostID)
            }
            let resolvedWorkspaceID = workspaceID ?? agent.workspaceID
            if origin == nil {
                recents.rememberHost(hostID)
                let chosenDir: String? = switch destination {
                case .newWorkspace(let spec): spec.directory
                case .existingWorkspace:
                    resolvedExistingDirectory
                        ?? workspaces.first(where: { $0.id == resolvedWorkspaceID })?.launchDirectory
                        ?? (agent.cwd.isEmpty ? nil : agent.cwd)
                case .newWorktree(let spec):
                    spec.sourceDirectory
                        ?? workspaces.first(where: { $0.id == resolvedWorkspaceID })?.launchDirectory
                        ?? (agent.cwd.isEmpty ? nil : agent.cwd)
                }
                if let chosenDir, RemoteHostPath.isAbsolute(chosenDir) {
                    if let connection = selectedHostConnection {
                        recents.rememberDirectory(chosenDir, for: connection)
                    }
                    if case .kind(let kind, _, _) = launch {
                        let targetKind: RecentLaunchStore.RecentLaunch.TargetKind =
                            if case .newWorkspace = destination { .newWorkspace } else { .existingWorkspace }
                        let wsLabel = workspaces.first(where: { $0.id == resolvedWorkspaceID })?.label
                        recents.rememberLaunch(
                            RecentLaunchStore.RecentLaunch(
                                hostID: hostID,
                                agentKind: kind,
                                directory: chosenDir,
                                workspaceID: targetKind == .existingWorkspace ? resolvedWorkspaceID : nil,
                                workspaceLabel: targetKind == .existingWorkspace ? wsLabel : nil,
                                targetKind: targetKind,
                                presetID: preset?.id,
                                accountAliasName: accountAlias?.name))
                    }
                }
                recentsRevision &+= 1
            }
            recents.rememberWorkspace(resolvedWorkspaceID, for: hostID)
            if case .kind(let kind, _, _) = launch {
                recents.rememberAgentKind(kind)
                if let preset {
                    recents.rememberPreset(preset.id, for: kind)
                } else if availablePresets.contains(where: { $0.kind == kind }) {
                    recents.rememberPreset(nil, for: kind)
                }
                if let accountAlias {
                    recents.rememberAccountAlias(accountAlias.name, for: kind)
                } else if availableAccountAliases.contains(where: { $0.kind == kind }) {
                    recents.rememberAccountAlias(nil, for: kind)
                }
            }
            let startedID = ConsoleAgent.ID(hostID: hostID, paneID: agent.paneID)
            // The wait is bounded; on timeout the owner still navigates and
            // the row catches up with the next resync.
            await awaitAgentVisible(startedID)
            if let exit = programExit(startedID) {
                // The words of an end before the launch returned, which only
                // the Host's timing tells apart from this one.
                var ended: any Error = ProgramEndedAtLaunch(exit: exit)
                if case .newWorktree = destination {
                    ended = WorktreeAgentStartFailure(checkoutPath: agent.cwd, underlying: ended)
                }
                state = .failed(Self.message(for: ended, launched: launch))
            } else if case .template = launch {
                state = isAgentListed(startedID) ? .started(startedID) : .startedAsTerminal
            } else {
                state = .started(startedID)
            }
        } catch {
            state = .failed(Self.message(for: error, launched: launch))
        }
    }

    /// Where a submitted launch goes, as the form said when it was submitted.
    private struct SubmittedTarget: Equatable {
        let destination: LaunchDestination
        let workspaceID: String?
        let tabLabel: String
    }

    private static func expandTilde(_ path: String?, home: String) -> String {
        guard let path, !path.isEmpty, path != "~" else { return home }
        if path.hasPrefix("~/") {
            let trimmedHome = home.hasSuffix("/") ? String(home.dropLast()) : home
            return trimmedHome + "/" + path.dropFirst(2)
        }
        return path
    }

    /// Assembles the Transport variant from the current form. Nil when the
    /// chosen target is incomplete, so `submit()` is a no-op rather than
    /// inventing a Workspace id.
    private var launchDestination: LaunchDestination? {
        if origin != nil {
            guard selectedWorkspaceID != nil else { return nil }
            return .existingWorkspace
        }
        switch launchTarget {
        case .existingWorkspace:
            guard selectedWorkspaceID != nil else { return nil }
            if offersWorktree && startsInNewWorktree {
                return .newWorktree(
                    WorktreeSpec(
                        branch: Self.nonEmptyTrimmed(worktreeBranch),
                        base: followsGitHubItem ? nil : Self.nonEmptyTrimmed(worktreeBase)))
            }
            return .existingWorkspace
        case .newWorkspace:
            guard let directory = Self.nonEmptyTrimmed(newWorkspaceDirectory) else {
                return nil
            }
            if offersWorktree && startsInNewWorktree, let source = worktreeSourceDirectory {
                return .newWorktree(
                    WorktreeSpec(
                        branch: Self.nonEmptyTrimmed(worktreeBranch),
                        base: followsGitHubItem ? nil : Self.nonEmptyTrimmed(worktreeBase),
                        sourceDirectory: source))
            }
            return .newWorkspace(
                NewWorkspaceSpec(
                    directory: directory,
                    label: offersWorkspaceName ? Self.nonEmptyTrimmed(newWorkspaceLabel) : nil))
        }
    }

    /// Parses a familiar shell-like argument string into argv without ever
    /// passing it through a shell. Quotes group whitespace, adjacent quoted
    /// and unquoted segments join one argument, and backslash escapes the next
    /// character. Empty quoted arguments are preserved.
    nonisolated static func parseArguments(_ input: String) -> Result<[String], ArgumentError> {
        enum Quote {
            case single
            case double
        }

        var result: [String] = []
        var current = ""
        var hasCurrent = false
        var quote: Quote?
        var escaping = false

        for character in input {
            if escaping {
                guard !isControl(character) else {
                    return .failure(.controlCharacter)
                }
                current.append(character)
                hasCurrent = true
                escaping = false
                continue
            }

            switch quote {
            case .single:
                if character == "'" {
                    quote = nil
                } else {
                    guard !isControl(character) else {
                        return .failure(.controlCharacter)
                    }
                    current.append(character)
                }
                hasCurrent = true
            case .double:
                if character == "\"" {
                    quote = nil
                } else if character == "\\" {
                    escaping = true
                } else {
                    guard !isControl(character) else {
                        return .failure(.controlCharacter)
                    }
                    current.append(character)
                }
                hasCurrent = true
            case nil:
                if character == "'" {
                    quote = .single
                    hasCurrent = true
                } else if character == "\"" {
                    quote = .double
                    hasCurrent = true
                } else if character == "\\" {
                    escaping = true
                    hasCurrent = true
                } else if character.isWhitespace {
                    if hasCurrent {
                        result.append(current)
                        current = ""
                        hasCurrent = false
                    }
                } else {
                    guard !isControl(character) else {
                        return .failure(.controlCharacter)
                    }
                    current.append(character)
                    hasCurrent = true
                }
            }
        }

        guard !escaping else { return .failure(.danglingEscape) }
        switch quote {
        case .single: return .failure(.unclosedSingleQuote)
        case .double: return .failure(.unclosedDoubleQuote)
        case nil: break
        }
        if hasCurrent {
            result.append(current)
        }
        return .success(result)
    }

    /// The fallback for an empty name field: the kind itself, then `kind-2`,
    /// `kind-3`, … skipping names already live on the Host. Kind identifiers
    /// are lowercase ASCII, so the result always passes herdr's name rule.
    static func defaultAgentName(for kind: SupportedAgentKind, taken: Set<String>) -> String {
        defaultAgentName(base: kind.rawValue, taken: taken)
    }

    /// A Template's file name may be no agent name, or leave no room for a
    /// suffix: that Agent goes unnamed, and its row shows what it runs.
    static func defaultAgentName(forTemplate template: String, taken: Set<String>) -> String? {
        let name = defaultAgentName(base: template, taken: taken)
        // A suffix that would shorten the Template's name names no Agent.
        guard name.hasPrefix(template) else { return nil }
        return AgentName.validationError(name) == nil ? name : nil
    }

    static func defaultAgentName(base: String, taken: Set<String>) -> String {
        guard taken.contains(base) else { return base }
        var suffix = 2
        while taken.contains(suffixed(base, suffix)) { suffix += 1 }
        return suffixed(base, suffix)
    }

    /// `base-n`, the base shortened so the whole stays within herdr's
    /// 32-character name limit (a preset's name can use all 32).
    private static func suffixed(_ base: String, _ suffix: Int) -> String {
        let tail = "-\(suffix)"
        return String(base.prefix(max(1, agentNameLimit - tail.count))) + tail
    }

    private static let agentNameLimit = 32

    /// Normalizes smart punctuation that arrives through paste or a
    /// third-party keyboard. The editor itself disables these substitutions;
    /// this is a defensive parse-boundary fallback, never an edit-time write.
    nonisolated static func normalizeSmartPunctuation(_ text: String) -> String {
        guard text.contains(where: Self.isSmartPunctuation) else { return text }
        var result = ""
        result.reserveCapacity(text.count + 2)
        for character in text {
            switch character {
            case "\u{201C}", "\u{201D}":  // curly double quotes
                result.append("\"")
            case "\u{2018}", "\u{2019}":  // curly single quotes
                result.append("'")
            case "\u{2014}":  // em dash, iOS's replacement for "--"
                result.append("--")
            case "\u{2013}":  // en dash
                result.append("-")
            default:
                result.append(character)
            }
        }
        return result
    }

    private nonisolated static func isSmartPunctuation(_ character: Character) -> Bool {
        switch character {
        case "\u{201C}", "\u{201D}", "\u{2018}", "\u{2019}", "\u{2014}", "\u{2013}":
            true
        default:
            false
        }
    }

    private static func nonEmptyTrimmed(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private nonisolated static func isControl(_ character: Character) -> Bool {
        character.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0)
        }
    }

    private static func discoveryMessage(for error: any Error) -> String {
        switch error {
        case TransportError.sshUnreachable:
            String(localized: "The Host is not connected.")
        case TransportError.timedOut:
            String(localized: "Agent detection timed out.")
        case TransportError.hostFeatureUnavailable(let feature):
            feature
        default:
            ownWords(of: error) ?? String(localized: "Detecting Agents failed: \(String(describing: error))")
        }
    }

    /// An error's own words, when it has some: what tmux or a core said when
    /// it refused, or a TransportError's presentation. Nil for an error only
    /// its description names.
    private static func ownWords(of error: any Error) -> String? {
        switch error {
        case TransportError.malformedResponse(let detail):
            // Its presentation names herdr, which a tmux refusal is not.
            detail
        case let transportError as TransportError:
            transportError.presentation.message
        default:
            nil
        }
    }

    /// User-facing copy for a failed home-directory probe: the same
    /// TransportError arms the launch path maps, with the probe's subject.
    static func homeProbeMessage(for error: any Error) -> String {
        switch error {
        case TransportError.sshUnreachable:
            String(localized: "The Host is not connected, so its home directory could not be resolved.")
        case TransportError.timedOut:
            String(localized: "Resolving the Host's home directory timed out.")
        default:
            String(localized: "Could not determine the Host's home directory: \(ownWords(of: error) ?? String(describing: error))")
        }
    }

    /// The core reports a command `sh -c` could not find as exit code 127.
    private static func message(forTemplate template: String, endedWith exit: ProgramExit) -> String {
        message(
            for: template, endedWith: exit,
            commandNotFound: String(localized: "That code means its command was not found: a Template runs without your shell, so it needs a full path or a PATH of its own."))
    }

    /// A kind goes through the Host's login shell, so its 127 is that shell's.
    private static func message(forKind kind: SupportedAgentKind, endedWith exit: ProgramExit) -> String {
        message(
            for: kind.displayName, endedWith: exit,
            commandNotFound: String(localized: "That code means the Host's shell could not find its command."))
    }

    private static func message(
        for program: String, endedWith exit: ProgramExit, commandNotFound: String
    ) -> String {
        switch exit.code {
        case 0:
            String(localized: "\(program) finished right after it started, so no Agent is running.")
        case 127:
            String(localized: "\(program) ended right after it started, with exit code 127, so no Agent is running. \(commandNotFound)")
        case let code?:
            String(localized: "\(program) ended right after it started, with exit code \(code), so no Agent is running.")
        case nil:
            String(localized: "\(program) ended right after it started, so no Agent is running.")
        }
    }

    private static func message(for launch: Launch, endedWith exit: ProgramExit) -> String {
        switch launch {
        case .kind(let kind, _, _): message(forKind: kind, endedWith: exit)
        case .template(let template, _): message(forTemplate: template.name, endedWith: exit)
        }
    }

    private static func message(for error: any Error, launched launch: Launch) -> String {
        switch error {
        case TransportError.sshUnreachable:
            String(localized: "The Host is not connected.")
        case TransportError.timedOut:
            String(localized: "The Host did not answer in time.")
        case TransportError.gitTimedOut:
            String(localized: "The Host's git did not answer in time.")
        case TransportError.coreMutationOutcomeUnknown:
            String(localized: "The Host did not confirm the launch. The Agent may still have started, so check the Host before trying again.")
        case TransportError.hostFeatureUnavailable(let feature):
            feature
        case let worktree as HerdrCoreWorktreeError:
            worktree.message
        case let template as HerdrCoreTemplateError:
            template.message
        case let ended as ProgramEndedAtLaunch:
            message(for: launch, endedWith: ended.exit)
        case let failure as WorktreeAgentStartFailure:
            String(localized: "The worktree is ready at \(failure.checkoutPath), but the Agent did not start. \(message(for: failure.underlying, launched: launch))")
        case let apiError as HerdrAPIError where apiError.code == "not_git_worktree":
            // The one dedicated worktree.create error code (#97); everything
            // else collapses into worktree_create_failed with raw git stderr,
            // which the passthrough below surfaces as-is.
            String(localized: "This workspace is not inside a Git repository, so no worktree can be created from it.")
        case let apiError as HerdrAPIError where apiError.code == "worktree_create_failed":
            String(localized: "Creating the worktree failed: \(apiError.message)")
        case let apiError as HerdrAPIError
            where apiError.code == "unsupported_agent_kind" && launch.kind == .muse:
            // Kind captured at submit, not the picker after await. Discovery
            // does not prove herdr supports Muse (#289); keep the server
            // reason and tell the user how to recover.
            String(localized: "Herdr rejected the command: \(apiError.message). Update Herdr on this Host to v0.9.0 or later for Muse support, or choose another supported Agent.")
        case let apiError as HerdrAPIError where apiError.isCanonicalModeRefusal:
            // The Transport resends this refusal for its whole shell-readiness
            // wait, so it lands here only once that wait ran out; "10 seconds"
            // mirrors `HeelerSSHTransport.shellReadinessBudget`.
            String(localized: "The Host's shell didn't accept a launch command this long within 10 seconds. On a Mac, Herdr accepts at most 1,024 bytes until the shell's line editor starts, and some shells, such as dash, never start one. Shorten the arguments and try again.")
        case let apiError as HerdrAPIError:
            String(localized: "Herdr rejected the command: \(apiError.message)")
        default:
            ownWords(of: error) ?? String(localized: "Starting the agent failed: \(String(describing: error))")
        }
    }
}

extension StartAgentStore.LaunchOrigin {
    /// Beside `agent`: its Host, Workspace, and the directory a launch there
    /// starts in, which for a derived core Workspace is the Workspace's own.
    @MainActor init(beside agent: ConsoleAgent, in console: ConsoleStore) {
        self.init(
            hostID: agent.hostID, workspaceID: agent.agent.workspaceID,
            cwd: console.launchDirectory(
                ofWorkspace: agent.agent.workspaceID, asked: agent.agent.cwd, on: agent.hostID))
    }
}

extension Result {
    fileprivate var isSuccess: Bool {
        if case .success = self { return true }
        return false
    }
}
