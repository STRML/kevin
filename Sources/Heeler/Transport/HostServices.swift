import Foundation

/// The read-only SSH operations behind Skills and Changes.
protocol HostProjectReading: Sendable {
    /// Lists the skills / custom slash commands installed for a kind on this
    /// Host: global sources under the remote home plus project sources under
    /// the query's project root, per `SkillSourceCatalog`. Kinds without a
    /// catalog entry return empty. Reads the filesystem over exec, so
    /// alternative transports without a Host process environment report
    /// nothing by default.
    func listSkills(_ query: SkillListQuery) async throws -> [AgentSkill]

    /// Reads one skill document in full (capped) for the on-demand content
    /// view; `path` is what the skills probe reported. Same transport caveat
    /// as `listSkills`.
    func readSkillFile(atPath path: String) async throws -> String

    /// Lists the files inside one untracked directory: one git script over
    /// one exec, using the top level from the latest Changes read. Entries
    /// carry no line counts. Git-level outcomes throw `ChangesReadError`; a
    /// git read past its deadline throws `TransportError.gitTimedOut`.
    /// Transports that cannot run git on a Host throw
    /// `ChangesReadError.unavailable` by default.
    func listUntrackedDirectory(
        _ request: UntrackedDirectoryRequest
    ) async throws -> UntrackedDirectoryListing

    /// Reads the Changes of the Checkout containing `request.directory`:
    /// one git script over one exec, resolved and parsed by `GitProbe`.
    /// Git-level outcomes throw `ChangesReadError`; a git read past its
    /// deadline throws `TransportError.gitTimedOut`. Transports that cannot
    /// run git on a Host throw `ChangesReadError.unavailable` by default.
    func readChanges(_ request: ChangesReadRequest) async throws -> CheckoutChangesRead

    /// Reads one file's patch in its resolved Checkout, including both paths
    /// for a rename and an empty-file comparison for an untracked file.
    /// Transports without Host git throw `ChangesReadError.unavailable`.
    func readFilePatch(_ request: FilePatchRequest) async throws -> FilePatch
}

/// The Git and home-directory operations used to create and inspect linked checkouts.
protocol HostWorktreeAccess: Sendable {
    /// The Host's home directory as its SSH account sees it, for Chat to
    /// find transcripts under. A probe past its deadline throws
    /// `.hostFileTimedOut`, like the file operations.
    func hostHomeDirectory() async throws -> String

    /// The Checkout of each directory, in one git script over one exec. Asks
    /// about at most `GitProbe.checkoutRootsPerCall` of them, the first ones; a
    /// directory it asked about and that is in no checkout has no entry. Only a
    /// herdr-core projection and Worktree ask, a projection through
    /// `HerdrCoreTransport.checkouts`, which picks the read for the Host's platform.
    /// A caller goes through the Host's `GitExecGate`, as Changes does.
    func checkouts(for directories: [String]) async throws -> [String: HostCheckout]

    /// One git command in one exec, the same way. A refusal comes back as its
    /// status. A mutation past its deadline throws `TransportError.gitTimedOut`
    /// and is not sent again. The Worktree service runs this on the selected Host.
    func runGitCommand(_ command: GitCommand) async throws -> GitCommandResult
}

protocol HarnessConfigFileAccess: Sendable {
    func readHostFileRange(_ range: RemoteFileRange) async throws -> RemoteFileSlice
    func replaceHostTextFile(path: String, expected: Data?, contents: Data?) async throws
    func createHostFolder(path: String) async throws
    func removeEmptyHostFolder(path: String) async throws
}

/// The exec and SFTP services a Host offers whichever Server Kind it runs.
/// `Transport` refines this for Herdr TUI; herdr-core code depends on it
/// without going through `Transport` (ADR 0032). Its gh runs are
/// `GitHubHostCLI`'s (ADR 0065).
protocol HostServices: HarnessConfigFileAccess, OpenCodeReading, HostProjectReading, HostWorktreeAccess, GitHubHostCLI, DroidChatHookHost, DroidForegroundReading, DevinChatReading, AmpChatHost {
    /// Appends UTF-8 NDJSON log bytes to `~/.kevin/logs/<relativePath>`, creating
    /// the folder if missing. POSIX SSH transports perform an atomic `O_APPEND`
    /// in a single exec; transports without shell exec fall back to read+replace.
    func appendHostLog(relativePath: String, contents: Data) async throws
    nonisolated func swarmRoomsClient() -> SwarmRoomsClient?

    /// The swarm CLI's board in a PTY of its own on this Host (`SwarmBoardCommand`),
    /// whichever Server Kind it runs. A request's target is `.swarmBoard`.
    func attachSwarmBoard(_ request: TerminalAttachRequest) async throws -> TerminalAttachSession

    /// Stages one normalized app-owned image in private Host temporary
    /// storage. Concrete transports own destination selection, restrictive
    /// permissions, partial-file handling, and atomic completion (ADR 0006).
    func stageImage(
        _ image: PreparedImage,
        progress: @escaping @Sendable (AttachmentStageProgress) async -> Void
    ) async throws -> StagedImage

    /// Stages one app-owned file in private Host temporary storage. The file
    /// follows the same SFTP, permission, and atomic-completion policy as images.
    func stageFile(
        _ file: PreparedFile,
        progress: @escaping @Sendable (AttachmentStageProgress) async -> Void
    ) async throws -> StagedFile

    /// Lists the models Antigravity CLI offers on this Host (`agy models`),
    /// grouped into families and effort levels for Chat's model menu.
    func listAgyModels() async throws -> [AgyModelCatalog.Choice]

    /// Asks the Host (e.g. `omp models ls`) for the context window of `selector`.
    func modelContextWindow(selector: String) async throws -> Int?

    /// Summarizes an Agent session JSONL file directly on the Host in one shot.
    func summarizeSessionUsage(atPath path: String) async throws -> AgentSessionUsageSummary?

    /// Reads one byte range of a Host file. A file that only ever grows — an
    /// Agent's session transcript — is followed by asking for what has not
    /// been read yet, so a screen can show a running figure without pulling
    /// the whole file on every look.
    func readFileSlice(_ range: RemoteFileRange) async throws -> RemoteFileSlice

    /// Reads one byte range of an Agent transcript for Chat. Unlike
    /// `readFileSlice`, a read past its deadline throws `.hostFileTimedOut`
    /// rather than the link-failure `.timedOut`, so a slow read on a weak link
    /// never redials the Host; a refused read throws `.hostFileUnreadable`.
    func readHostFileRange(_ range: RemoteFileRange) async throws -> RemoteFileSlice

    /// Stats one Host path for Chat, following symlinks. Nil when the path
    /// does not exist. Errors follow `readHostFileRange`.
    func fileStatus(atPath path: String) async throws -> RemoteFileStatus?

    /// Lists the matching entries of one Host directory for Chat. Nil when
    /// the directory does not exist. Errors follow `readHostFileRange`.
    func listFiles(_ request: RemoteFileListingRequest) async throws -> RemoteFileListing?

    /// One absolute Host path's subdirectories, for the remote directory browser.
    func listDirectories(at path: String) async throws -> RemoteDirectoryListing

    /// The Host's operating system family, known once the transport has
    /// resolved the remote environment.
    func hostPlatform() async throws -> HostPlatform

    /// Reads selected process facts, filtering arguments and variables on the Host.
    func readProcesses(_ request: HostProcessReader.Request) async throws -> [String: HostProcessReader.Facts]

    /// Replaces one Host text file only while it still holds `expected`, or while
    /// there is none when `expected` is nil, and otherwise throws
    /// `HostTextFileError.changedSinceRead` with nothing written. A nil `contents`
    /// removes the file. A file keeps its permissions, and a symbolic link stays
    /// one, with its target replaced. Only a harness configuration edit calls this.
    func replaceHostTextFile(path: String, expected: Data?, contents: Data?) async throws

    /// Makes one folder, private to the user, under a parent that exists. A folder
    /// already there stays, and only a harness configuration edit calls this.
    func createHostFolder(path: String) async throws

    /// Removes one folder if it is empty. One that holds anything, or isn't there,
    /// stays as it is with no error, and only a harness configuration edit calls this.
    func removeEmptyHostFolder(path: String) async throws

    /// Atomically installs or updates an executable POSIX script at `path` (mode `0o755`),
    /// creating missing parent directories as needed. Only explicit user-approved setup
    /// actions (such as the `agy-project-flag` wrapper installer) call this.
    func installHostExecutableScript(at path: String, contents: Data) async throws
}

/// Why `replaceHostTextFile` wrote nothing.
enum HostTextFileError: Error, Equatable {
    case changedSinceRead
}

extension HostServices {
    nonisolated func swarmRoomsClient() -> SwarmRoomsClient? { nil }

    func attachSwarmBoard(_ request: TerminalAttachRequest) async throws -> TerminalAttachSession {
        throw TransportError.channelFailed(detail: String(localized: "This Host cannot run the swarm board."))
    }

    /// Non-SSH test doubles and alternative transports can state that SFTP is
    /// unavailable without importing or emulating an SSH library.
    func stageImage(
        _ image: PreparedImage,
        progress: @escaping @Sendable (AttachmentStageProgress) async -> Void
    ) async throws -> StagedImage {
        throw AttachmentStagingError.sftpUnavailable
    }

    func stageFile(
        _ file: PreparedFile,
        progress: @escaping @Sendable (AttachmentStageProgress) async -> Void
    ) async throws -> StagedFile {
        throw AttachmentStagingError.sftpUnavailable
    }

    func listSkills(_ query: SkillListQuery) async throws -> [AgentSkill] {
        []
    }

    func listAgyModels() async throws -> [AgyModelCatalog.Choice] {
        []
    }

    func readSkillFile(atPath path: String) async throws -> String {
        throw TransportError.channelFailed(
            detail: "This transport cannot read skill files.")
    }

    /// Test doubles and alternative transports without Host files can decline
    /// without emulating an SSH library; a follower then shows only what the
    /// Host reports elsewhere.
    func readFileSlice(_ range: RemoteFileRange) async throws -> RemoteFileSlice {
        throw TransportError.channelFailed(
            detail: "This transport cannot read Host files.")
    }

    /// Transports without Host files decline Chat outright, never with a
    /// link-failure error that would make the Host reconnect.
    func readHostFileRange(_ range: RemoteFileRange) async throws -> RemoteFileSlice {
        throw TransportError.hostFeatureUnavailable(feature: String(localized: "Chat"))
    }

    func fileStatus(atPath path: String) async throws -> RemoteFileStatus? {
        throw TransportError.hostFeatureUnavailable(feature: String(localized: "Chat"))
    }

    func listFiles(_ request: RemoteFileListingRequest) async throws -> RemoteFileListing? {
        throw TransportError.hostFeatureUnavailable(feature: String(localized: "Chat"))
    }

    func hostHomeDirectory() async throws -> String {
        throw TransportError.hostFeatureUnavailable(feature: String(localized: "Chat"))
    }

    func listDirectories(at path: String) async throws -> RemoteDirectoryListing {
        throw TransportError.hostFeatureUnavailable(feature: String(localized: "Browsing directories"))
    }

    func hostPlatform() async throws -> HostPlatform { .posix }

    func modelContextWindow(selector: String) async throws -> Int? { nil }

    func summarizeSessionUsage(atPath path: String) async throws -> AgentSessionUsageSummary? { nil }


    func readProcesses(_ request: HostProcessReader.Request) async throws -> [String: HostProcessReader.Facts] {
        throw TransportError.hostFeatureUnavailable(feature: String(localized: "Process facts"))
    }

    /// A transport without Host commands cannot list an untracked directory.
    func listUntrackedDirectory(
        _ request: UntrackedDirectoryRequest
    ) async throws -> UntrackedDirectoryListing {
        throw ChangesReadError.unavailable
    }

    /// A transport without Host commands cannot run git, and says so
    /// rather than reporting an empty Checkout.
    func readChanges(_ request: ChangesReadRequest) async throws -> CheckoutChangesRead {
        throw ChangesReadError.unavailable
    }

    /// A transport without Host commands cannot read a file's patch.
    func readFilePatch(_ request: FilePatchRequest) async throws -> FilePatch {
        throw ChangesReadError.unavailable
    }

    /// A transport without Host commands cannot find a checkout.
    func checkouts(for directories: [String]) async throws -> [String: HostCheckout] {
        throw ChangesReadError.unavailable
    }

    /// A transport without Host commands cannot run git.
    func runGitCommand(_ command: GitCommand) async throws -> GitCommandResult {
        throw ChangesReadError.unavailable
    }

    /// A transport without Host files writes nothing, and says so.
    func replaceHostTextFile(path: String, expected: Data?, contents: Data?) async throws {
        throw TransportError.hostFeatureUnavailable(feature: String(localized: "Editing Host files"))
    }

    func createHostFolder(path: String) async throws {
        throw TransportError.hostFeatureUnavailable(feature: String(localized: "Editing Host files"))
    }

    func removeEmptyHostFolder(path: String) async throws {
        throw TransportError.hostFeatureUnavailable(feature: String(localized: "Editing Host files"))
    }

    func installHostExecutableScript(at path: String, contents: Data) async throws {
        throw TransportError.hostFeatureUnavailable(feature: String(localized: "Editing Host files"))
    }

    func appendHostLog(relativePath: String, contents: Data) async throws {
        guard !relativePath.isEmpty,
            relativePath != ".", relativePath != "..",
            !relativePath.contains("/"), !relativePath.contains("\\"),
            relativePath.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value != 0x7F })
        else {
            throw TransportError.invalidDirectoryPath(path: relativePath)
        }
        let home = try await hostHomeDirectory()
        let root = "\(home)/.kevin"
        let logs = "\(root)/logs"
        try await createHostFolder(path: root)
        try await createHostFolder(path: logs)
        let target = "\(logs)/\(relativePath)"
        let existing: Data?
        if let status = try? await fileStatus(atPath: target), let size = status.size, size > 0 {
            let slice = try await readHostFileRange(
                RemoteFileRange(path: target, offset: 0, maxBytes: min(Int(size), 8 * 1_024 * 1_024)))
            existing = slice.data
        } else {
            existing = nil
        }
        var merged = existing ?? Data()
        merged.append(contents)
        try await replaceHostTextFile(path: target, expected: existing, contents: merged)
    }
}
