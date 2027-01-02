import CryptoKit
import Foundation

@testable import Heeler

/// A Linux Host, or with `macOS` a Mac, for the Host Helper, without SSH or a
/// shell: an in-memory file tree and a scripted systemd or launchd. It acts on
/// each script's step, as the real scripts do in
/// `scripts/test-host-helper-scripts.py`, and keeps every script's text and every
/// file write, in order, for tests to read.
actor ScriptedHelperHost: HostHelperHost {
    struct File: Equatable, Sendable {
        var contents: Data
        var mode: UInt32
    }

    struct Failure: Error, Equatable {}

    enum PromoteInterruption: Sendable {
        /// The link goes and the Host carries on.
        case linkDrops
        /// The exec is killed with the new files in place and nothing started.
        case killedAfterSwap
    }

    static let home = "/home/me"
    static let helperDirectory = "/home/me/.local/share/kevin/host-helper"
    static let unit = "/home/me/.config/systemd/user/kevin-host-helper.service"
    static let unitLink = "/home/me/.config/systemd/user/default.target.wants/kevin-host-helper.service"
    static let node = "/home/me/.volta/tools/node/22.1.0/bin/node"

    static let macHome = "/Users/me"
    static let macHelperDirectory = "/Users/me/Library/Application Support/kevin/host-helper"
    static let launchAgent = "/Users/me/Library/LaunchAgents/com.samuelreed.kevin.host-helper.plist"
    static let macDomain = "user/501"
    static let macService = "user/501/com.samuelreed.kevin.host-helper"

    /// launchd holds the agent.
    var agentLoaded = false
    /// What the next reads of `launchctl print` answer, as real outputs. Past
    /// these, a loaded agent reads as running under `agentPid`.
    var launchctlPrints: [String] = []
    var agentPid = 1116
    /// `bootstrap` answers this, as launchd does for a copy another domain holds.
    var bootstrapRefusal: (status: Int32, message: String)?
    /// `bootout` answers this, whatever launchd holds.
    var bootoutRefusal: (status: Int32, message: String)?
    /// Runs once, right after a `bootout` that stopped the agent, as another
    /// connection reading the Helper at that moment would.
    var afterBootout: (@Sendable () async -> Void)?
    /// The Helper a `promote` starts dies each time it runs. The one it replaced
    /// does not.
    var newHelperDies = false
    /// Runs once, between a `promote`'s new files going in place and their start.
    var duringPromote: (@Sendable () async -> Void)?
    /// What becomes of the connection, or the exec itself, in the next `promote`.
    var promoteInterruption: PromoteInterruption?
    /// The rollback folder on this Host may be a running `promote`'s.
    var rollbackIsRecent = true
    /// The manifest of the Helper the service last started, which stays as it was
    /// until something starts it again. Nil while the service is stopped.
    private(set) var runningCode: Data?

    var platform = HostPlatform.posix
    var kernel = "Linux"
    var hasSystemd = true
    var node = HostHelperProbe.Node.found(path: ScriptedHelperHost.node)
    var lingerOn = true
    /// Whether anything answers at the user bus.
    var userManagerReachable = true
    var activeState = "inactive"
    var result = "success"
    var restarts = 0
    /// What `systemctl` prints when told to act and refusing it.
    var systemctlFailure: String?
    /// Refuses `enable-linger` with this message.
    var lingerRefusal: String?
    /// Corrupts this file of an upload as it lands, as a bad link might.
    var corruptUploadNamed: String?
    var failUploadsNamed: String?
    /// A Helper that has looked at its push key and found it ready, as one that is
    /// running reports it, unless a test seeds `apns-status.json` itself.
    var reportsApnsReady = true
    /// How far the Host's clock runs from this process's, in seconds.
    var macClockOffset = 0
    /// What a failed upload throws.
    var uploadError: any Error = Failure()
    /// The folder `mkdir` refuses, and what it says, as when a file has its name.
    var folderRefusal: (folder: String, message: String)?
    /// A Host with neither `sha256sum` nor `shasum`.
    var hashToolMissing = false
    /// The Helper folder is a link, or the same folder as stock Heeler's.
    var helperDirectoryShared = false
    /// `installed.json` is there and the probe cannot read it.
    var recordUnreadable = false
    /// What an install writes reads as written within the quiet minutes, as
    /// another install's still running would.
    var installWritesAreRecent = false
    /// The write of the file of this name leaves its temporary file and the link
    /// goes, as a dropped SSH forward did mid-upload (hc-lab, 2026-11-03). Every
    /// step, read and write then fails until `restoreLink()`.
    var dropsLinkAtUploadNamed: String?
    private(set) var linkDown = false
    static let droppedLink = TransportError.sshUnreachable(detail: "The SSH connection is no longer reusable.")
    /// Fails the Node.js run that finds the extension folders, with this message.
    var extensionFoldersFailure: String?
    /// Paths that are links on the Host and no regular file, as someone planting
    /// one in a staging folder would leave them.
    var linkPaths: Set<String> = []
    /// What the install sent inside a script, and what it had the Host copy from
    /// the Helper in place, as paths under the Helper's root, since the last
    /// `clearLog()`.
    private(set) var sentInline: [String] = []
    private(set) var copiedLocally: [String] = []
    /// A scan of staging that failed, as a folder it could not read would.
    var stagingScanFails = false

    /// The Node.js the service names has gone. Setting the service up again with
    /// the Host's current Node.js clears it.
    var serviceNodeGone = false
    /// The Node.js a session's record names has gone, which only the Helper's next
    /// connection to that session's core rewrites. Meanwhile the service's own
    /// Node.js, unless ``serviceNodeGone``, runs the query.
    var recordNodeGone = false

    /// What the Helper's Usage query prints, per session or tmux socket.
    private var usageAnswers: [String: Data] = [:]
    private var tmuxUsageAnswers: [String: Data] = [:]
    private var customHome: String?

    private(set) var files: [String: File] = [:]
    private(set) var folders: [String: UInt32] = [:]
    /// Every step, in order.
    private(set) var steps: [HostHelperScript.Step] = []
    /// Every script's text, in order.
    private(set) var scripts: [String] = []
    /// Every file write, in order, with what directory it kept private.
    private(set) var writes: [(path: String, privateDirectory: String?)] = []
    private(set) var reads: [String] = []
    /// Steps and writes as one list, for order checks.
    private(set) var journal: [String] = []

    init() {
        for folder in ["/home", Self.home] { folders[folder] = 0o755 }
    }

    init(home: String, kernel: String) {
        customHome = home
        self.kernel = kernel
        if kernel == "Darwin" {
            node = .found(path: "/opt/homebrew/bin/node")
        }
        let initialFolder = kernel == "Darwin" ? "\(home)/Library/Application Support" : home
        var current = ""
        for component in initialFolder.split(separator: "/") {
            current += "/\(component)"
            folders[current] = 0o755
        }
    }

    /// A Mac with Application Support and no LaunchAgents folder yet.
    static func macOS() async -> ScriptedHelperHost {
        let host = ScriptedHelperHost()
        await host.becomeMac()
        return host
    }

    private func becomeMac() {
        kernel = "Darwin"
        node = .found(path: "/opt/homebrew/bin/node")
        folders = [:]
        seedFolder("\(Self.macHome)/Library/Application Support")
    }

    private var isMac: Bool { kernel == "Darwin" }
    private var homeDirectory: String { customHome ?? (isMac ? Self.macHome : Self.home) }
    private var helperDirectory: String {
        isMac
            ? "\(homeDirectory)/Library/Application Support/kevin/host-helper"
            : "\(homeDirectory)/.local/share/kevin/host-helper"
    }
    private var unitPath: String { "\(homeDirectory)/.config/systemd/user/kevin-host-helper.service" }
    private var unitLinkPath: String {
        "\(homeDirectory)/.config/systemd/user/default.target.wants/kevin-host-helper.service"
    }
    private var launchAgentPath: String { "\(homeDirectory)/Library/LaunchAgents/com.samuelreed.kevin.host-helper.plist" }

    func configure(_ change: @Sendable (isolated ScriptedHelperHost) -> Void) {
        change(self)
    }

    func clearLog() {
        steps = []
        scripts = []
        writes = []
        reads = []
        journal = []
        sentInline = []
        copiedLocally = []
    }

    func removeFile(_ path: String) {
        files[path] = nil
    }

    /// The folder and everything in it, as someone deleting it by hand.
    func removeFolder(_ path: String) {
        removeTree(path)
    }

    /// A new connection, once the Host can be reached again.
    func restoreLink() {
        linkDown = false
    }

    func seedFolder(_ path: String, mode: UInt32 = 0o755) {
        var current = ""
        for component in path.split(separator: "/") {
            current += "/\(component)"
            if folders[current] == nil { folders[current] = mode }
        }
    }

    func seedFile(_ path: String, _ contents: Data, mode: UInt32 = 0o600) {
        seedFolder((path as NSString).deletingLastPathComponent)
        files[path] = File(contents: contents, mode: mode)
    }

    /// The files a Usage read looks for in an installed Helper.
    func installApp(usage: Bool = true) {
        seedFile("\(helperDirectory)/app/main.js", Data())
        if usage { seedFile("\(helperDirectory)/app/usage-query.js", Data()) }
    }

    /// What the Helper has for a session once it has recorded its core.
    func seedUsage(_ report: Data, session: String) {
        seedFile("\(helperDirectory)/sessions/\(session)/runtime-node", Data((Self.node + "\n").utf8))
        usageAnswers[session] = report
    }

    /// What the Helper has for a tmux socket once it has recorded its server.
    func seedTmuxUsage(_ report: Data, socket: String) {
        seedFile("\(helperDirectory)/tmux/\(socket)/runtime-node", Data((Self.node + "\n").utf8))
        tmuxUsageAnswers[socket] = report
    }

    /// Everything under a folder, for tests of what an install left.
    func filePaths() -> Set<String> { Set(files.keys) }

    func hostPlatform() async throws -> HostPlatform { platform }

    // MARK: What a harness edit asks of the same files

    func readHostFile(_ range: RemoteFileRange) -> RemoteFileSlice {
        guard let file = files[range.path]?.contents else { return RemoteFileSlice(data: Data(), length: nil) }
        let start = min(Int(range.offset), file.count)
        return RemoteFileSlice(
            data: file[start..<min(start + range.maxBytes, file.count)], length: UInt64(file.count))
    }

    func replaceHostText(path: String, expected: Data?, contents: Data?) throws {
        guard files[path]?.contents == expected else { throw HostTextFileError.changedSinceRead }
        journal.append("\(contents == nil ? "removeText" : "writeText") \(path)")
        files[path] = contents.map { File(contents: $0, mode: files[path]?.mode ?? 0o600) }
    }

    func createFolder(_ path: String) {
        journal.append("makeFolder \(path)")
        seedFolder(path)
    }

    func removeFolderIfEmpty(_ path: String) {
        journal.append("removeFolder \(path)")
        guard !files.keys.contains(where: { $0.hasPrefix("\(path)/") }) else { return }
        folders[path] = nil
    }

    func readHostHelperFile(at path: String, privateDirectory: String) async throws -> Data? {
        reads.append(path)
        journal.append("read \(path)")
        if linkDown { throw Self.droppedLink }
        guard folders[privateDirectory] != nil else { throw Failure() }
        if files[path] == nil, reportsApnsReady, (path as NSString).lastPathComponent == HostHelperLayout.apnsStatusFileName {
            return Data(#"{"v":1,"apns":"ready","updated_at":\#(Int(Date().timeIntervalSince1970) + macClockOffset)}"#.utf8)
        }
        return files[path]?.contents
    }

    func replaceHostHelperFile(_ contents: Data, at path: String, privateDirectory: String?) async throws {
        writes.append((path, privateDirectory))
        journal.append("write \(path)")
        if linkDown { throw Self.droppedLink }
        var name = (path as NSString).lastPathComponent
        if name.hasSuffix(HostHelperScript.uploadSuffix) { name = String(name.dropLast(HostHelperScript.uploadSuffix.count)) }
        if name == failUploadsNamed { throw uploadError }
        guard folders[(path as NSString).deletingLastPathComponent] != nil else { throw Failure() }
        if name == dropsLinkAtUploadNamed {
            files["\(path)\(HostHelperScript.temporarySuffix)0f1e2d3c"] = File(contents: Data(), mode: 0o600)
            linkDown = true
            throw NotificationRegistrationError.writeFailed(
                detail: "The incomplete temporary file could not be removed safely.")
        }
        if let privateDirectory { folders[privateDirectory] = 0o700 }
        files[path] = File(
            contents: name == corruptUploadNamed ? Data("corrupt".utf8) : contents, mode: 0o600)
    }

    func runHostHelperScript(_ script: HostHelperScript) async throws -> GitExecResult {
        steps.append(script.step)
        scripts.append(script.text)
        journal.append(Self.describe(script.step))
        if linkDown { throw Self.droppedLink }
        var lines: [String] = []
        var status: Int32 = 0
        var stderr = ""
        switch script.step {
        case .probe:
            lines = probeLines()
        case .locate:
            lines = locationLines()
        case .listExtensionFolders(_, _, let home):
            if let extensionFoldersFailure {
                status = 1
                stderr = extensionFoldersFailure
            } else {
                lines = [extensionFoldersLine(home: home)]
            }
        case .makeFolders(let chain, let privateFolder):
            for folder in chain where folders[folder] == nil {
                if let folderRefusal, folderRefusal.folder == folder {
                    status = 1
                    stderr = folderRefusal.message
                    break
                }
                folders[folder] = 0o700
                lines.append("created \(folder)")
            }
            if status == 0 { folders[privateFolder] = 0o700 }
        case .prepareStaging(let directory, let staging, let subfolders, let service):
            guard recover(in: directory, service: service) else {
                lines = [HostHelperScript.busyLine]
                break
            }
            for path in Array(files.keys) + Array(folders.keys) where path.hasPrefix("\(directory)/app.old-") {
                files[path] = nil
                folders[path] = nil
            }
            let wasFresh = folders[staging] == nil && files[staging] == nil && !linkPaths.contains(staging)
            for folder in [staging] + subfolders {
                var current = staging
                folders[staging] = 0o700
                for component in folder.dropFirst(staging.count).split(separator: "/") {
                    current += "/\(component)"
                    folders[current] = 0o700
                }
            }
            if hashToolMissing {
                lines.append("hash-tool-missing")
            } else if wasFresh {
                lines.append(HostHelperScript.stagingFreshLine)
            }
        case .hashTree(let root, let forInstall):
            lines = hashLines(root: root, forInstall: forInstall)
        case .stageFiles(let staging, let app, let items):
            lines = try stage(items, staging: staging, app: app)
        case .removeStaging(let directory):
            for path in Array(files.keys) + Array(folders.keys) where path.hasPrefix("\(directory)/\(HostHelperScript.stagingPrefix)") {
                files[path] = nil
                folders[path] = nil
            }
        case .promote(let staging, let app, let service, let serviceFile):
            let interruption = promoteInterruption
            promoteInterruption = nil
            let answer = await promote(
                staging, to: app, service: service, serviceFile: serviceFile,
                isKilled: interruption == .killedAfterSwap)
            if interruption != nil {
                linkDown = true
                throw Self.droppedLink
            }
            lines = answer.lines
            status = answer.status
            stderr = answer.stderr
        case .systemctl(let arguments):
            if let failure = systemctlFailure, arguments.first != "reset-failed" {
                status = 1
                stderr = failure
            } else {
                applySystemctl(arguments)
            }
        case .launchctl(let arguments):
            let answer = applyLaunchctl(arguments)
            lines = answer.lines
            status = answer.status
            stderr = answer.stderr
        case .launchdHealth:
            let read = printAnswer()
            if read.status == 0 {
                lines = Self.ownFields(ofPrint: read.text)
            } else {
                status = read.status
                stderr = read.text
            }
        case .bootOutAndRemove(let service, let propertyList):
            let answer = applyLaunchctl(["bootout", service])
            lines = answer.lines
            status = answer.status
            stderr = answer.stderr
            if HostHelperLaunchAgent.bootoutDone.contains(status) { files[propertyList] = nil }
        case .enableLinger:
            if let lingerRefusal {
                status = 1
                stderr = lingerRefusal
            } else {
                lingerOn = true
            }
        case .removeFiles(let paths):
            for path in paths { files[path] = nil }
        case .removeEmptyFolders(let paths):
            for path in paths where isEmpty(path) { folders[path] = nil }
        case .removeTree(let path, let keeping):
            removeTree(path, keeping: keeping)
        case .tidyInterruptedInstall(let directory, let record, let quietMinutes, let service):
            let hadRemains = folders["\(directory)/rollback"] != nil
            lines = recover(in: directory, service: service)
                ? (hadRemains ? [HostHelperScript.rolledBackLine] : [])
                    + tidy(directory: directory, record: record, waitsForQuiet: quietMinutes != nil)
                : [HostHelperScript.busyLine]
        case .usageQuery(_, _, _, _, let session, _):
            lines = ["__HEELER_USAGE_BEGIN_\(script.nonce)", usageBody(session: session), "__HEELER_USAGE_END_\(script.nonce):0"]
        case .tmuxUsageQuery(_, _, _, _, let socket, let storedPaths, _):
            lines = [
                "__HEELER_USAGE_BEGIN_\(script.nonce)",
                tmuxUsageBody(socket: socket, storedPaths: storedPaths),
                "__HEELER_USAGE_END_\(script.nonce):0",
            ]
        case .refreshTmuxPaths(let socket, let storedPaths):
            refreshTmuxPaths(socket: socket, storedPaths: storedPaths)
        case .rexUsageQuery(_, _, _, _, let socketPath, _):
            lines = [
                "__HEELER_USAGE_BEGIN_\(script.nonce)",
                rexUsageBody(socketPath: socketPath),
                "__HEELER_USAGE_END_\(script.nonce):0",
            ]
        case .refreshRexSocket(let socketPath):
            refreshRexSocket(socketPath: socketPath)
        }
        if let afterBootout, isStoppedByBootout(script.step) {
            self.afterBootout = nil
            await afterBootout()
        }
        let framed = (["\(script.nonce) begin"] + lines + ["\(script.nonce) end"]).joined(separator: "\n") + "\n"
        return GitExecResult(stdout: Data(framed.utf8), stderr: Data(stderr.utf8), exitStatus: status)
    }

    /// As the real script does: it stops, swaps, starts and waits, and puts back what
    /// was there when any of that fails.
    private func promote(
        _ staging: String, to app: String, service: HostHelperScript.Service, serviceFile: String, isKilled: Bool
    ) async -> (lines: [String], status: Int32, stderr: String) {
        let directory = (app as NSString).deletingLastPathComponent
        let rollback = "\(directory)/rollback"
        guard folders[rollback] == nil, folders[staging] != nil else { return (["at stop"], 1, "") }
        folders[rollback] = 0o700
        let replaces = folders[app] != nil
        if replaces { files["\(rollback)/service"] = files[service.file] }
        if let refusal = stop(service) {
            removeTree(rollback)
            return (["at stop"], refusal.status, refusal.message)
        }
        if replaces { move(app, to: "\(rollback)/app") }
        move(staging, to: app)
        journal.append("write \(service.file)")
        files[service.file] = File(contents: Data(serviceFile.utf8), mode: 0o600)
        if let duringPromote {
            self.duringPromote = nil
            await duringPromote()
        }
        if isKilled { return ([], 0, "") }
        let refusal = start(service)
        if refusal != nil || (replaces && newHelperDies) {
            let phase = refusal == nil ? "at health" : "at start"
            var end: [String] = []
            if replaces {
                end = [undo(in: directory, service: service) ? "rolled-back" : "rollback-failed"]
            } else {
                removeTree(rollback)
            }
            return ([phase] + end, refusal?.status ?? 1, refusal?.message ?? "")
        }
        removeTree(rollback)
        for path in Array(files.keys) + Array(folders.keys)
            where path.hasPrefix("\(directory)/\(HostHelperScript.stagingPrefix)")
        {
            files[path] = nil
            folders[path] = nil
        }
        return (["at health"], 0, "")
    }

    /// Whether no `promote`'s remains are left, once any that can be are taken back.
    private func recover(in directory: String, service: HostHelperScript.Service) -> Bool {
        guard folders["\(directory)/rollback"] != nil else { return true }
        guard !rollbackIsRecent else { return false }
        _ = undo(in: directory, service: service)
        return folders["\(directory)/rollback"] == nil
    }

    private func undo(in directory: String, service: HostHelperScript.Service) -> Bool {
        let rollback = "\(directory)/rollback"
        guard stop(service) == nil else { return false }
        if folders["\(rollback)/app"] != nil {
            removeTree("\(directory)/app")
            move("\(rollback)/app", to: "\(directory)/app")
        }
        if let kept = files["\(rollback)/service"] { files[service.file] = kept }
        let refusal = folders["\(directory)/app"] == nil ? nil : start(service)
        removeTree(rollback)
        return refusal == nil
    }

    private func stop(_ service: HostHelperScript.Service) -> (status: Int32, message: String)? {
        switch service {
        case .systemd(let unit):
            guard files[unit] != nil else { return nil }
            return systemctl(["stop", HostHelperScript.unitName])
        case .launchd(let uid, _):
            let arguments = ["bootout", HostHelperLaunchAgent.service(uid: uid)]
            journal.append("launchctl \(arguments.joined(separator: " "))")
            let answer = applyLaunchctl(arguments)
            return agentLoaded && answer.status != 0 ? (answer.status, answer.stderr) : nil
        }
    }

    private func start(_ service: HostHelperScript.Service) -> (status: Int32, message: String)? {
        switch service {
        case .systemd:
            let name = HostHelperScript.unitName
            for arguments in [["daemon-reload"], ["reset-failed", name], ["enable", name], ["restart", name]] {
                if let refusal = systemctl(arguments) { return refusal }
            }
            return nil
        case .launchd(let uid, let propertyList):
            let arguments = ["bootstrap", HostHelperLaunchAgent.domain(uid: uid), propertyList]
            journal.append("launchctl \(arguments.joined(separator: " "))")
            let answer = applyLaunchctl(arguments)
            return answer.status == 0 ? nil : (answer.status, answer.stderr)
        }
    }

    private func systemctl(_ arguments: [String]) -> (status: Int32, message: String)? {
        journal.append("systemctl \(arguments.joined(separator: " "))")
        if let systemctlFailure, arguments.first != "reset-failed" { return (1, systemctlFailure) }
        applySystemctl(arguments)
        return nil
    }

    private func isStoppedByBootout(_ step: HostHelperScript.Step) -> Bool {
        switch step {
        case .launchctl(let arguments): arguments.first == "bootout" && !agentLoaded
        case .bootOutAndRemove: !agentLoaded
        default: false
        }
    }

    /// Acts as the Usage script does: it checks the Helper's files, makes the
    /// session's folder, and has no report without the record's Node.js path.
    private func usageBody(session: String) -> String {
        let directory = helperDirectory
        guard files["\(directory)/app/main.js"] != nil else { return "helper-absent" }
        guard files["\(directory)/app/usage-query.js"] != nil else { return "helper-outdated" }
        folders["\(directory)/sessions"] = 0o700
        folders["\(directory)/sessions/\(session)"] = 0o700
        let missing = #"{"version":1,"runtime":"missing"}"#
        if recordNodeGone, files["\(directory)/sessions/\(session)/runtime-node"] != nil, serviceNodeGone {
            return "helper-node-gone"
        }
        guard files["\(directory)/sessions/\(session)/runtime-node"] != nil, let report = usageAnswers[session]
        else { return missing }
        return String(decoding: report, as: UTF8.self)
    }

    private func tmuxUsageBody(socket: String, storedPaths: String?) -> String {
        let directory = helperDirectory
        guard files["\(directory)/app/main.js"] != nil else { return "helper-absent" }
        guard files["\(directory)/app/usage-query.js"] != nil else { return "helper-outdated" }
        if let storedPaths, !storedPaths.isEmpty {
            storeTmuxPaths(storedPaths, socket: socket)
        }
        let missing = #"{"version":1,"runtime":"missing"}"#
        if recordNodeGone, files["\(directory)/tmux/\(socket)/runtime-node"] != nil {
            return serviceNodeGone ? "helper-node-gone" : missing
        }
        guard files["\(directory)/tmux/\(socket)/runtime-node"] != nil, let report = tmuxUsageAnswers[socket]
        else { return missing }
        return String(decoding: report, as: UTF8.self)
    }

    private func refreshTmuxPaths(socket: String, storedPaths: String) {
        let directory = helperDirectory
        let pathsFile = "\(directory)/tmux/\(socket)/paths.json"
        guard files["\(directory)/app/main.js"] != nil || files[pathsFile] != nil else { return }
        storeTmuxPaths(storedPaths, socket: socket)
    }

    private func storeTmuxPaths(_ storedPaths: String, socket: String) {
        let directory = helperDirectory
        folders[directory] = 0o700
        folders["\(directory)/tmux"] = 0o700
        folders["\(directory)/tmux/\(socket)"] = 0o700
        let normalized = storedPaths.trimmingCharacters(in: .newlines) + "\n"
        files["\(directory)/tmux/\(socket)/paths.json"] = File(contents: Data(normalized.utf8), mode: 0o600)
    }

    private func rexUsageBody(socketPath: String?) -> String {
        let directory = helperDirectory
        guard files["\(directory)/app/main.js"] != nil else { return "helper-absent" }
        guard files["\(directory)/app/usage-query.js"] != nil,
            files["\(directory)/app/rex/follower.js"] != nil
        else { return "helper-outdated" }
        folders[directory] = 0o700
        folders["\(directory)/rex"] = 0o700
        if let socketPath, !socketPath.isEmpty {
            storeRexSocket(socketPath)
        }
        let missing = #"{"version":1,"runtime":"missing"}"#
        if recordNodeGone, files["\(directory)/rex/runtime-node"] != nil {
            return serviceNodeGone ? "helper-node-gone" : missing
        }
        guard files["\(directory)/rex/runtime-node"] != nil, let report = usageAnswers["rex"]
        else { return missing }
        return String(decoding: report, as: UTF8.self)
    }

    private func refreshRexSocket(socketPath: String) {
        let directory = helperDirectory
        guard files["\(directory)/app/main.js"] != nil else { return }
        storeRexSocket(socketPath)
    }

    private func storeRexSocket(_ socketPath: String) {
        guard let socket = RexSocket(path: socketPath),
            let contents = HostHelperScript.storedRexSocket(socket)
        else { return }
        let directory = helperDirectory
        folders[directory] = 0o700
        folders["\(directory)/rex"] = 0o700
        files["\(directory)/rex/socket.json"] = File(contents: contents, mode: 0o600)
    }

    /// As the real script does, but with no clock: `installWritesAreRecent` stands
    /// for anything of an install written within the quiet minutes.
    private func tidy(directory: String, record: HostHelperScript.RecordedPaths?, waitsForQuiet: Bool) -> [String] {
        guard folders[directory] != nil else { return [] }
        if waitsForQuiet, installWritesAreRecent { return [HostHelperScript.busyLine] }
        let isLeftover = { (path: String) in
            Self.isLeftover(path, in: directory)
                || (record?.files ?? []).contains { path.hasPrefix($0 + HostHelperScript.temporarySuffix) }
        }
        for path in Array(files.keys) where isLeftover(path) { files[path] = nil }
        for path in Array(folders.keys) where isLeftover(path) { folders[path] = nil }
        let recordPath = "\(directory)/\(HostHelperScript.recordFileName)"
        let tmuxFolder = "\(directory)/tmux"
        guard let record, files[recordPath] != nil, folders["\(directory)/app"] == nil,
            !record.files.contains(where: { files[$0] != nil }),
            !(Array(files.keys) + Array(folders.keys)).contains(where: {
                $0.hasPrefix(directory + "/") && $0 != recordPath && $0 != tmuxFolder && !$0.hasPrefix(tmuxFolder + "/")
                    && !Self.isResumableStaging($0, in: directory)
            })
        else { return [] }
        files[recordPath] = nil
        for folder in record.folders where isEmpty(folder) { folders[folder] = nil }
        return [HostHelperScript.recordRemovedLine]
    }

    private static func leftoverPrefixes(in directory: String) -> [String] {
        [
            "\(directory)/app.old-",
            "\(directory)/\(HostHelperScript.recordFileName)\(HostHelperScript.temporarySuffix)",
        ]
    }

    /// What an install stopped partway leaves that nothing will resume: a
    /// previous `app`, a record's temporary file, or a staging folder not named
    /// by a manifest's hash, as an earlier app version named it.
    private static func isLeftover(_ path: String, in directory: String) -> Bool {
        leftoverPrefixes(in: directory).contains { path.hasPrefix($0) }
            || (path.hasPrefix("\(directory)/\(HostHelperScript.stagingPrefix)")
                && !isResumableStaging(path, in: directory))
    }

    /// Whether the folder under `directory` that `path` is, or is in, is named
    /// `staging-` and the 64 hex digits of a manifest's hash.
    static func isResumableStaging(_ path: String, in directory: String) -> Bool {
        guard path.hasPrefix("\(directory)/") else { return false }
        let name = path.dropFirst(directory.count + 1).split(separator: "/").first.map(String.init) ?? ""
        guard name.hasPrefix(HostHelperScript.stagingPrefix) else { return false }
        let hex = name.dropFirst(HostHelperScript.stagingPrefix.count)
        return hex.count == 64 && hex.allSatisfy { $0.isHexDigit && !$0.isUppercase }
    }

    private func isEmpty(_ folder: String) -> Bool {
        !(files.keys.contains { $0.hasPrefix(folder + "/") } || folders.keys.contains { $0.hasPrefix(folder + "/") })
    }

    private func removeTree(_ path: String, keeping: [String] = []) {
        if keeping.isEmpty {
            for key in Array(files.keys) where key == path || key.hasPrefix(path + "/") { files[key] = nil }
            for key in Array(folders.keys) where key == path || key.hasPrefix(path + "/") { folders[key] = nil }
            return
        }
        let kept = keeping.map { "\(path)/\($0)" }
        let isKept = { (key: String) in kept.contains { key == $0 || key.hasPrefix($0 + "/") } }
        for key in Array(files.keys) where (key == path || key.hasPrefix(path + "/")) && !isKept(key) {
            files[key] = nil
        }
        for key in Array(folders.keys) where key.hasPrefix(path + "/") && !isKept(key) {
            folders[key] = nil
        }
        if isEmpty(path) { folders[path] = nil }
    }

    private func move(_ source: String, to target: String) {
        for (key, value) in files where key.hasPrefix(source + "/") {
            files[key] = nil
            files[target + key.dropFirst(source.count)] = value
        }
        for (key, value) in folders where key == source || key.hasPrefix(source + "/") {
            folders[key] = nil
            folders[target + key.dropFirst(source.count)] = value
        }
    }

    private func applySystemctl(_ arguments: [String]) {
        switch arguments.first {
        case "enable":
            files[unitLinkPath] = File(contents: Data(), mode: 0o777)
        case "disable":
            files[unitLinkPath] = nil
            if arguments.contains("--now") {
                activeState = "inactive"
                runningCode = nil
            }
        case "stop":
            activeState = "inactive"
            runningCode = nil
        case "restart":
            activeState = "active"
            result = "success"
            runningCode = files["\(helperDirectory)/app/manifest.json"]?.contents
            serviceNodeGone = false
        default:
            break
        }
    }

    /// launchd's answers, by the spike's records (`docs/agents/herdr-compatibility.md`).
    private func applyLaunchctl(_ arguments: [String]) -> (lines: [String], status: Int32, stderr: String) {
        switch arguments.first {
        case "bootstrap":
            if let bootstrapRefusal { return ([], bootstrapRefusal.status, bootstrapRefusal.message) }
            guard arguments.count == 3, arguments[1] == Self.macDomain, let list = files[arguments[2]]?.contents,
                let agent = try? PropertyListSerialization.propertyList(from: list, format: nil) as? [String: Any],
                agent["LimitLoadToSessionType"] as? String == "Background"
            else { return ([], 5, "Bootstrap failed: 5: Input/output error") }
            agentLoaded = true
            runningCode = files["\(helperDirectory)/app/manifest.json"]?.contents
            serviceNodeGone = false
            return ([], 0, "")
        case "bootout":
            if let bootoutRefusal { return ([], bootoutRefusal.status, bootoutRefusal.message) }
            guard agentLoaded, arguments.count == 2, arguments[1] == Self.macService else {
                return ([], 3, "Boot-out failed: 3: No such process")
            }
            agentLoaded = false
            runningCode = nil
            return ([], 0, "")
        default:
            return ([], 64, "Unrecognized subcommand")
        }
    }

    /// The script leaves a nested dictionary's values on the Host.
    private static func ownFields(ofPrint text: String) -> [String] {
        text.components(separatedBy: "\n").filter { !$0.hasPrefix("\t\t") }
    }

    private func printAnswer() -> (text: String, status: Int32) {
        if !launchctlPrints.isEmpty { return (launchctlPrints.removeFirst(), 0) }
        guard agentLoaded else {
            return ("Bad request.\nCould not find service", HostHelperHealth.launchctlNotLoadedStatus)
        }
        return ("\(Self.macService) = {\n\tstate = running\n\truns = 1\n\tpid = \(agentPid)\n\tlast exit code = (never exited)\n}", 0)
    }

    /// What `extensions/extension-folders.js` prints, whose own tests are Node's.
    private func extensionFoldersLine(home: String) -> String {
        let profiles = "\(home)/.omp/profiles"
        let names = folders.keys
            .filter { ($0 as NSString).deletingLastPathComponent == profiles }
            .map { ($0 as NSString).lastPathComponent }
            // The script's own filter: `default` is the folder outside profiles.
            .filter { name in
                name.wholeMatch(of: #/[a-z0-9][a-z0-9._-]{0,63}/#) != nil && !name.hasSuffix(".")
                    && name != "default"
            }
            .sorted()
        let paths = ["\(home)/.pi/agent/extensions", "\(home)/.omp/agent/extensions"]
            + names.map { "\(profiles)/\($0)/agent/extensions" }
        let entries = paths.map { path in
            let installed = files["\(path)/\(HostHelperScript.extensionFileName)"] != nil
            return "{\"path\":\"\(path)\",\"installed\":\(installed)}"
        }
        return "{\"folders\":[\(entries.joined(separator: ","))]}"
    }

    private func locationLines() -> [String] {
        let data = isMac ? "Library/Application Support" : ".local/share"
        return [
            "home \(homeDirectory)", "data \(homeDirectory)/\(data)", "config \(homeDirectory)/.config",
            "clock \(Int(Date().timeIntervalSince1970) + macClockOffset)",
        ]
    }

    private func hashLines(root: String, forInstall: Bool = false) -> [String] {
        if hashToolMissing { return ["hash-tool-missing"] }
        let foreign = forInstall
            ? linkPaths.filter { $0.hasPrefix(root + "/") }.sorted().map { "foreign \($0.dropFirst(root.count + 1))" } : []
        let hashes = files.keys.filter {
            $0.hasPrefix(root + "/") && !linkPaths.contains($0) && (forInstall || $0 != "\(root)/manifest.json")
        }.sorted().compactMap { path -> String? in
            guard let file = files[path] else { return nil }
            return "hash \(Self.sha256(file.contents)) \(path.dropFirst(root.count + 1))"
        }
        let ends = forInstall ? Array(repeating: "scan-end \(stagingScanFails ? 1 : 0)", count: HostHelperScript.stagingScanCount) : []
        return foreign + hashes + ends
    }

    /// As `stageFiles` does on the Host: each file is hashed where it lands and
    /// renamed into place only when it matches. The shell reads a whole script
    /// before it runs any of it, so a script that fails or whose link drops
    /// stages nothing: files land together or not at all. A file named in
    /// `corruptUploadNamed` arrives wrong, one in `failUploadsNamed` fails the
    /// script, and one in `dropsLinkAtUploadNamed` takes the link down.
    private func stage(_ items: [HostHelperScript.StagedFile], staging: String, app: String) throws -> [String] {
        if hashToolMissing { return ["hash-tool-missing"] }
        var lines: [String] = []
        var landed: [String: File] = [:]
        var sent: [String] = []
        var copied: [String] = []
        for item in items {
            let target = "\(staging)/\(item.path)"
            let name = (item.path as NSString).lastPathComponent
            var contents: Data?
            switch item.source {
            case .installed:
                contents = linkPaths.contains("\(app)/\(item.path)") ? nil : files["\(app)/\(item.path)"]?.contents
                if contents != nil { copied.append(item.path) }
            case .uploaded:
                let upload = "\(target)\(HostHelperScript.uploadSuffix)"
                contents = linkPaths.contains(upload) ? nil : files[upload]?.contents
                files[upload] = nil
            case .inline(let data):
                if name == failUploadsNamed { throw uploadError }
                if name == dropsLinkAtUploadNamed {
                    linkDown = true
                    throw NotificationRegistrationError.writeFailed(
                        detail: "The incomplete temporary file could not be removed safely.")
                }
                sent.append(item.path)
                contents = name == corruptUploadNamed ? Data("corrupt".utf8) : data
            }
            guard let contents, Self.sha256(contents) == item.sha256 else {
                lines.append("mismatch \(item.path)")
                continue
            }
            guard folders[(target as NSString).deletingLastPathComponent] != nil else { throw Failure() }
            landed[target] = File(contents: contents, mode: 0o600)
            lines.append("staged \(item.path)")
        }
        for (path, file) in landed { files[path] = file }
        sentInline += sent
        copiedLocally += copied
        return lines
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func probeLines() -> [String] {
        var lines = ["kernel \(kernel)", "user me"] + locationLines()
        switch node {
        case .found(let path): lines.append("node \(path)")
        case .tooOld(let version): lines.append("node-old \(version)")
        case .missing: lines.append("node-missing")
        }
        if isMac {
            lines.append("uid 501")
            if files[launchAgentPath] != nil { lines.append("launch-agent-file") }
            let read = printAnswer()
            lines.append("launchd-exit \(read.status)")
            lines += Self.ownFields(ofPrint: read.text).map { "launchd \($0)" }
        } else if !hasSystemd {
            lines += ["linger \(lingerOn ? "yes" : "no")", "no-systemd"]
        } else if !userManagerReachable {
            lines += ["linger \(lingerOn ? "yes" : "no")", "unit-unreachable"]
        } else {
            let loaded = files[unitPath] != nil
            lines += [
                "linger \(lingerOn ? "yes" : "no")",
                "unit LoadState=\(loaded ? "loaded" : "not-found")", "unit ActiveState=\(activeState)",
                "unit Result=\(result)", "unit NRestarts=\(restarts)",
            ]
        }
        if serviceNodeGone { lines.append("helper-node-gone") }
        let directory = helperDirectory
        if helperDirectoryShared { lines.append("helper-directory-shared") }
        if let record = files["\(directory)/installed.json"] {
            lines.append("record \(recordUnreadable ? "" : Self.hex(record.contents))")
        }
        let holdsRollback = folders["\(directory)/rollback"] != nil
        if holdsRollback, rollbackIsRecent { lines.append(HostHelperScript.updateFinishingLine) }
        if holdsRollback
            || (Array(files.keys) + Array(folders.keys)).contains(where: { Self.isLeftover($0, in: directory) })
        {
            lines.append(HostHelperScript.leftoverLine)
        }
        let app = "\(directory)/app"
        if folders[app] != nil {
            lines.append("app-present")
            if let manifest = files["\(app)/manifest.json"] { lines.append("manifest \(Self.hex(manifest.contents))") }
            lines += hashLines(root: app)
        }
        return lines
    }

    private static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    private static func describe(_ step: HostHelperScript.Step) -> String {
        switch step {
        case .probe: "probe"
        case .locate: "locate"
        case .listExtensionFolders: "listExtensionFolders"
        case .makeFolders: "makeFolders"
        case .prepareStaging: "prepareStaging"
        case .hashTree: "hashTree"
        case .stageFiles: "stageFiles"
        case .removeStaging: "removeStaging"
        case .promote: "promote"
        case .systemctl(let arguments): "systemctl \(arguments.joined(separator: " "))"
        case .launchctl(let arguments): "launchctl \(arguments.joined(separator: " "))"
        case .launchdHealth(let service): "launchctl print \(service)"
        case .bootOutAndRemove(let service, _): "launchctl bootout \(service)"
        case .enableLinger: "enableLinger"
        case .removeFiles(let paths): "removeFiles \(paths.joined(separator: " "))"
        case .removeEmptyFolders(let paths): "removeEmptyFolders \(paths.joined(separator: " "))"
        case .removeTree(let path, _): "removeTree \(path)"
        case .tidyInterruptedInstall(_, _, let quietMinutes, _): quietMinutes == nil ? "tidy" : "tidy when quiet"
        case .usageQuery(_, _, _, _, let session, _): "usageQuery \(session)"
        case .tmuxUsageQuery(_, _, _, _, let socket, _, _): "tmuxUsageQuery \(socket)"
        case .refreshTmuxPaths(let socket, _): "refreshTmuxPaths \(socket)"
        case .rexUsageQuery: "rexUsageQuery"
        case .refreshRexSocket: "refreshRexSocket"
        }
    }
}

/// A small Helper for install tests, with real hashes in its manifest.
enum HostHelperFixture {
    /// The staging folder an install of `bundle` uses, named by its manifest.
    static func staging(_ bundle: HostHelperBundle, directory: String = ScriptedHelperHost.helperDirectory) -> String {
        "\(directory)/\(HostHelperScript.stagingPrefix)\(ScriptedHelperHost.sha256(bundle.manifestData))"
    }

    static func bundle(
        version: String = "\(HostHelperCompatibility.bundled)", extraFiles: [String: Data] = [:]
    ) -> HostHelperBundle {
        let files = extraFiles.merging([
            "main.js": Data("console.log('main')\n".utf8),
            "package.json": Data("{\"type\":\"module\"}\n".utf8),
            HostHelperScript.extensionPath: Data("export default function () {}\n".utf8),
            HostHelperScript.extensionFoldersPath: Data("console.log('{}')\n".utf8),
            "shared/delivery/push.js": Data("export const push = 1;\n".utf8),
            "version.json": Data("{\"version\":\"\(version)\"}\n".utf8),
        ]) { $1 }
        let manifest = HostHelperManifest(
            version: version,
            files: files.keys.sorted().map { path in
                HostHelperManifest.File(
                    path: path,
                    sha256: SHA256.hash(data: files[path] ?? Data()).map { String(format: "%02x", $0) }.joined())
            })
        return HostHelperBundle(
            manifest: manifest, manifestData: (try? JSONEncoder().encode(manifest)) ?? Data(), files: files)
    }
}
