import Foundation

/// What the Helper needs of an SSH connection. Real SSH is `HeelerSSHTransport`;
/// tests script the Host.
protocol HostHelperHost: Sendable {
    func hostPlatform() async throws -> HostPlatform

    /// Runs one step's script in one bounded exec.
    func runHostHelperScript(_ script: HostHelperScript) async throws -> GitExecResult

    /// Reads one file of the Helper's over SFTP, keeping it and its private
    /// directory private to the user; nil when the file does not exist.
    func readHostHelperFile(at path: String, privateDirectory: String) async throws -> Data?

    /// Writes one file over SFTP: a 0600 temporary file renamed into place.
    /// With a `privateDirectory`, that directory is made 0700 first; the unit's
    /// folder is not Heeler's to change, so it passes none.
    func replaceHostHelperFile(_ contents: Data, at path: String, privateDirectory: String?) async throws
}

/// An SSH connection that carries Host Helper reads, installs and removals:
/// either a herdr-core Host's or a tmux Host's (ADRs 0033 and 0046).
protocol HostHelperConnection: Sendable {
    nonisolated var hostServices: any HostServices { get }
    nonisolated var hostHelperHost: any HostHelperHost { get }
    func close() async throws
}

/// What an install is going to write, which the install sheet lists. It is the
/// only description of the install: the installer works from it.
struct HostHelperInstallPlan: Sendable, Equatable {
    let layout: HostHelperLayout
    let replacesHelper: Bool
    let nodePath: String
    /// Names launchd's domain on a Mac.
    let uid: String
    /// The tmux Host's stored paths, written into the Helper directory so its
    /// follower and extensions find the server.
    let tmuxPaths: TmuxPaths?
    let rexSocket: RexSocket?

    init(
        reading: HostHelperReading, bundle: HostHelperBundle, tmuxPaths: TmuxPaths? = nil,
        rexSocket: RexSocket? = nil
    ) throws {
        if let shared = reading.sharedDirectoryError { throw shared }
        if case .newer(let version) = reading.integrity {
            throw HostHelperError.newerInstalled(version: version)
        }
        guard reading.unsupportedPlatform == nil, let layout = reading.layout else {
            throw HostHelperError.unsupportedPlatform
        }
        guard let nodePath = reading.nodePath else { throw HostHelperError.nodeMissing }
        guard let extensionFolders = reading.probe?.extensionFolders else {
            throw HostHelperError.extensionFoldersUnreadable
        }
        uid = reading.probe?.uid ?? ""
        if layout.manager == .launchd, uid.isEmpty { throw HostHelperError.unreadableHost }
        home = reading.probe?.locations.home ?? ""
        dataHome = reading.probe?.locations.dataHome ?? ""
        self.layout = layout
        self.nodePath = nodePath
        self.tmuxPaths = tmuxPaths
        self.rexSocket = rexSocket.flatMap { $0.isWindowsPipe ? nil : $0 }
        self.extensionFolders = extensionFolders.map(\.path)
        helperFiles = reading.replacesHelper
            ? (bundle.manifest.files.map(\.path) + [HostHelperScript.manifestFileName]) : []
        replacesHelper = reading.replacesHelper
    }

    private let helperFiles: [String]
    private let extensionFolders: [String]
    private let home: String
    private let dataHome: String

    var tmuxPathsFile: String? {
        guard let tmuxPaths, !dataHome.isEmpty else { return nil }
        return TmuxClaudeCodeHooks.storedPathsFile(dataHome: dataHome, paths: tmuxPaths)
    }

    var rexSocketFile: String? {
        guard let rexSocket, !rexSocket.isWindowsPipe, !dataHome.isEmpty else { return nil }
        return "\(layout.directory)/rex/socket.json"
    }

    var extensionFiles: [String] {
        extensionFolders.map { "\($0)/\(HostHelperScript.extensionFileName)" }
    }

    var outsideFiles: [String] { layout.serviceFiles + extensionFiles }

    var folderChain: [String] {
        var extra: [String] = []
        if let tmuxPathsFile { extra.append((tmuxPathsFile as NSString).deletingLastPathComponent) }
        if let rexSocketFile { extra.append((rexSocketFile as NSString).deletingLastPathComponent) }
        return layout.folderChain(reaching: extensionFolders + extra)
    }

    var files: [String] { locations.flatMap(\.paths).sorted() }

    var locations: [HostHelperFileLocation] {
        let log = layout.manager == .launchd ? [layout.log] : []
        let tmux = tmuxPathsFile.map { [$0] } ?? []
        let rex = rexSocketFile.map { [$0] } ?? []
        let helper = helperFiles.map { "\(layout.app)/\($0)" } + [layout.record] + log + tmux + rex
        let all = [
            HostHelperFileLocation(kind: .helper, paths: helper, home: home),
            HostHelperFileLocation(kind: .service(layout.manager), paths: layout.serviceFiles, home: home),
            HostHelperFileLocation(kind: .extensions, paths: extensionFiles, home: home),
        ]
        return all.filter { !$0.paths.isEmpty }
    }

    var service: HostHelperScript.Service { layout.service(uid: uid) }

    func staging(of bundle: HostHelperBundle) -> String { layout.file(named: bundle.stagingName) }

    /// The staging folder, then those in it.
    func stagingFolders(of bundle: HostHelperBundle) -> [String] {
        let staging = staging(of: bundle)
        return [staging] + bundle.folders.map { "\(staging)/\($0)" }
    }

    /// What `service.file` holds.
    func serviceFileContents() throws -> Data {
        switch layout.manager {
        case .systemd:
            Data(HostHelperUnit.text(nodePath: nodePath, mainPath: layout.main).utf8)
        case .launchd:
            try HostHelperLaunchAgent.propertyList(nodePath: nodePath, mainPath: layout.main, logPath: layout.log)
        }
    }
}

/// Installs, reads and removes the Host Helper on a Linux or macOS Host (ADR
/// 0033). Every step is one script or one SFTP write through `HostHelperHost`.
struct HostHelperInstaller: Sendable {
    let host: any HostHelperHost
    var nonce: @Sendable () -> String = { UUID().uuidString }
    /// Holds the script a read runs to find the extension folders.
    var bundle: @Sendable () throws -> HostHelperBundle = { try HostHelperBundle.load() }
    /// The wait between two reads of a LaunchAgent's health.
    var healthGap: @Sendable () async throws -> Void = { try await Task.sleep(for: HostHelperLaunchAgent.healthGap) }
    /// Maximum raw bytes packed into a single `stageFiles` script before splitting
    /// across resumable batches. Compressed inline batches shrink ~3.7x on the wire.
    var scriptBytes: Int = HostHelperInstaller.defaultScriptBytes

    /// What Host detail and the install sheet show: the Helper's health as far
    /// as this Host can tell, which on a Mac takes reads over ten seconds apart.
    func check() async throws -> HostHelperReading {
        try await confirmingHealth(of: try await readLoadingAgent())
    }

    /// One read, after clearing what an install that stopped partway left and
    /// loading a LaunchAgent that a restart of the Mac left out. A failure to do
    /// either reads back as what it is, and nothing here asks twice. An update that
    /// is finishing on the Host, as one goes on doing once its connection has
    /// dropped, is waited out: its exec ends within 30 seconds.
    func readLoadingAgent() async throws -> HostHelperReading {
        var reading = try await read()
        for _ in 0..<3 where reading.probe?.updateFinishing == true {
            try await healthGap()
            reading = try await read()
        }
        // Read again only for what a read shows: leftovers in the Helper directory,
        // or the record. A record whose files are all still there stays.
        if reading.leftInterruptedInstall, reading.refusal == nil, let layout = reading.layout,
            let said = await tidy(
                layout, record: reading.installRecord, quietMinutes: HostHelperScript.quietMinutesBeforeTidying,
                service: layout.service(uid: reading.probe?.uid ?? "")),
            said.contains(HostHelperScript.rolledBackLine)
                || (!said.contains(HostHelperScript.busyLine)
                    && (reading.probe?.leftovers == true || said.contains(HostHelperScript.recordRemovedLine)))
        {
            reading = try await read()
        }
        guard reading.agentNeedsLoading, let probe = reading.probe, let layout = reading.layout else { return reading }
        _ = try? await run(.launchctl(["bootstrap", HostHelperLaunchAgent.domain(uid: probe.uid), layout.launchAgent]))
        return try await read()
    }

    /// Two reads over ten seconds apart, both `running` with one pid, call a
    /// LaunchAgent running (ADR 0033). A first read caught between two runs says
    /// nothing against the two after it, so a run that has only just begun gets
    /// one more. Anything that dies at start never gets that pair.
    func confirmingHealth(of reading: HostHelperReading) async throws -> HostHelperReading {
        guard reading.awaitsSecondHealthRead, var probe = reading.probe, var health = probe.health else {
            return reading
        }
        var staysRunning = false
        for _ in 0..<2 {
            try await healthGap()
            let later = try await readLaunchdHealth(uid: probe.uid)
            staysRunning = health.isSameRun(as: later)
            health = later
            if staysRunning || later.activeState != "running" { break }
        }
        if health.launchd != nil { health.launchd?.staysRunning = staysRunning }
        probe.health = health
        return HostHelperReading(probe: probe, bundled: reading.bundled)
    }

    private func readLaunchdHealth(uid: String) async throws -> HostHelperHealth {
        let script = HostHelperScript(.launchdHealth(service: HostHelperLaunchAgent.service(uid: uid)), nonce: nonce())
        let result = try await host.runHostHelperScript(script)
        guard let lines = try? HostHelperProbe.framedLines(stdout: result.stdout, nonce: script.nonce) else {
            throw HostHelperError.unreadableHost
        }
        return HostHelperHealth(launchctlPrint: lines.joined(separator: "\n"), exitStatus: result.exitStatus)
    }

    /// One read that changes nothing on the Host.
    func read() async throws -> HostHelperReading {
        if try await host.hostPlatform() == .nativeWindows {
            return HostHelperReading(probe: nil)
        }
        let script = HostHelperScript(.probe, nonce: nonce())
        let result = try await host.runHostHelperScript(script)
        var probe: HostHelperProbe
        do {
            probe = try HostHelperProbe(stdout: result.stdout, nonce: script.nonce)
        } catch {
            throw HostHelperError.unreadableHost
        }
        probe.extensionFolders = await extensionFolders(probe)
        return HostHelperReading(probe: probe)
    }

    /// Asks only a Host that could take an install. Not being able to say
    /// stands in the way of an install, which then says so, but not of a read
    /// or a removal.
    private func extensionFolders(_ probe: HostHelperProbe) async -> [HostHelperProbe.ExtensionFolder]? {
        guard HostHelperReading(probe: probe).unsupportedPlatform == nil, case .found(let node) = probe.node,
            let lister = (try? bundle())?.files[HostHelperScript.extensionFoldersPath]
        else { return nil }
        let script = HostHelperScript(
            .listExtensionFolders(
                node: node, lister: String(decoding: lister, as: UTF8.self), home: probe.locations.home),
            nonce: nonce())
        guard let result = try? await host.runHostHelperScript(script), result.exitStatus == 0 else { return nil }
        return try? HostHelperProbe.parseExtensionFolders(stdout: result.stdout, nonce: script.nonce)
    }

    /// Puts a Helper in place if the Host needs one, then sets up its service
    /// with the Node.js the Host has now, and returns what the Host then reads.
    func install(
        over reading: HostHelperReading, bundle: HostHelperBundle, tmuxPaths: TmuxPaths? = nil,
        rexSocket: RexSocket? = nil, progress: @Sendable (HostHelperInstallProgress) -> Void = { _ in }
    ) async throws -> HostHelperReading {
        guard reading.probe?.updateFinishing != true else { throw HostHelperError.updateFinishing }
        let plan = try HostHelperInstallPlan(
            reading: reading, bundle: bundle, tmuxPaths: tmuxPaths, rexSocket: rexSocket)
        let layout = plan.layout
        guard let extensionText = bundle.files[HostHelperScript.extensionPath] else {
            throw HostHelperError.bundleUnavailable
        }
        let created = try await makeFolders(plan)
        let stagingFolders = plan.replacesHelper ? plan.stagingFolders(of: bundle) : []
        let staged: HostHelperProbe.StagingTree
        do {
            // Refused while another device's update runs, whose record stays as it is.
            staged = plan.replacesHelper ? try await prepareStaging(stagingFolders, plan: plan) : .fresh
        } catch {
            await takeBack(created + stagingFolders)
            throw error
        }

        // Written before any file, so a failure below leaves removal knowing about them.
        // Until it is, nothing else does, so a failure here takes them back.
        // A record this app cannot use is written over, none of it carried on.
        let previous = reading.recordError == nil ? reading.installRecord : nil
        var record = (previous ?? HostHelperInstallRecord(files: [], folders: []))
            // The Helper directory goes as a whole, at the end of a removal,
            // while stored tmux paths under `tmux/` stay for Claude Code's hooks.
            .merged(
                files: plan.outsideFiles,
                folders: created.filter { $0 != layout.directory && !$0.hasPrefix("\(layout.directory)/") })
        if layout.manager == .launchd { record.launchAgentLabel = HostHelperLaunchAgent.label }
        do {
            try await write(
                try Self.encoded(record), to: layout.record, in: layout.directory, step: String(localized: "Writing the install record"))
        } catch {
            await takeBack(created + stagingFolders)
            throw error
        }

        if plan.replacesHelper {
            do {
                try await stageHelper(bundle, plan: plan, over: reading, staged: staged, progress: progress)
            } catch {
                // Nothing outside the Helper directory is written yet, so a first
                // install takes back all it made, its record too. A link that has
                // gone cannot, and the next read does it instead.
                if previous == nil, reading.integrity == .absent {
                    await takeBack(created.filter { $0.hasPrefix("\(layout.directory)/") })
                    await tidy(layout, record: record, quietMinutes: nil, service: plan.service)
                }
                throw error
            }
        }
        var pendingWrites: [(contents: Data, path: String, directory: String?, step: String)] = []
        if let tmuxPaths = plan.tmuxPaths, let tmuxPathsFile = plan.tmuxPathsFile {
            let folder = (tmuxPathsFile as NSString).deletingLastPathComponent
            pendingWrites.append((
                TmuxClaudeCodeHooks.storedPaths(tmuxPaths), tmuxPathsFile, folder,
                String(localized: "Writing the stored Tmux paths")))
        }
        if let rexSocket = plan.rexSocket, let rexSocketFile = plan.rexSocketFile,
            let contents = HostHelperScript.storedRexSocket(rexSocket)
        {
            let folder = (rexSocketFile as NSString).deletingLastPathComponent
            pendingWrites.append((
                contents, rexSocketFile, folder,
                String(localized: "Writing the stored Rex socket path")))
        }
        for file in plan.extensionFiles {
            pendingWrites.append((
                extensionText, file, nil,
                String(localized: "Placing the Pi and Oh My Pi extensions")))
        }
        let writesServiceFile = layout.manager == .systemd
            ? String(localized: "Writing the service unit") : String(localized: "Writing the property list")
        let serviceFile: Data
        do {
            serviceFile = try plan.serviceFileContents()
        } catch {
            throw HostHelperError.stepFailed(step: writesServiceFile, detail: "\(error)")
        }
        if layout.manager == .launchd {
            pendingWrites.append((
                Data(), layout.log, layout.directory,
                String(localized: "Creating the log")))
        }
        if plan.replacesHelper {
            try await writeAll(pendingWrites)
            try await promote(plan, bundle: bundle, serviceFile: serviceFile)
        } else {
            pendingWrites.append((serviceFile, plan.service.file, nil, writesServiceFile))
            try await writeAll(pendingWrites)
            switch layout.manager {
            case .systemd: try await startService()
            case .launchd: try await startLaunchAgent(plan, needsBootOut: reading.probe?.health?.isLoaded == true)
            }
        }

        let after = try await read()
        if plan.replacesHelper, after.probe.map({ bundle.manifest.matches($0.hashes) }) != true {
            throw HostHelperError.verificationFailed
        }
        return after
    }

    /// Writes `paths` into an already-installed Helper directory so a Helper set up
    /// for another Host on the same machine, or before `tmux` moved or its socket
    /// changed, follows this Host's server without another install (ADRs 0044 and 0046).
    func writeTmuxPaths(_ paths: TmuxPaths, over reading: HostHelperReading) async throws {
        guard reading.hasInstalledHelper, reading.refusal == nil, let layout = reading.layout,
            let dataHome = reading.probe?.locations.dataHome, !dataHome.isEmpty
        else { return }
        let file = TmuxClaudeCodeHooks.storedPathsFile(dataHome: dataHome, paths: paths)
        let folder = (file as NSString).deletingLastPathComponent
        _ = try await check(
            .makeFolders(layout.folderChain(reaching: [folder]), privateFolder: layout.directory),
            step: String(localized: "Creating the folders"))
        try await write(
            TmuxClaudeCodeHooks.storedPaths(paths), to: file, in: folder,
            step: String(localized: "Writing the stored Tmux paths"))
    }

    func writeRexSocket(_ socket: RexSocket, over reading: HostHelperReading) async throws {
        guard reading.hasInstalledHelper, reading.refusal == nil, !socket.isWindowsPipe, let layout = reading.layout,
            let contents = HostHelperScript.storedRexSocket(socket)
        else { return }
        let folder = "\(layout.directory)/rex"
        let file = "\(folder)/socket.json"
        _ = try await check(
            .makeFolders(layout.folderChain(reaching: [folder]), privateFolder: layout.directory),
            step: String(localized: "Creating the folders"))
        try await write(
            contents, to: file, in: folder,
            step: String(localized: "Writing the stored Rex socket path"))
    }

    /// Does nothing but throw over a record it cannot check, one that is not
    /// this app's, or a Helper directory that leads elsewhere. Otherwise
    /// stops the service, deletes the recorded files and then the created folders
    /// that are now empty, undoes the harness edits that go with the Helper, and
    /// finally deletes the Helper directory's own files, keeping `tmux/` so
    /// Claude Code's hooks continue to find the stored tmux (ADR 0046).
    /// Linger stays as it is.
    func remove(
        over reading: HostHelperReading, undoingEdits: @Sendable () async throws -> Void = {}
    ) async throws {
        guard reading.unsupportedPlatform == nil, let probe = reading.probe, let layout = reading.layout else {
            throw HostHelperError.unsupportedPlatform
        }
        if let refusal = reading.refusal { throw refusal }
        let record = reading.installRecord
            // With no record, only the files that are certainly this app's.
            ?? HostHelperInstallRecord(
                files: layout.serviceFiles
                    + (probe.extensionFolders ?? []).map { "\($0.path)/\(HostHelperScript.extensionFileName)" },
                folders: [])

        switch layout.manager {
        case .systemd:
            // No user manager means nothing runs, and nothing can be asked to stop.
            if let health = probe.health, health.isLoaded {
                try await systemctl(["disable", "--now", HostHelperScript.unitName], step: String(localized: "Stopping the service"))
            }
            try await check(.removeFiles(record.files), step: String(localized: "Deleting the files"))
            if probe.health != nil {
                _ = try await run(.systemctl(["daemon-reload"]))
                _ = try await run(.systemctl(["reset-failed", HostHelperScript.unitName]))
            }
        case .launchd:
            guard !probe.uid.isEmpty else { throw HostHelperError.unreadableHost }
            try await checkBootOut(
                .bootOutAndRemove(
                    service: HostHelperLaunchAgent.service(uid: probe.uid), propertyList: layout.launchAgent))
            try await check(.removeFiles(record.files), step: String(localized: "Deleting the files"))
        }
        let folders = record.folders.sorted(by: Self.deepestFirst)
        try await check(
            .removeEmptyFolders(folders.filter { !layout.holdsDirectory($0) }), step: String(localized: "Deleting the folders"))
        try await undoingEdits()
        try await check(
            .removeTree(layout.directory, keeping: ["tmux"]),
            step: String(localized: "Deleting the Host Helper directory"))
        // Those above the Helper directory only empty once it has gone.
        try await check(
            .removeEmptyFolders(folders.filter { layout.holdsDirectory($0) }), step: String(localized: "Deleting the folders"))
    }

    /// Asks once and never waits for a password: a Host that wants an
    /// administrator refuses here, and the user reads why.
    func turnOnLinger(over reading: HostHelperReading) async throws {
        guard let probe = reading.probe, probe.manager == .systemd else { throw HostHelperError.unsupportedPlatform }
        let result = try await run(.enableLinger(user: probe.user))
        guard result.exitStatus == 0 else {
            throw HostHelperError.lingerRefused(user: probe.user, detail: Self.detail(of: result))
        }
    }

    /// Every folder this run created, parents first. A failure takes back those
    /// it got to, since no record names them yet.
    private func makeFolders(_ plan: HostHelperInstallPlan) async throws -> [String] {
        let script = HostHelperScript(
            .makeFolders(plan.folderChain, privateFolder: plan.layout.directory), nonce: nonce())
        let result = try await host.runHostHelperScript(script)
        let lines = try? HostHelperProbe.framedLines(stdout: result.stdout, nonce: script.nonce)
        let created = (lines ?? [])
            .filter { $0.hasPrefix("created ") }
            .map { String($0.dropFirst("created ".count)) }
        guard result.exitStatus == 0 else {
            await takeBack(created)
            throw HostHelperError.stepFailed(step: String(localized: "Creating the folders"), detail: Self.detail(of: result))
        }
        guard lines != nil else { throw HostHelperError.unreadableHost }
        return created
    }

    /// Clears what an install that stopped partway left, which until now stayed
    /// until the next install: its staging, half-written files, and with no Helper
    /// in place the record and the folders it made, as `HostHelperScript` words it.
    /// With `quietMinutes`, leaves all of it while any of it is recent, as another
    /// install's still running would be. Returns what the step said, nil when the
    /// Host could not say.
    @discardableResult
    private func tidy(
        _ layout: HostHelperLayout, record: HostHelperInstallRecord?, quietMinutes: Int?,
        service: HostHelperScript.Service
    ) async -> [String]? {
        let paths = record.map {
            HostHelperScript.RecordedPaths(
                files: $0.files, folders: ($0.folders + [layout.directory]).sorted(by: Self.deepestFirst))
        }
        let script = HostHelperScript(
            .tidyInterruptedInstall(
                directory: layout.directory, record: paths, quietMinutes: quietMinutes, service: service),
            nonce: nonce())
        guard let result = try? await host.runHostHelperScript(script), result.exitStatus == 0 else { return nil }
        return try? HostHelperProbe.framedLines(stdout: result.stdout, nonce: script.nonce)
    }

    /// Only ever removes what is still empty. A connection that has gone cannot
    /// do even that, and the install's failure is what the user needs to read.
    private func takeBack(_ folders: [String]) async {
        guard !folders.isEmpty else { return }
        _ = try? await run(.removeEmptyFolders(folders.sorted(by: Self.deepestFirst)))
    }

    /// A file of the Helper on its way into staging.
    private struct Pending {
        let path: String
        let sha256: String
        let data: Data
    }

    /// Makes the staging folders, the first of which holds the rest, and says what
    /// an earlier try left in them.
    private func prepareStaging(
        _ folders: [String], plan: HostHelperInstallPlan
    ) async throws -> HostHelperProbe.StagingTree {
        let script = HostHelperScript(
            .prepareStaging(
                directory: plan.layout.directory, staging: folders[0], folders: Array(folders.dropFirst()),
                service: plan.service),
            nonce: nonce())
        let result = try await host.runHostHelperScript(script)
        guard result.exitStatus == 0 else {
            throw HostHelperError.stepFailed(
                step: String(localized: "Preparing the upload"), detail: Self.detail(of: result))
        }
        let lines = (try? HostHelperProbe.framedLines(stdout: result.stdout, nonce: script.nonce)) ?? []
        if lines.contains(HostHelperScript.busyLine) { throw HostHelperError.updateFinishing }
        if lines.contains("hash-tool-missing") { throw HostHelperError.noHashTool }
        return lines.contains(HostHelperScript.stagingFreshLine) ? .fresh : try await stagingTree(folders[0])
    }

    /// Fills a staging directory named by the manifest and checks every file there,
    /// so a Host never runs a half-written or mixed Helper. What an earlier try left
    /// in that directory is hashed on the Host and kept when it matches; a file the
    /// Helper in place already has is copied on the Host; the rest travels in a few
    /// scripts. A try that stops keeps its staging for the next one.
    private func stageHelper(
        _ bundle: HostHelperBundle, plan: HostHelperInstallPlan, over reading: HostHelperReading,
        staged: HostHelperProbe.StagingTree, progress: @Sendable (HostHelperInstallProgress) -> Void
    ) async throws {
        let layout = plan.layout
        let staging = plan.staging(of: bundle)
        let wanted = try Self.pending(bundle)
        let expected = Dictionary(wanted.map { ($0.path, $0.sha256) }) { first, _ in first }
        let extras = staged.hashes.keys.filter { expected[$0] == nil }.sorted()
        if !extras.isEmpty {
            try await check(
                .removeFiles(extras.map { "\(staging)/\($0)" }), step: String(localized: "Preparing the upload"))
        }
        let missing = wanted.filter { staged.hashes[$0.path] != $0.sha256 }
        var filesLeft = missing.count
        progress(HostHelperInstallProgress(filesLeft: filesLeft, total: wanted.count))

        let installed = Self.installedHashes(reading)
        let copies = missing.filter { installed[$0.path] == $0.sha256 }
        var sends = missing.filter { installed[$0.path] != $0.sha256 }
        if !copies.isEmpty {
            let refused = try await stage(
                copies.map { HostHelperScript.StagedFile(path: $0.path, sha256: $0.sha256, source: .installed) },
                staging: staging, app: layout.app)
            filesLeft -= copies.count - refused.count
            progress(HostHelperInstallProgress(filesLeft: filesLeft, total: wanted.count))
            sends += copies.filter { refused.contains($0.path) }
        }
        let scripted = sends.filter { HostHelperScript.StagedFile.canTravelInScript($0.data) }
        for batch in Self.batches(scripted, maxBytes: scriptBytes) {
            let refused = try await stage(
                batch.map { HostHelperScript.StagedFile(path: $0.path, sha256: $0.sha256, source: .inline($0.data)) },
                staging: staging, app: layout.app)
            guard refused.isEmpty else { throw HostHelperError.verificationFailed }
            filesLeft -= batch.count
            progress(HostHelperInstallProgress(filesLeft: filesLeft, total: wanted.count))
        }
        // Over SFTP they land beside their place and join the folder only once
        // their hash has been read there.
        let uploaded = sends.filter { !HostHelperScript.StagedFile.canTravelInScript($0.data) }
        for file in uploaded {
            try await write(
                file.data, to: "\(staging)/\(file.path)\(HostHelperScript.uploadSuffix)", in: nil,
                step: String(localized: "Uploading the Host Helper"))
        }
        if !uploaded.isEmpty {
            let refused = try await stage(
                uploaded.map { HostHelperScript.StagedFile(path: $0.path, sha256: $0.sha256, source: .uploaded) },
                staging: staging, app: layout.app)
            guard refused.isEmpty else { throw HostHelperError.verificationFailed }
            filesLeft -= uploaded.count
            progress(HostHelperInstallProgress(filesLeft: filesLeft, total: wanted.count))
        }

        let checked = try await stagingTree(staging)
        guard checked.hashes == expected else {
            _ = try? await run(.removeTree(staging))
            throw HostHelperError.verificationFailed
        }
    }

    /// Replaces the running Helper in one exec, which finishes on the Host, or puts
    /// back what it replaced, whether or not this connection is there to hear. A
    /// process goes on running the code it loaded, and a read would call the new
    /// files on disk its version, so the old one stops first.
    private func promote(
        _ plan: HostHelperInstallPlan, bundle: HostHelperBundle, serviceFile: Data
    ) async throws {
        let script = HostHelperScript(
            .promote(
                staging: plan.staging(of: bundle), app: plan.layout.app, service: plan.service,
                serviceFile: String(decoding: serviceFile, as: UTF8.self)),
            nonce: nonce())
        let result = try await host.runHostHelperScript(script)
        guard result.exitStatus != 0 else { return }
        let lines = (try? HostHelperProbe.framedLines(stdout: result.stdout, nonce: script.nonce)) ?? []
        let phase = lines.first { $0.hasPrefix("at ") }
            .flatMap { HostHelperScript.PromotePhase(rawValue: String($0.dropFirst("at ".count))) }
        var detail = Self.detail(of: result)
        let step: String
        switch phase {
        case .stop:
            step = String(localized: "Stopping the service")
        case .swap, nil:
            step = String(localized: "Putting the Host Helper in place")
        case .start:
            step = String(localized: "Starting the service")
            if plan.layout.manager == .launchd { detail += Self.bootstrapCause(result) }
        case .health:
            step = String(localized: "Starting the service")
            detail = String(localized: "The new Host Helper did not stay running.")
        }
        if lines.contains(HostHelperScript.rolledBackLine) {
            detail += " " + String(localized: "Kevin put the previous Host Helper back.")
        } else if lines.contains(HostHelperScript.rollbackFailedLine) {
            detail += " " + String(localized: "Kevin could not start the previous Host Helper again. Check this Host again in a few minutes.")
        }
        throw HostHelperError.stepFailed(step: step, detail: detail.trimmingCharacters(in: .whitespaces))
    }

    /// The Helper's files and its manifest, each with its hash. A path that
    /// leaves the Helper's folder is not one this app wrote.
    private static func pending(_ bundle: HostHelperBundle) throws -> [Pending] {
        let files = try bundle.manifest.files.map { file -> Pending in
            guard let data = bundle.files[file.path], isInside(file.path) else { throw HostHelperError.bundleUnavailable }
            return Pending(path: file.path, sha256: file.sha256, data: data)
        }
        return files + [
            Pending(
                path: HostHelperScript.manifestFileName, sha256: HostHelperBundle.sha256(bundle.manifestData),
                data: bundle.manifestData)
        ]
    }

    private static func isInside(_ path: String) -> Bool {
        !path.hasPrefix("/") && !path.split(separator: "/").contains("..")
    }

    /// What the Host last read of the Helper in place, by path: its files'
    /// hashes, and its manifest's.
    private static func installedHashes(_ reading: HostHelperReading) -> [String: String] {
        guard let probe = reading.probe, !probe.hashToolMissing else { return [:] }
        var hashes = probe.hashes
        if let manifest = probe.manifest { hashes[HostHelperScript.manifestFileName] = HostHelperBundle.sha256(manifest) }
        return hashes
    }

    /// Default raw byte budget per `stageFiles` script. Because inline batches of
    /// four or more files travel gzip-compressed (~3.7x smaller), a 1 MiB raw budget
    /// sends the entire bundled Host Helper (~922 KiB raw -> ~244 KiB gzip) in one
    /// exec while still splitting multi-megabyte bundles into resumable scripts.
    static let defaultScriptBytes = 1_024 * 1_024

    private static func batches(_ files: [Pending], maxBytes: Int) -> [[Pending]] {
        var batches: [[Pending]] = []
        var current: [Pending] = []
        var size = 0
        for file in files {
            if !current.isEmpty, size + file.data.count > maxBytes {
                batches.append(current)
                current = []
                size = 0
            }
            current.append(file)
            size += file.data.count
        }
        return current.isEmpty ? batches : batches + [current]
    }

    /// The paths among `files` that did not land: its hash was not the one asked
    /// for, or a file to copy was not there.
    private func stage(
        _ files: [HostHelperScript.StagedFile], staging: String, app: String
    ) async throws -> Set<String> {
        let script = HostHelperScript(.stageFiles(staging: staging, app: app, files: files), nonce: nonce())
        let step = String(localized: "Uploading the Host Helper")
        let result: GitExecResult
        do {
            result = try await host.runHostHelperScript(script)
        } catch let error as HostHelperError {
            throw error
        } catch {
            throw HostHelperError.stepFailed(step: step, detail: Self.detail(of: error))
        }
        guard result.exitStatus == 0 else {
            throw HostHelperError.stepFailed(step: step, detail: Self.detail(of: result))
        }
        let landed: HostHelperProbe.StagedFiles?
        do {
            landed = try HostHelperProbe.parseStagedFiles(stdout: result.stdout, nonce: script.nonce)
        } catch {
            throw HostHelperError.unreadableHost
        }
        guard let landed else { throw HostHelperError.noHashTool }
        return Set(files.map(\.path)).subtracting(landed.staged)
    }

    /// Every regular file in staging with its hash. Anything there that is no
    /// plain file or folder of the user's stops the install.
    private func stagingTree(_ staging: String) async throws -> HostHelperProbe.StagingTree {
        let script = HostHelperScript(.hashTree(root: staging, forInstall: true), nonce: nonce())
        let result = try await host.runHostHelperScript(script)
        let tree: HostHelperProbe.StagingTree?
        do {
            tree = try HostHelperProbe.parseStagingTree(stdout: result.stdout, nonce: script.nonce)
        } catch {
            throw HostHelperError.unreadableHost
        }
        guard let tree else { throw HostHelperError.noHashTool }
        if let foreign = tree.foreign.first { throw HostHelperError.stagingForeign(path: foreign) }
        guard tree.isComplete else { throw HostHelperError.stagingUnreadable }
        return tree
    }

    private func startService() async throws {
        try await systemctl(["daemon-reload"], step: String(localized: "Reloading systemd"))
        // A unit that failed for good refuses to start until this clears it.
        _ = try await run(.systemctl(["reset-failed", HostHelperScript.unitName]))
        try await systemctl(["enable", HostHelperScript.unitName], step: String(localized: "Enabling the service"))
        try await systemctl(["restart", HostHelperScript.unitName], step: String(localized: "Starting the service"))
    }

    /// Bootstraps the LaunchAgent into `user/<uid>`. `bootout` then `bootstrap`, and
    /// never `kickstart`, which blocked for minutes in the VM when the agent could not
    /// run (ADR 0033). Skips `bootout` when nothing was loaded.
    private func startLaunchAgent(_ plan: HostHelperInstallPlan, needsBootOut: Bool) async throws {
        let layout = plan.layout
        if needsBootOut {
            _ = try await run(.launchctl(["bootout", HostHelperLaunchAgent.service(uid: plan.uid)]))
        }
        let result = try await run(
            .launchctl(["bootstrap", HostHelperLaunchAgent.domain(uid: plan.uid), layout.launchAgent]))
        guard result.exitStatus == 0 else {
            throw HostHelperError.stepFailed(
                step: String(localized: "Starting the service"),
                detail: Self.detail(of: result) + Self.bootstrapCause(result))
        }
    }

    private static func bootstrapCause(_ result: GitExecResult) -> String {
        guard result.exitStatus == bootstrapRefused else { return "" }
        return String(localized: " launchd answers this for more than one cause, such as another copy already loaded.")
    }

    private func writeAll(
        _ writes: [(contents: Data, path: String, directory: String?, step: String)]
    ) async throws {
        guard writes.count > 1 else {
            if let only = writes.first {
                try await write(only.contents, to: only.path, in: only.directory, step: only.step)
            }
            return
        }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for item in writes {
                group.addTask {
                    try await write(item.contents, to: item.path, in: item.directory, step: item.step)
                }
            }
            try await group.waitForAll()
        }
    }

    /// A LaunchAgent already gone is what this asked for. Other answers stop before
    /// anything is replaced or deleted, since launchd would go on restarting an
    /// agent whose files have gone.
    private func checkBootOut(_ step: HostHelperScript.Step) async throws {
        let result = try await run(step)
        guard HostHelperLaunchAgent.bootoutDone.contains(result.exitStatus) else {
            throw HostHelperError.stepFailed(step: String(localized: "Stopping the service"), detail: Self.detail(of: result))
        }
    }

    /// `launchctl bootstrap`'s "Input/output error", which has several causes.
    private static let bootstrapRefused: Int32 = 5

    private func systemctl(_ arguments: [String], step: String) async throws {
        try await check(.systemctl(arguments), step: step)
    }

    private func check(_ step: HostHelperScript.Step, step name: String) async throws {
        let result = try await run(step)
        guard result.exitStatus == 0 else {
            throw HostHelperError.stepFailed(step: name, detail: Self.detail(of: result))
        }
    }

    private func run(_ step: HostHelperScript.Step) async throws -> GitExecResult {
        try await host.runHostHelperScript(HostHelperScript(step, nonce: nonce()))
    }

    private func write(_ contents: Data, to path: String, in directory: String?, step: String) async throws {
        do {
            try await host.replaceHostHelperFile(contents, at: path, privateDirectory: directory)
        } catch let error as HostHelperError {
            throw error
        } catch {
            throw HostHelperError.stepFailed(step: step, detail: Self.detail(of: error))
        }
    }

    private static func encoded(_ record: HostHelperInstallRecord) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(record) + Data([0x0A])
    }

    private static func detail(of result: GitExecResult) -> String {
        String(decoding: result.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// In words a person can read. What has none says nothing, not its type's name.
    private static func detail(of error: any Error) -> String {
        switch error {
        case NotificationRegistrationError.writeFailed(let detail): detail
        case let error as TransportError: error.presentation.message
        default: ""
        }
    }

    private static func deepestFirst(_ first: String, _ second: String) -> Bool {
        let depth = { (path: String) in path.split(separator: "/").count }
        return depth(first) == depth(second) ? first < second : depth(first) > depth(second)
    }
}
