import CryptoKit
import Foundation
import Testing
import os

@testable import Heeler

@Suite("Host Helper version and bundle")
struct HostHelperBundleTests {
    private final class BundleLocator {}

    /// The Node tests pin `plugin/helper` to the same vector.
    @Test func bundledVersionMatchesTheSharedVector() throws {
        struct Vector: Decodable { let version: String }
        let url = try #require(
            Bundle(for: BundleLocator.self).url(forResource: "host-helper-version-v1", withExtension: "json"))
        let vector = try JSONDecoder().decode(Vector.self, from: Data(contentsOf: url))
        #expect(HostHelperCompatibility.bundled.description == vector.version)
    }

    /// The real resource: every file the committed manifest names is in the app
    /// and hashes as it says, with the version the app expects.
    @Test func theAppCarriesTheHelperItsManifestDescribes() throws {
        let bundle = try HostHelperBundle.load()
        #expect(bundle.manifest.version == HostHelperCompatibility.bundled.description)
        #expect(bundle.files.keys.contains("main.js"))
        #expect(bundle.files.keys.contains("package.json"))
        #expect(bundle.files.keys.contains(HostHelperScript.extensionPath))
        #expect(bundle.files.keys.contains(HostHelperScript.extensionFoldersPath))
        for file in bundle.manifest.files {
            let contents = try #require(bundle.files[file.path])
            let sum = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
            #expect(sum == file.sha256, "\(file.path)")
        }
    }

    @Test func aBuildWithoutTheResourceSaysSo() {
        #expect(throws: HostHelperBundle.LoadError.missing) {
            try HostHelperBundle.load(from: Bundle(for: BundleLocator.self))
        }
    }
}

@Suite("Host Helper install")
struct HostHelperInstallTests {
    private let host = ScriptedHelperHost()
    private let bundle = HostHelperFixture.bundle()
    private let app = "\(ScriptedHelperHost.helperDirectory)/app"
    private var installer: HostHelperInstaller { HostHelperInstaller(host: host) }

    private func install() async throws -> HostHelperReading {
        try await installer.install(over: try await installer.read(), bundle: bundle)
    }

    /// Installs, for a test that starts from a Host with the Helper.
    private func installed() async throws {
        _ = try await install()
        await host.configure { $0.clearLog() }
    }

    @Test func uploadsIntoStagingThenRenamesIntoPlaceAfterTheManifestCheck() async throws {
        _ = try await install()
        let steps = await host.journal
        let upload = try #require(steps.firstIndex(of: "stageFiles"))
        let check = try #require(steps.lastIndex(of: "hashTree"))
        let promote = try #require(steps.firstIndex(of: "promote"))
        #expect(upload < check)
        #expect(check < promote)
        #expect(!steps.contains { $0.hasPrefix("write \(app)/") })
        let files = await host.filePaths()
        #expect(files.contains("\(app)/main.js"))
        #expect(files.contains("\(app)/shared/delivery/push.js"))
        #expect(files.contains("\(app)/manifest.json"))
        #expect(!files.contains { $0.contains("/staging-") })
    }

    @Test func theHelperDirectoryAndItsFilesArePrivateToTheUser() async throws {
        await host.seedFolder(ScriptedHelperHost.helperDirectory, mode: 0o755)
        _ = try await install()
        #expect(await host.folders[ScriptedHelperHost.helperDirectory] == 0o700)
        #expect(await host.folders[app] == 0o700)
        #expect(await host.folders["\(app)/shared/delivery"] == 0o700)
        for path in await host.filePaths() where path.hasPrefix(ScriptedHelperHost.helperDirectory) {
            #expect(await host.files[path]?.mode == 0o600, "\(path)")
        }
        #expect(await host.files[ScriptedHelperHost.unit]?.mode == 0o600)
    }

    @Test func leavesTheUnitsFolderModeAlone() async throws {
        await host.seedFolder("/home/me/.config/systemd/user", mode: 0o755)
        _ = try await install()
        #expect(await host.folders["/home/me/.config/systemd/user"] == 0o755)
    }

    @Test func aFileThatArrivesWrongNeverComesIntoPlace() async throws {
        await host.configure { $0.corruptUploadNamed = "main.js" }
        await #expect(throws: HostHelperError.verificationFailed) { _ = try await install() }
        let files = await host.filePaths()
        #expect(!files.contains { $0.hasPrefix("\(app)/") })
        #expect(!files.contains("\(HostHelperFixture.staging(bundle))/main.js"))
        #expect(await !host.journal.contains("promote"))
        #expect(await !host.journal.contains { $0.hasPrefix("systemctl") })
    }

    @Test func aFailedUploadKeepsItsStagingFolderToResumeFrom() async throws {
        await host.configure { $0.failUploadsNamed = "version.json" }
        await #expect(throws: HostHelperError.self) { _ = try await install() }
        #expect(await host.folders[HostHelperFixture.staging(bundle)] != nil)
        #expect(await !host.journal.contains("promote"))
    }

    /// Only the staging folder is left, for the next try to resume from.
    @Test func aFirstInstallThatFailsTakesBackItsRecordAndFoldersButKeepsItsStaging() async throws {
        let before = await (host.filePaths(), host.folders)
        await host.configure { $0.failUploadsNamed = "version.json" }
        await #expect(throws: HostHelperError.self) { _ = try await install() }
        await #expect(throws: Never.self) { _ = try await installer.check() }
        let files = await host.filePaths()
        #expect(files.filter { !$0.contains("/staging-") } == before.0)
        #expect(await host.folders[HostHelperFixture.staging(bundle)] != nil)
        let helper = ScriptedHelperHost.helperDirectory
        let added = await host.folders.keys.filter { !$0.contains("/staging-") && before.1[$0] == nil }
        #expect(added.allSatisfy { helper.hasPrefix($0) })
    }

    /// What the SSH forward's drop mid-upload left on hc-lab (2026-11-03): staging
    /// with a half-written file, the record, and empty extension folders.
    @Test func anInstallCutOffByADroppedLinkLeavesOnlyItsStagingOnceTheHostIsReadAgain() async throws {
        let before = await (host.filePaths(), host.folders)
        await host.configure { $0.dropsLinkAtUploadNamed = "push.js" }
        await #expect(throws: HostHelperError.self) { _ = try await install() }
        let left = await host.filePaths()
        #expect(await host.folders[HostHelperFixture.staging(bundle)] != nil)
        #expect(left.contains("\(ScriptedHelperHost.helperDirectory)/installed.json"))
        #expect(await host.folders["\(ScriptedHelperHost.home)/.pi/agent/extensions"] != nil)

        await host.restoreLink()
        let reading = try await installer.check()
        #expect(reading.status == .notInstalled)
        #expect(!reading.offersRemoval)
        #expect(await host.filePaths().filter { !$0.contains("/staging-") } == before.0)
        let helper = ScriptedHelperHost.helperDirectory
        let added = await host.folders.keys.filter { !$0.contains("/staging-") && before.1[$0] == nil }
        #expect(added.allSatisfy { helper.hasPrefix($0) })
    }

    @Test func leavesWhatAnotherInstallMayStillBeWriting() async throws {
        await host.configure { $0.dropsLinkAtUploadNamed = "push.js" }
        await #expect(throws: HostHelperError.self) { _ = try await install() }
        let left = await (host.filePaths(), host.folders)
        await host.configure {
            $0.restoreLink()
            $0.installWritesAreRecent = true
            $0.clearLog()
        }
        _ = try await installer.check()
        #expect(await host.journal.contains("tidy when quiet"))
        #expect(await host.filePaths() == left.0)
        #expect(await host.folders == left.1)
    }

    @Test func aHostWithNothingLeftIsOnlyRead() async throws {
        try await installed()
        _ = try await installer.check()
        #expect(await !host.journal.contains { $0.hasPrefix("tidy") })
    }

    /// A record whose files are still there stays for a removal to find, and a step
    /// that removed nothing costs no second read.
    @Test func aRecordWhoseFilesStayKeepsItAndIsReadOnce() async throws {
        try await installed()
        await host.removeFolder(app)
        _ = try await installer.check()
        #expect(await host.journal.filter { $0 == "probe" }.count == 1)
        #expect(await host.journal.contains("tidy when quiet"))
        #expect(await host.filePaths().contains("\(ScriptedHelperHost.helperDirectory)/installed.json"))
    }

    private func uploadFailureMessage(_ error: any Error) async throws -> String {
        await host.configure {
            $0.failUploadsNamed = "version.json"
            $0.uploadError = error
        }
        do {
            _ = try await install()
        } catch let failure as HostHelperError {
            return failure.message
        }
        Issue.record("Expected the upload to fail")
        return ""
    }

    @Test func aFailedUploadSaysWhyInTheHostsWords() async throws {
        let message = try await uploadFailureMessage(
            NotificationRegistrationError.writeFailed(detail: "The SSH connection is unavailable."))
        #expect(message == "Uploading the Host Helper failed: The SSH connection is unavailable.")
    }

    @Test func aFailedUploadOverATransportErrorSaysWhatThatErrorSays() async throws {
        let message = try await uploadFailureMessage(TransportError.timedOut)
        #expect(message == "Uploading the Host Helper failed: \(TransportError.timedOut.presentation.message)")
    }

    /// The sheet's words when the SSH forward dropped mid-upload (hc-lab, 2026-11-03),
    /// whose detail already ends its sentence.
    @Test func aFailedUploadOverADroppedLinkEndsEachSentenceOnce() async throws {
        let message = try await uploadFailureMessage(
            TransportError.sshUnreachable(detail: "The SSH connection is no longer reusable."))
        #expect(
            message
                == "Uploading the Host Helper failed: SSH unavailable: The SSH connection is no longer reusable. "
                + "Check that the Host is awake and reachable, then verify its address and port.")
        #expect(!message.contains(".."))
    }

    @Test func aFailedUploadForAnotherReasonShowsNoTypeName() async throws {
        let message = try await uploadFailureMessage(ScriptedHelperHost.Failure())
        #expect(message == "Uploading the Host Helper failed.")
    }

    @Test func aFolderThatCannotBeMadeTakesBackTheOnesMadeBeforeIt() async throws {
        await host.seedFolder("/home/me/.config")
        let before = await host.folders
        await host.configure { $0.folderRefusal = ("/home/me/.pi/agent", "mkdir: File exists") }
        await #expect(throws: HostHelperError.stepFailed(step: "Creating the folders", detail: "mkdir: File exists")) {
            _ = try await install()
        }
        #expect(await host.folders == before)
        #expect(await host.writes.isEmpty)
    }

    @Test func aRecordThatCannotBeWrittenTakesBackTheFoldersItWouldHaveNamed() async throws {
        await host.seedFolder("/home/me/.config")
        let before = await host.folders
        await host.configure { $0.failUploadsNamed = HostHelperLayout.recordFileName }
        await #expect(throws: HostHelperError.self) { _ = try await install() }
        #expect(await host.folders == before)
    }

    @Test func takingFoldersBackLeavesOneSomethingElseFilled() async throws {
        let mine = "/home/me/.pi/agent/mine.js"
        await host.configure { $0.folderRefusal = ("/home/me/.omp", "mkdir: Permission denied") }
        await host.seedFolder("/home/me/.local/share/kevin")
        await host.seedFile(mine, Data("mine".utf8))
        await #expect(throws: HostHelperError.self) { _ = try await install() }
        #expect(await host.files[mine] != nil)
    }

    @Test func recordsFilesOutsideTheHelperDirectoryAndCreatedFolders() async throws {
        await host.seedFolder("/home/me/.config")
        _ = try await install()
        let data = try #require(await host.files["\(ScriptedHelperHost.helperDirectory)/installed.json"]?.contents)
        let record = try JSONDecoder().decode(HostHelperInstallRecord.self, from: data)
        #expect(record.files == [
            ScriptedHelperHost.unitLink, ScriptedHelperHost.unit,
            "/home/me/.omp/agent/extensions/kevin-session.js",
            "/home/me/.pi/agent/extensions/kevin-session.js",
        ].sorted())
        #expect(record.folders == [
            "/home/me/.config/systemd", "/home/me/.config/systemd/user",
            "/home/me/.config/systemd/user/default.target.wants",
            "/home/me/.local", "/home/me/.local/share", "/home/me/.local/share/kevin",
            "/home/me/.omp", "/home/me/.omp/agent", "/home/me/.omp/agent/extensions",
            "/home/me/.pi", "/home/me/.pi/agent", "/home/me/.pi/agent/extensions",
        ])
    }

    @Test func installingAndRemovingNeverTouchesTheStockHeelerExtensions() async throws {
        let stock = [
            "/home/me/.pi/agent/extensions/heeler-session.js",
            "/home/me/.omp/agent/extensions/heeler-session.js",
        ]
        for path in stock { await host.seedFile(path, Data("stock heeler".utf8)) }
        _ = try await install()
        for path in stock { #expect(await host.files[path]?.contents == Data("stock heeler".utf8)) }
        for folder in ["/home/me/.pi/agent/extensions", "/home/me/.omp/agent/extensions"] {
            #expect(await host.files["\(folder)/kevin-session.js"] != nil)
        }
        let updater = HostHelperFixture.bundle(version: "9.9.9")
        let reading = HostHelperReading(probe: try await installer.read().probe, bundled: PluginVersion(9, 9, 9))
        _ = try await installer.install(over: reading, bundle: updater)
        for path in stock { #expect(await host.files[path]?.contents == Data("stock heeler".utf8)) }
        try await installer.remove(over: try await installer.read())
        for path in stock { #expect(await host.files[path]?.contents == Data("stock heeler".utf8)) }
        for folder in ["/home/me/.pi/agent/extensions", "/home/me/.omp/agent/extensions"] {
            #expect(await host.files["\(folder)/kevin-session.js"] == nil)
        }
    }

    @Test func theRecordIsWrittenBeforeAnythingOutsideTheHelperDirectory() async throws {
        _ = try await install()
        let steps = await host.journal
        let record = try #require(steps.firstIndex(of: "write \(ScriptedHelperHost.helperDirectory)/installed.json"))
        let unit = try #require(steps.firstIndex(of: "write \(ScriptedHelperHost.unit)"))
        #expect(record < unit)
    }

    @Test func aLaterInstallKeepsTheFoldersTheFirstOneCreated() async throws {
        _ = try await install()
        // Everything now exists, so this install creates nothing new.
        let updater = HostHelperFixture.bundle(version: "9.9.9")
        let reading = HostHelperReading(probe: try await installer.read().probe, bundled: PluginVersion(9, 9, 9))
        _ = try await installer.install(over: reading, bundle: updater)
        let data = try #require(await host.files["\(ScriptedHelperHost.helperDirectory)/installed.json"]?.contents)
        let record = try JSONDecoder().decode(HostHelperInstallRecord.self, from: data)
        #expect(record.folders.contains("/home/me/.local/share/kevin"))
    }

    @Test func theSheetsFileListIsExactlyWhatTheInstallWrites() async throws {
        let before = await host.filePaths()
        let plan = try HostHelperInstallPlan(reading: try await installer.read(), bundle: bundle)
        _ = try await install()
        let written = await host.filePaths().subtracting(before)
        #expect(written == Set(plan.files))
        #expect(plan.files.contains(ScriptedHelperHost.unit))
        #expect(plan.files.contains(ScriptedHelperHost.unitLink))
        #expect(plan.files.contains("\(app)/main.js"))
        // The manifest, the record, the unit, its link, and the two default extensions.
        #expect(plan.files.count == bundle.files.count + 6)
    }

    @Test func installingOnATmuxHostWritesTheStoredPathsListedInThePlan() async throws {
        let paths = try #require(TmuxPaths(executable: "/opt/homebrew/bin/tmux", socket: "/private/tmp/tmux-501/work"))
        let expectedPath = "\(ScriptedHelperHost.helperDirectory)/tmux/work/paths.json"
        let before = await host.filePaths()
        let reading = try await installer.read()
        let plan = try HostHelperInstallPlan(reading: reading, bundle: bundle, tmuxPaths: paths)

        #expect(plan.files.contains(expectedPath))
        let helperLocation = try #require(plan.locations.first { $0.title == "Helper" })
        #expect(helperLocation.paths.contains(expectedPath))

        _ = try await installer.install(over: reading, bundle: bundle, tmuxPaths: paths)
        let written = await host.filePaths().subtracting(before)
        #expect(written == Set(plan.files))
        #expect(await host.files[expectedPath]?.contents == TmuxClaudeCodeHooks.storedPaths(paths))
        #expect(await host.files[expectedPath]?.mode == 0o600)
        #expect(await host.folders["\(ScriptedHelperHost.helperDirectory)/tmux/work"] == 0o700)

        let recordData = try #require(await host.files["\(ScriptedHelperHost.helperDirectory)/installed.json"]?.contents)
        let record = try JSONDecoder().decode(HostHelperInstallRecord.self, from: recordData)
        #expect(!record.folders.contains { $0.hasPrefix(ScriptedHelperHost.helperDirectory) })
    }

    @Test func theSheetGroupsThoseFilesByWhereTheyGoFolderByFolder() async throws {
        let plan = try HostHelperInstallPlan(reading: try await installer.read(), bundle: bundle)
        let locations = plan.locations
        #expect(locations.map(\.title) == ["Helper", "systemd Unit", "Pi & Oh My Pi"])
        #expect(locations.flatMap(\.paths).sorted() == plan.files)

        // The app folder and the record sit side by side, as they do on the Host.
        let helper = try #require(locations.first).folder
        #expect(helper.displayPath == "~/.local/share/kevin/host-helper")
        #expect(helper.folders.map(\.name) == ["app"])
        #expect(helper.files == ["installed.json"])
        let app = try #require(helper.folders.first)
        #expect(app.fileCount == bundle.files.count + 1)
        #expect(app.files == ["main.js", HostHelperScript.manifestFileName, "package.json", "version.json"])
        // A folder holding only a folder folds into it.
        #expect(app.folders.map(\.name) == ["extensions", "shared/delivery"])
        #expect(app.folders.last?.files == ["push.js"])
        #expect(app.folders.last?.displayPath == "~/.local/share/kevin/host-helper/app/shared/delivery")

        let unit = locations[1].folder
        #expect(unit.displayPath == "~/.config/systemd/user")
        #expect(unit.files == ["kevin-host-helper.service"])
        #expect(unit.folders.map(\.name) == ["default.target.wants"])

        let extensions = locations[2]
        #expect(extensions.summary == "~/.omp · ~/.pi")
        #expect(extensions.folder.folders.map(\.name) == [".omp/agent/extensions", ".pi/agent/extensions"])
        #expect(extensions.folder.fileCount == 2)
    }

    @Test func refusesToReplaceANewerHelper() async throws {
        _ = try await installOlderBuildOverNewer()
    }

    private func installOlderBuildOverNewer() async throws {
        let newer = HostHelperFixture.bundle(version: "9.9.9")
        let reading = HostHelperReading(probe: try await installer.read().probe, bundled: PluginVersion(9, 9, 9))
        _ = try await installer.install(over: reading, bundle: newer)
        let main = await host.files["\(app)/version.json"]
        await host.configure { $0.clearLog() }

        let older = try await installer.read()
        #expect(older.status == .newer(version: PluginVersion(9, 9, 9)))
        #expect(older.installAction == nil)
        await #expect(throws: HostHelperError.newerInstalled(version: PluginVersion(9, 9, 9))) {
            _ = try await installer.install(over: older, bundle: bundle)
        }
        #expect(await host.files["\(app)/version.json"] == main)
        #expect(await host.writes.isEmpty)
        // Only the read's two steps, neither of which changes anything.
        #expect(await host.journal == ["probe", "listExtensionFolders"])
    }

    @Test func aDamagedNewerHelperIsStillNotDowngraded() async throws {
        let newer = HostHelperFixture.bundle(version: "9.9.9")
        let reading = HostHelperReading(probe: try await installer.read().probe, bundled: PluginVersion(9, 9, 9))
        _ = try await installer.install(over: reading, bundle: newer)
        await host.seedFile("\(app)/main.js", Data("changed".utf8))
        let older = try await installer.read()
        #expect(older.status == .newer(version: PluginVersion(9, 9, 9)))
        await #expect(throws: HostHelperError.self) {
            _ = try await installer.install(over: older, bundle: bundle)
        }
    }

    @Test func replacesAnOlderHelper() async throws {
        let older = HostHelperFixture.bundle(version: "0.0.1")
        let reading = HostHelperReading(probe: try await installer.read().probe, bundled: PluginVersion(0, 0, 1))
        _ = try await installer.install(over: reading, bundle: older)
        #expect(try await installer.read().installAction == .update)
        let after = try await install()
        #expect(after.integrity == .intact(version: HostHelperCompatibility.bundled))
    }

    @Test func replacesAHelperWithAMissingFile() async throws {
        try await installed()
        await host.removeFile("\(app)/shared/delivery/push.js")
        let reading = try await installer.read()
        #expect(reading.status == .damaged)
        #expect(reading.installAction == .repair)
        _ = try await installer.install(over: reading, bundle: bundle)
        #expect(await host.filePaths().contains("\(app)/shared/delivery/push.js"))
        #expect(await host.journal.contains("promote"))
    }

    @Test func replacesAHelperWithAChangedFile() async throws {
        try await installed()
        await host.seedFile("\(app)/main.js", Data("changed".utf8))
        let reading = try await installer.read()
        #expect(reading.status == .damaged)
        let after = try await installer.install(over: reading, bundle: bundle)
        #expect(after.integrity == .intact(version: HostHelperCompatibility.bundled))
    }

    @Test func anAddedFileCountsAsDamage() async throws {
        try await installed()
        await host.seedFile("\(app)/extra.js", Data("extra".utf8))
        #expect(try await installer.read().status == .damaged)
    }

    @Test func replacesAHelperWhoseManifestIsGone() async throws {
        try await installed()
        await host.removeFile("\(app)/manifest.json")
        let reading = try await installer.read()
        #expect(reading.status == .damaged)
        #expect(reading.replacesHelper)
    }

    @Test func aHealthyHelperOfTheSameVersionIsLeftInPlace() async throws {
        try await installed()
        let reading = try await installer.read()
        #expect(reading.installAction == nil)
        let plan = try HostHelperInstallPlan(reading: reading, bundle: bundle)
        #expect(!plan.replacesHelper)
        _ = try await installer.install(over: reading, bundle: bundle)
        #expect(await !host.journal.contains("promote"))
    }

    @Test func keepsRegistrationsAcrossAReplacement() async throws {
        try await installed()
        let registrations = "\(ScriptedHelperHost.helperDirectory)/notifications.json"
        await host.seedFile(registrations, Data("{}".utf8))
        await host.seedFile("\(app)/main.js", Data("changed".utf8))
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        #expect(await host.filePaths().contains(registrations))
    }

    @Test func aHelperThatCannotBeHashedIsNotCalledDamaged() async throws {
        try await installed()
        await host.configure { $0.hashToolMissing = true }
        let reading = try await installer.read()
        #expect(reading.status == .installed(version: HostHelperCompatibility.bundled, updateAvailable: false))
        #expect(reading.installAction == nil)
        #expect(reading.notificationStanding.canRegister)
    }

    @Test func anUpdateWithNoHashToolStopsAndSaysWhy() async throws {
        let older = HostHelperFixture.bundle(version: "0.0.1")
        let first = HostHelperReading(probe: try await installer.read().probe, bundled: PluginVersion(0, 0, 1))
        _ = try await installer.install(over: first, bundle: older)
        await host.configure { $0.hashToolMissing = true }
        let reading = try await installer.read()
        #expect(reading.installAction == .update)
        await #expect(throws: HostHelperError.noHashTool) {
            _ = try await installer.install(over: reading, bundle: bundle)
        }
    }

    @Test func aManifestThatCannotBeReadIsDamagedEvenWithNoHashTool() async throws {
        try await installed()
        await host.configure { $0.hashToolMissing = true }
        await host.removeFile("\(app)/manifest.json")
        #expect(try await installer.read().status == .damaged)
    }

    @Test func changedFilesOnAHostWithNoNodeSayNodeIsMissing() async throws {
        try await installed()
        await host.seedFile("\(app)/main.js", Data("changed".utf8))
        await host.configure { $0.node = .missing }
        let reading = try await installer.read()
        #expect(reading.status == .nodeMissing(tooOld: nil))
        #expect(reading.installAction == nil)
        #expect(!reading.notificationStanding.canRegister)

        // Repair comes back with Node.js.
        await host.configure { $0.node = .found(path: ScriptedHelperHost.node) }
        let again = try await installer.read()
        #expect(again.status == .damaged)
        #expect(again.installAction == .repair)
    }

    @Test func aHostWithoutNodeCannotInstall() async throws {
        await host.configure { $0.node = .missing }
        let reading = try await installer.read()
        #expect(reading.status == .nodeMissing(tooOld: nil))
        #expect(reading.installAction == nil)
        await #expect(throws: HostHelperError.nodeMissing) {
            _ = try await installer.install(over: reading, bundle: bundle)
        }
        #expect(await host.writes.isEmpty)
    }
}

@Suite("Host Helper service")
struct HostHelperServiceTests {
    private let host = ScriptedHelperHost()
    private let bundle = HostHelperFixture.bundle()
    private var installer: HostHelperInstaller { HostHelperInstaller(host: host) }

    private func install() async throws -> HostHelperReading {
        try await installer.install(over: try await installer.read(), bundle: bundle)
    }

    @Test func theUnitNamesTheAbsoluteNodePathAndRestartsAlways() async throws {
        _ = try await install()
        let unit = try #require(await host.files[ScriptedHelperHost.unit]?.contents)
        let text = String(decoding: unit, as: UTF8.self)
        #expect(text.contains(
            "ExecStart=\"\(ScriptedHelperHost.node)\" \"\(ScriptedHelperHost.helperDirectory)/app/main.js\"\n"))
        #expect(text.contains("Restart=always\n"))
        #expect(!text.contains("on-failure"))
        #expect(text.contains("WantedBy=default.target\n"))
    }

    @Test func startsTheServiceAndReadsItBack() async throws {
        let after = try await install()
        let calls = await host.journal.filter { $0.hasPrefix("systemctl") }
        #expect(calls == [
            "systemctl daemon-reload",
            "systemctl reset-failed kevin-host-helper.service",
            "systemctl enable kevin-host-helper.service",
            "systemctl restart kevin-host-helper.service",
        ])
        #expect(after.status == .installed(version: HostHelperCompatibility.bundled, updateAvailable: false))
    }

    @Test func aRexHostRequiresFirstWithRexBeforeNotificationsOrLiveActivities() async throws {
        _ = try await installer.install(
            over: try await installer.read(), bundle: HostHelperFixture.bundle(version: "0.5.13"))
        let older = try await installer.read()
        #expect(older.status == .installed(version: PluginVersion(0, 5, 13), updateAvailable: true))
        #expect(older.installAction == .update)
        let coreStanding = older.notificationStanding(for: .herdrCore)
        #expect(coreStanding.canRegister)
        #expect(coreStanding.drivesLiveActivity)
        #expect(coreStanding.requirement == nil)
        let rexStanding = older.notificationStanding(for: .rex)
        #expect(!rexStanding.canRegister)
        #expect(!rexStanding.drivesLiveActivity)
        #expect(
            rexStanding.requirement
                == "Host Helper: 0.5.13. Notifications need a newer Host Helper. See this Host's page in Hosts.")

        _ = try await installer.install(over: older, bundle: bundle)
        let current = try await installer.read()
        #expect(HostHelperCompatibility.firstWithRex == PluginVersion(0, 5, 14))
        let updatedRex = current.notificationStanding(for: .rex)
        #expect(updatedRex.canRegister)
        #expect(updatedRex.drivesLiveActivity)
        #expect(updatedRex.requirement == nil)
    }

    @Test func cmuxNotificationsRequireTheHelperThatCanFollowCmux() async throws {
        _ = try await installer.install(
            over: try await installer.read(), bundle: HostHelperFixture.bundle(version: "0.5.15"))
        let older = try await installer.read()
        #expect(!older.notificationStanding(for: .cmux).canRegister)

        _ = try await installer.install(over: older, bundle: bundle)
        let current = try await installer.read().notificationStanding(for: .cmux)
        #expect(current.canRegister)
        #expect(current.drivesLiveActivity)
        #expect(current.requirement == nil)
    }

    @Test func aCmuxHostBelowTheFirstHelperWithItsLiveActivityStillGetsNotifications() async throws {
        _ = try await installer.install(
            over: try await installer.read(), bundle: HostHelperFixture.bundle(version: "0.5.45"))
        let reading = try await installer.read()
        let cmux = reading.notificationStanding(for: .cmux)
        #expect(cmux.canRegister)
        #expect(!cmux.drivesLiveActivity)
        #expect(
            cmux.requirement
                == "Host Helper: 0.5.45. Live Activity needs a newer Host Helper. See this Host's page in Hosts.")
        #expect(reading.notificationStanding(for: .tmux).drivesLiveActivity)
    }

    /// An Update from `0.0.1`, ready to run.
    private func olderHelper() async throws -> HostHelperReading {
        _ = try await installer.install(
            over: try await installer.read(), bundle: HostHelperFixture.bundle(version: "0.0.1"))
        await host.configure { $0.clearLog() }
        return try await installer.read()
    }

    @Test func anUpdateCutOffByADroppedLinkLeavesTheRunningHelperAndKeepsItsStaging() async throws {
        let older = try await olderHelper()
        let before = await (host.filePaths(), host.folders)
        // An update copies the files the two versions share on the Host, so only
        // the ones that changed travel and can be cut off.
        await host.configure { $0.dropsLinkAtUploadNamed = "version.json" }
        await #expect(throws: HostHelperError.self) { _ = try await installer.install(over: older, bundle: bundle) }
        #expect(await host.folders[HostHelperFixture.staging(bundle)] != nil)
        await host.restoreLink()
        #expect(try await installer.check().installAction == .update)
        #expect(await host.filePaths().filter { !$0.contains("/staging-") } == before.0)
        #expect(await host.folders.filter { !$0.key.contains("/staging-") } == before.1)
    }

    @Test func anUpdateCutOffBeforeTheSwitchLeavesTheOldHelperRunning() async throws {
        let older = try await olderHelper()
        let running = await host.runningCode
        await host.configure { $0.failUploadsNamed = HostHelperScript.extensionFileName }

        await #expect(throws: HostHelperError.self) {
            _ = try await installer.install(over: older, bundle: bundle)
        }

        #expect(await host.runningCode == running)
        #expect(await host.activeState == "active")
        #expect(try await installer.check().installAction == .update)
    }

    @Test func anUpdateStopsTheRunningCopyOnlyOnceItsFilesAreChecked() async throws {
        let older = try await olderHelper()

        _ = try await installer.install(over: older, bundle: bundle)

        let journal = await host.journal
        let hashed = try #require(journal.lastIndex(of: "hashTree"))
        let stopped = try #require(journal.firstIndex(of: "systemctl stop \(HostHelperScript.unitName)"))
        #expect(hashed < stopped)
    }

    @Test func aCopyThatWillNotStopKeepsItsFilesAndAnswersTheUpdate() async throws {
        let older = try await olderHelper()
        let manifestPath = "\(ScriptedHelperHost.helperDirectory)/app/manifest.json"
        let before = await (host.files[manifestPath], host.files[ScriptedHelperHost.unit], host.runningCode)
        await host.configure { $0.systemctlFailure = "Access denied" }

        await #expect(throws: HostHelperError.stepFailed(step: "Stopping the service", detail: "Access denied")) {
            _ = try await installer.install(over: older, bundle: bundle)
        }

        #expect(await host.files[manifestPath] == before.0)
        #expect(await host.files[ScriptedHelperHost.unit] == before.1)
        #expect(await host.runningCode == before.2)
        #expect(await host.filePaths().contains("\(HostHelperFixture.staging(bundle))/main.js"))
    }

    // MARK: Putting the previous Helper back

    @Test func anUpdateThatDoesNotStayUpPutsBackTheHelperAndItsUnitButKeepsTheRecord() async throws {
        let older = try await olderHelper()
        let before = await (host.files[ScriptedHelperHost.unit], host.runningCode)
        await host.seedFolder("\(ScriptedHelperHost.home)/.omp/profiles/work")
        await host.configure {
            $0.node = .found(path: "/usr/bin/node")
            $0.newHelperDies = true
        }
        let reading = try await installer.read()

        await #expect(throws: HostHelperError.stepFailed(
            step: "Starting the service",
            detail: "The new Host Helper did not stay running. Kevin put the previous Host Helper back.")
        ) {
            _ = try await installer.install(over: reading, bundle: bundle)
        }

        #expect(await host.files[ScriptedHelperHost.unit] == before.0)
        #expect(await host.runningCode == before.1)
        let after = try await installer.check()
        #expect(after.integrity == older.integrity)
        #expect(after.installAction == .update)
        // The extension it placed for the new profile is there, so removal has to know.
        let placed = "\(ScriptedHelperHost.home)/.omp/profiles/work/agent/extensions/kevin-session.js"
        #expect(after.installRecord?.files.contains(placed) == true)
        try await installer.remove(over: after)
        #expect(await host.filePaths().isEmpty)
    }

    @Test(arguments: [false, true])
    func aLinkThatDropsAfterTheSwitchLeavesTheHostToFinishIt(newHelperDies: Bool) async throws {
        let older = try await olderHelper()
        let running = await host.runningCode
        await host.configure {
            $0.promoteInterruption = .linkDrops
            $0.newHelperDies = newHelperDies
        }

        await #expect(throws: TransportError.self) {
            _ = try await installer.install(over: older, bundle: bundle)
        }
        await host.restoreLink()
        await host.configure { $0.clearLog() }
        let after = try await installer.check()

        #expect(await host.runningCode == (newHelperDies ? running : bundle.manifestData))
        #expect(after.installAction == (newHelperDies ? .update : nil))
        #expect(!after.leftInterruptedInstall)
        #expect(await !host.journal.contains { $0.hasPrefix("tidy") || $0.hasPrefix("systemctl") })
    }

    @Test func aReadDuringTheSwitchTouchesNothingAndOffersNothing() async throws {
        let older = try await olderHelper()
        let seen = OSAllocatedUnfairLock<HostHelperReading?>(initialState: nil)
        let other = HostHelperInstaller(host: host, healthGap: {})
        await host.configure { host in
            host.duringPromote = {
                let reading = try? await other.readLoadingAgent()
                seen.withLock { $0 = reading }
            }
        }

        _ = try await installer.install(over: older, bundle: bundle)

        let during = try #require(seen.withLock { $0 })
        #expect(!during.leftInterruptedInstall)
        #expect(during.installAction == nil)
        #expect(during.refusal == .updateFinishing)
        #expect(await !host.journal.contains { $0.hasPrefix("tidy") })
        #expect(await host.runningCode == bundle.manifestData)
        await #expect(throws: HostHelperError.updateFinishing) { try await other.remove(over: during) }
    }

    /// One install knows of the update from its read, the other only from the Host.
    @Test func anInstallDuringAnotherDevicesUpdateLeavesItsRecordAlone() async throws {
        let older = try await olderHelper()
        let recordPath = "\(ScriptedHelperHost.helperDirectory)/installed.json"
        await host.configure {
            $0.seedFolder("\(ScriptedHelperHost.helperDirectory)/rollback")
            $0.seedFile(recordPath, Data("the other device's".utf8))
            $0.clearLog()
        }
        let before = await (host.filePaths(), host.folders)

        await #expect(throws: HostHelperError.updateFinishing) {
            _ = try await installer.install(over: older, bundle: bundle)
        }
        let during = try await installer.read()
        await #expect(throws: HostHelperError.updateFinishing) {
            _ = try await installer.install(over: during, bundle: bundle)
        }

        #expect(await host.files[recordPath]?.contents == Data("the other device's".utf8))
        #expect(await host.writes.isEmpty)
        #expect(await host.filePaths() == before.0)
        #expect(await host.folders == before.1)
    }

    @Test func aReadWaitsForAnUpdateToFinish() async throws {
        _ = try await install()
        await host.seedFolder("\(ScriptedHelperHost.helperDirectory)/rollback")
        let host = host
        let waiting = HostHelperInstaller(
            host: host, healthGap: { await host.removeFolder("\(ScriptedHelperHost.helperDirectory)/rollback") })

        let reading = try await waiting.readLoadingAgent()

        #expect(reading.status == .installed(version: HostHelperCompatibility.bundled, updateAvailable: false))
        #expect(await !host.journal.contains { $0.hasPrefix("tidy") })
    }

    @Test func anUpdateKilledAfterTheSwitchIsTakenBackByTheNextRead() async throws {
        let older = try await olderHelper()
        let before = await (host.files[ScriptedHelperHost.unit], host.runningCode)
        await host.configure { $0.promoteInterruption = .killedAfterSwap }
        await #expect(throws: TransportError.self) {
            _ = try await installer.install(over: older, bundle: bundle)
        }
        await host.restoreLink()
        await host.configure { $0.rollbackIsRecent = false }

        let after = try await installer.check()

        #expect(after.integrity == older.integrity)
        #expect(after.installAction == .update)
        #expect(await host.files[ScriptedHelperHost.unit] == before.0)
        #expect(await host.runningCode == before.1)
        #expect(await host.folders["\(ScriptedHelperHost.helperDirectory)/rollback"] == nil)
        #expect(try await installer.install(over: after, bundle: bundle).installAction == nil)
    }

    @Test func aRunningServiceWhoseNodeHasGoneOffersARepairThatRestartsIt() async throws {
        _ = try await install()
        await host.configure {
            $0.serviceNodeGone = true
            $0.node = .found(path: "/usr/bin/node")
            $0.clearLog()
        }
        let reading = try await installer.check()
        #expect(reading.status == .serviceNodeGone)
        #expect(reading.installAction == .repair)

        let after = try await installer.install(over: reading, bundle: bundle)

        let unit = try #require(await host.files[ScriptedHelperHost.unit]?.contents)
        #expect(String(decoding: unit, as: UTF8.self).contains("ExecStart=\"/usr/bin/node\""))
        #expect(await host.journal.contains("systemctl restart \(HostHelperScript.unitName)"))
        #expect(after.status == .installed(version: HostHelperCompatibility.bundled, updateAvailable: false))
    }

    @Test func aRefusedSystemctlShowsWhatItSaid() async throws {
        await host.configure { $0.systemctlFailure = "Failed to connect to bus: No medium found" }
        await #expect(
            throws: HostHelperError.stepFailed(
                step: "Starting the service", detail: "Failed to connect to bus: No medium found")
        ) {
            _ = try await install()
        }
    }

    /// The unit's three fields, as `systemctl show` prints them.
    @Test(arguments: [
        ("active", "success", 0, HostHelperStatus.installed(version: HostHelperCompatibility.bundled, updateAvailable: false)),
        // Between two runs of a restart that may yet work.
        ("activating", "exit-code", 2, HostHelperStatus.installed(version: HostHelperCompatibility.bundled, updateAvailable: false)),
        ("failed", "start-limit-hit", 5, HostHelperStatus.serviceFailed(
            HostHelperHealth(loadState: "loaded", activeState: "failed", result: "start-limit-hit", restarts: 5))),
        ("failed", "exit-code", 1, HostHelperStatus.serviceFailed(
            HostHelperHealth(loadState: "loaded", activeState: "failed", result: "exit-code", restarts: 1))),
        ("inactive", "success", 0, HostHelperStatus.serviceFailed(
            HostHelperHealth(loadState: "loaded", activeState: "inactive", result: "success", restarts: 0))),
    ])
    func healthParsesIntoStatus(active: String, result: String, restarts: Int, expected: HostHelperStatus) async throws {
        _ = try await install()
        await host.configure {
            $0.activeState = active
            $0.result = result
            $0.restarts = restarts
        }
        #expect(try await installer.read().status == expected)
    }

    @Test func aUnitThatWentAwayReadsAsDamaged() async throws {
        _ = try await install()
        await host.removeFile(ScriptedHelperHost.unit)
        let reading = try await installer.read()
        #expect(reading.status == .damaged)
        #expect(reading.installAction == .repair)
    }

    @Test func aServiceThatFailedAfterNodeMovedIsRepairedWithTheNodeTheHostHasNow() async throws {
        _ = try await install()
        let moved = "/usr/local/bin/node"
        await host.configure {
            $0.activeState = "failed"
            $0.result = "start-limit-hit"
            $0.restarts = 5
            $0.node = .found(path: moved)
        }
        let reading = try await installer.read()
        #expect(reading.installAction == .repair)
        #expect(!reading.replacesHelper)
        let after = try await installer.install(over: reading, bundle: bundle)
        let unit = try #require(await host.files[ScriptedHelperHost.unit]?.contents)
        #expect(String(decoding: unit, as: UTF8.self).contains("ExecStart=\"\(moved)\""))
        #expect(after.status == .installed(version: HostHelperCompatibility.bundled, updateAvailable: false))
    }

    @Test func aServiceThatFailedWithNoNodeLeftSaysNodeIsMissing() async throws {
        _ = try await install()
        await host.configure {
            $0.activeState = "failed"
            $0.result = "exit-code"
            $0.node = .tooOld(version: "18.19.0")
        }
        let reading = try await installer.read()
        #expect(reading.status == .nodeMissing(tooOld: "18.19.0"))
        #expect(HostHelperPresentation(reading.status).detail.contains("18.19.0"))
    }

    @Test func aUserManagerNobodyCanReachIsNotAHealthyHelper() async throws {
        _ = try await install()
        await host.configure { $0.userManagerReachable = false }
        #expect(try await installer.read().status == .serviceFailed(nil))
        await host.configure { $0.lingerOn = false }
        let reading = try await installer.read()
        #expect(reading.status == .serviceFailed(nil))
        // Linger may be the cure, and it is still on offer.
        #expect(reading.offersLinger)
        #expect(!reading.notificationStanding.canRegister)
        #expect(!reading.notificationStanding.drivesLiveActivity)
    }

    @Test func aUnitThatWentAwayOnAHostWithNoNodeSaysNodeIsMissing() async throws {
        _ = try await install()
        await host.removeFile(ScriptedHelperHost.unit)
        await host.configure { $0.node = .tooOld(version: "18.19.0") }
        let reading = try await installer.read()
        #expect(reading.status == .nodeMissing(tooOld: "18.19.0"))
        #expect(reading.installAction == nil)
    }

    private func installNewerHelper() async throws {
        let newer = HostHelperFixture.bundle(version: "9.9.9")
        let reading = HostHelperReading(probe: try await installer.read().probe, bundled: PluginVersion(9, 9, 9))
        _ = try await installer.install(over: reading, bundle: newer)
    }

    @Test func aNewerHelperThatRunsStillReadsAsNewer() async throws {
        try await installNewerHelper()
        let reading = try await installer.read()
        #expect(reading.status == .newer(version: PluginVersion(9, 9, 9)))
        #expect(reading.notificationStanding.canRegister)
        #expect(reading.notificationStanding.drivesLiveActivity)
    }

    @Test func aNewerHelperThatFailedSaysSoAndNamesTheUpdateNotARepair() async throws {
        try await installNewerHelper()
        await host.configure {
            $0.activeState = "failed"
            $0.result = "start-limit-hit"
            $0.restarts = 5
        }
        let reading = try await installer.read()
        #expect(reading.status == .serviceFailed(
            HostHelperHealth(loadState: "loaded", activeState: "failed", result: "start-limit-hit", restarts: 5)))
        #expect(reading.installAction == nil)
        let detail = reading.presentation.detail
        #expect(detail.contains("start-limit-hit"))
        #expect(detail.contains("Update the app"))
        #expect(!detail.contains("Repair"))
        let standing = reading.notificationStanding
        #expect(!standing.canRegister)
        #expect(!standing.drivesLiveActivity)
        #expect(standing.requirement?.contains("Update the app") == true)
        // Still never replaced from here.
        await #expect(throws: HostHelperError.newerInstalled(version: PluginVersion(9, 9, 9))) {
            _ = try await installer.install(over: reading, bundle: bundle)
        }
    }

    @Test func aNewerHelperNobodyCanAskAboutIsNotCalledRunning() async throws {
        try await installNewerHelper()
        await host.configure { $0.userManagerReachable = false }
        let reading = try await installer.read()
        #expect(reading.status == .serviceFailed(nil))
        #expect(!reading.notificationStanding.drivesLiveActivity)
    }

    @Test func aNewerHelperThatStoppedWithNoNodeLeftSaysNodeIsMissing() async throws {
        try await installNewerHelper()
        await host.configure {
            $0.activeState = "failed"
            $0.node = .missing
        }
        #expect(try await installer.read().status == .nodeMissing(tooOld: nil))
    }

    @Test func aFailedServiceShowsItsResultAndRestarts() {
        let health = HostHelperHealth(loadState: "loaded", activeState: "failed", result: "start-limit-hit", restarts: 5)
        let presentation = HostHelperPresentation(.serviceFailed(health))
        #expect(presentation.value == "Service Failed")
        #expect(presentation.detail.contains("start-limit-hit"))
        #expect(presentation.detail.contains("5 restarts"))
        #expect(presentation.needsAttention)
    }
}

@Suite("Host Helper linger")
struct HostHelperLingerTests {
    private let host = ScriptedHelperHost()
    private var installer: HostHelperInstaller { HostHelperInstaller(host: host) }

    @Test func offersLingerWhileItIsOff() async throws {
        await host.configure { $0.lingerOn = false }
        let off = try await installer.read()
        #expect(off.offersLinger)
        await host.configure { $0.lingerOn = true }
        #expect(try await !installer.read().offersLinger)
    }

    @Test func aRunningHelperWithLingerOffSaysSo() async throws {
        _ = try await installer.install(over: try await installer.read(), bundle: HostHelperFixture.bundle())
        await host.configure { $0.lingerOn = false }
        let reading = try await installer.read()
        #expect(reading.status == .lingerOff)
        #expect(reading.installAction == nil)
        #expect(HostHelperPresentation(.lingerOff).detail.contains("linger"))
    }

    @Test func turnsLingerOnForTheHostsUser() async throws {
        await host.configure { $0.lingerOn = false }
        try await installer.turnOnLinger(over: try await installer.read())
        #expect(await host.steps.contains(.enableLinger(user: "me")))
        #expect(try await !installer.read().offersLinger)
    }

    @Test func aHostThatAsksForAnAdministratorRefusesWithItsReason() async throws {
        let reason = "Could not enable linger: Interactive authentication required."
        await host.configure {
            $0.lingerOn = false
            $0.lingerRefusal = reason
        }
        let reading = try await installer.read()
        await #expect(throws: HostHelperError.lingerRefused(user: "me", detail: reason)) {
            try await installer.turnOnLinger(over: reading)
        }
        let message = HostHelperError.lingerRefused(user: "me", detail: reason).message
        #expect(message.contains(reason))
        #expect(message.contains("sudo loginctl enable-linger me"))
    }
}

@Suite("Host Helper removal")
struct HostHelperRemovalTests {
    private let host = ScriptedHelperHost()
    private let bundle = HostHelperFixture.bundle()
    private var installer: HostHelperInstaller { HostHelperInstaller(host: host) }
    private let directory = ScriptedHelperHost.helperDirectory

    private func installAndRemove() async throws {
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        await host.configure { $0.clearLog() }
        try await installer.remove(over: try await installer.read())
    }

    @Test func worksInTheOrderTheDesignSays() async throws {
        try await installAndRemove()
        let steps = await host.journal
        let disable = try #require(steps.firstIndex(of: "systemctl disable --now kevin-host-helper.service"))
        let files = try #require(steps.firstIndex { $0.hasPrefix("removeFiles") })
        let folders = try #require(steps.firstIndex { $0.hasPrefix("removeEmptyFolders") })
        let tree = try #require(steps.firstIndex { $0.hasPrefix("removeTree") })
        #expect(disable < files)
        #expect(files < folders)
        #expect(folders < tree)
        #expect(await host.activeState == "inactive")
    }

    // MARK: The OpenCode edit

    private static let openCodeConfig = "/home/me/.config/opencode/tui.json"
    private static let openCodeFolder = "/home/me/.config/opencode/kevin-opencode"
    private static let openCodeOriginal = Data("{\n  \"theme\": \"dark\"\n}\n".utf8)

    /// An installed Helper on a Host where this device applied the OpenCode edit.
    @MainActor
    private func appliedEdit(
        on hostID: Host.ID, core: ScriptedCoreHost, in edits: HarnessConfigEditStore
    ) async throws {
        await host.seedFile(Self.openCodeConfig, Self.openCodeOriginal)
        let edit = OpenCodePluginEdit.edit(
            configDirectory: "/home/me/.config/opencode", fileName: "tui.json", form: .tuiConfig,
            files: OpenCodePluginEdit.fileNames.map { .init(name: $0, contents: Data($0.utf8)) })
        let editor = HarnessConfigEditor(files: core)
        guard case .change(let change) = try await editor.propose(edit) else {
            Issue.record("expected a change")
            return
        }
        edits.note(try await editor.apply(change), on: hostID)
        await host.configure { $0.clearLog() }
    }

    @MainActor
    @Test func anAppliedEditIsUndoneAfterTheFilesAndFoldersAndBeforeTheDirectory() async throws {
        let core = ScriptedCoreHost(helper: host, channel: .refused)
        let hostID = Host.ID()
        let edits = HarnessConfigEditStore()
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        try await appliedEdit(on: hostID, core: core, in: edits)

        try await installer.remove(over: try await installer.read()) {
            _ = try await edits.undoEditsGoingWithTheHelper(on: hostID, over: core)
        }

        let steps = await host.journal
        let disable = try #require(steps.firstIndex(of: "systemctl disable --now kevin-host-helper.service"))
        let files = try #require(steps.firstIndex { $0.hasPrefix("removeFiles") })
        let folders = try #require(steps.firstIndex { $0.hasPrefix("removeEmptyFolders") })
        let entry = try #require(steps.firstIndex(of: "writeText \(Self.openCodeConfig)"))
        let pluginFile = try #require(steps.firstIndex(of: "removeText \(Self.openCodeFolder)/tui.js"))
        let pluginFolder = try #require(steps.firstIndex(of: "removeFolder \(Self.openCodeFolder)"))
        let tree = try #require(steps.firstIndex { $0.hasPrefix("removeTree") })
        #expect(disable < files)
        #expect(files < folders)
        #expect(folders < entry)
        #expect(entry < pluginFile)
        #expect(pluginFile < pluginFolder)
        #expect(pluginFolder < tree)

        #expect(await host.files[Self.openCodeConfig]?.contents == Self.openCodeOriginal)
        #expect(await host.folders[Self.openCodeFolder] == nil)
        #expect(await host.folders[directory] == nil)
        #expect(edits.edits(on: hostID).isEmpty)
    }

    @MainActor
    @Test func withNoAppliedEditRemovalSkipsTheUndo() async throws {
        let core = ScriptedCoreHost(helper: host, channel: .refused)
        let edits = HarnessConfigEditStore()
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        await host.seedFile(Self.openCodeConfig, Self.openCodeOriginal)
        await host.configure { $0.clearLog() }

        try await installer.remove(over: try await installer.read()) {
            _ = try await edits.undoEditsGoingWithTheHelper(on: Host.ID(), over: core)
        }

        let steps = await host.journal
        #expect(!steps.contains { $0.contains("Text") || $0.hasPrefix("removeFolder") }, "\(steps)")
        #expect(steps.contains { $0.hasPrefix("removeTree") })
        #expect(await host.files[Self.openCodeConfig]?.contents == Self.openCodeOriginal)
    }

    @Test func removingTheHelperKeepsStoredTmuxPathsAndDeletesEverythingElse() async throws {
        let paths = try #require(TmuxPaths(executable: "/opt/homebrew/bin/tmux", socket: "/private/tmp/tmux-501/work"))
        let pathsFile = "\(directory)/tmux/work/paths.json"
        _ = try await installer.install(over: try await installer.read(), bundle: bundle, tmuxPaths: paths)
        await host.seedFile("\(directory)/notifications.json", Data("{}".utf8))
        await host.seedFile("\(directory)/usage-accounts.json", Data("{}".utf8))
        await host.seedFile("\(directory)/sessions/work/runtime.json", Data("{}".utf8))

        try await installer.remove(over: try await installer.read())

        #expect(await host.filePaths() == [pathsFile])
        #expect(await host.files[pathsFile]?.contents == TmuxClaudeCodeHooks.storedPaths(paths))
        let after = try await installer.read()
        #expect(after.status == .notInstalled)
        #expect(!after.offersRemoval)
        #expect(!after.leftInterruptedInstall)
    }

    /// Grok Build's edit keeps its own offer and undo.
    @MainActor
    @Test func anotherEditStaysThrough() async throws {
        let core = ScriptedCoreHost(helper: host, channel: .refused)
        let hostID = Host.ID()
        let edits = HarnessConfigEditStore()
        let grok = "/home/me/.grok/config.toml"
        await host.seedFile(grok, Data("[agent]\n".utf8))
        let editor = HarnessConfigEditor(files: core)
        guard case .change(let change) = try await editor.propose(GrokBuildProgramStatusEdit.edit(path: grok)) else {
            Issue.record("expected a change")
            return
        }
        edits.note(try await editor.apply(change), on: hostID)
        let after = await host.files[grok]?.contents
        await host.configure { $0.clearLog() }

        let refusal = try await edits.undoEditsGoingWithTheHelper(on: hostID, over: core)

        #expect(refusal == nil)
        #expect(edits.edits(on: hostID).count == 1)
        #expect(await host.files[grok]?.contents == after)
        #expect(await host.journal.isEmpty)
    }

    /// A file that refuses is no reason to keep a Helper the user wants gone. The
    /// edit stays listed, with its own Undo, and the user is told.
    @MainActor
    @Test func anEditTheFileRefusesStaysListedAndTheHelperStillGoes() async throws {
        let core = ScriptedCoreHost(helper: host, channel: .refused)
        let hostID = Host.ID()
        let edits = HarnessConfigEditStore()
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        try await appliedEdit(on: hostID, core: core, in: edits)
        await host.seedFile(Self.openCodeConfig, Data("broken {".utf8))
        let left = OSAllocatedUnfairLock<String?>(initialState: nil)

        try await installer.remove(over: try await installer.read()) {
            let refusal = try await edits.undoEditsGoingWithTheHelper(on: hostID, over: core)
            left.withLock { $0 = refusal }
        }

        #expect(left.withLock { $0 }?.contains(Self.openCodeConfig) == true)
        #expect(edits.edits(on: hostID).count == 1)
        #expect(await host.files[Self.openCodeConfig]?.contents == Data("broken {".utf8))
        #expect(await host.folders[Self.openCodeFolder] != nil)
        #expect(await host.folders[directory] == nil)
    }

    /// A step that fails stops the removal, as any step's does, with the directory there.
    @Test func aFailedUndoStopsBeforeTheDirectory() async throws {
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        await host.configure { $0.clearLog() }

        await #expect(throws: TransportError.hostFileTimedOut) {
            try await installer.remove(over: try await installer.read()) { throw TransportError.hostFileTimedOut }
        }

        #expect(await !host.journal.contains { $0.hasPrefix("removeTree") })
        #expect(await host.folders[directory] != nil)
    }

    @Test func leavesNothingBehindOnAHostItFoundEmpty() async throws {
        let foldersBefore = await host.folders
        try await installAndRemove()
        #expect(await host.filePaths().isEmpty)
        #expect(await host.folders == foldersBefore)
    }

    @Test func deletesOnlyRecordedFilesAndOnlyEmptyCreatedFolders() async throws {
        await host.seedFolder("/home/me/.config")
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        // The user's own files, in a folder the install created and one it did not.
        let mine = "/home/me/.config/systemd/user/mine.service"
        await host.seedFile(mine, Data("mine".utf8))
        let other = "/home/me/.config/other.conf"
        await host.seedFile(other, Data("other".utf8))
        await host.configure { $0.clearLog() }

        try await installer.remove(over: try await installer.read())

        #expect(await host.filePaths() == [mine, other])
        let folders = await host.folders
        // Holds the user's file, so it stays with its parents.
        #expect(folders["/home/me/.config/systemd/user"] != nil)
        #expect(folders["/home/me/.config/systemd"] != nil)
        // Created by the install and now empty.
        #expect(folders["/home/me/.config/systemd/user/default.target.wants"] == nil)
        // Not created by the install.
        #expect(folders["/home/me/.config"] != nil)
    }

    @Test func theRecordDecidesWhichFilesGo() async throws {
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        // A profile deleted since an earlier install, so no probe lists it now.
        let recorded = "/home/me/.omp/profiles/gone/agent/extensions/kevin-session.js"
        await host.seedFile(recorded, Data("recorded".utf8))
        let record = HostHelperInstallRecord(files: [recorded], folders: [])
        await host.seedFile("\(directory)/installed.json", try JSONEncoder().encode(record))

        try await installer.remove(over: try await installer.read())

        let left = await host.filePaths()
        #expect(!left.contains(recorded))
        // The record does not list it, so it is not removal's to delete.
        #expect(left.contains(ScriptedHelperHost.unit))
    }

    @Test func aFolderTheInstallDidNotCreateStaysEvenWhenEmpty() async throws {
        let existing = "/home/me/.config/systemd/user"
        await host.seedFolder(existing)
        try await installAndRemove()
        #expect(await host.folders[existing] != nil)
        #expect(await host.folders["\(existing)/default.target.wants"] == nil)
    }

    @Test func takesRegistrationsAndSeenMarksWithTheHelperDirectory() async throws {
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        await host.seedFile("\(directory)/notifications.json", Data("{}".utf8))
        await host.seedFile("\(directory)/seen/device.json", Data("{}".utf8))
        try await installer.remove(over: try await installer.read())
        #expect(await host.folders[directory] == nil)
        #expect(await !host.filePaths().contains { $0.hasPrefix(directory) })
    }

    @Test func leavesLingerAsItIs() async throws {
        try await installAndRemove()
        #expect(await host.lingerOn)
        #expect(await !host.steps.contains(.enableLinger(user: "me")))
    }

    @Test func aFolderAboveTheHelperDirectoryGoesOnceTheDirectoryHas() async throws {
        try await installAndRemove()
        let steps = await host.journal
        let tree = try #require(steps.firstIndex { $0.hasPrefix("removeTree") })
        let last = try #require(steps.lastIndex { $0.hasPrefix("removeEmptyFolders") })
        #expect(tree < last)
        #expect(steps[last].contains("/home/me/.local/share/kevin"))
        #expect(await host.folders["/home/me/.local/share/kevin"] == nil)
    }

    @Test func stopsBeforeDeletingWhenTheServiceCannotBeStopped() async throws {
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        let before = await host.filePaths()
        await host.configure { $0.systemctlFailure = "Access denied" }
        await #expect(throws: HostHelperError.stepFailed(step: "Stopping the service", detail: "Access denied")) {
            try await installer.remove(over: try await installer.read())
        }
        #expect(await host.filePaths() == before)
    }

    @Test func aHostWithNoUserManagerStillRemoves() async throws {
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        await host.configure { $0.userManagerReachable = false }
        try await installer.remove(over: try await installer.read())
        #expect(await host.filePaths().isEmpty)
        #expect(await !host.journal.contains("systemctl disable --now kevin-host-helper.service"))
    }

    @Test func aRecordThatIsGoneStillClearsHeelersOwnFiles() async throws {
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        await host.removeFile("\(directory)/installed.json")
        try await installer.remove(over: try await installer.read())
        #expect(await host.filePaths().isEmpty)
    }
}

@Suite("Host Helper extensions for Pi and Oh My Pi")
struct HostHelperExtensionTests {
    private let host = ScriptedHelperHost()
    private let bundle = HostHelperFixture.bundle()
    private let directory = ScriptedHelperHost.helperDirectory
    private var installer: HostHelperInstaller { HostHelperInstaller(host: host, bundle: { [bundle] in bundle }) }

    private static let piFile = "/home/me/.pi/agent/extensions/kevin-session.js"
    private static let ompFile = "/home/me/.omp/agent/extensions/kevin-session.js"
    private static let workFile = "/home/me/.omp/profiles/work/agent/extensions/kevin-session.js"
    private static let sideFile = "/home/me/.omp/profiles/side/agent/extensions/kevin-session.js"

    private func withProfiles() async {
        await host.seedFolder("\(ScriptedHelperHost.home)/.omp/profiles/work")
        await host.seedFolder("/home/me/.omp/profiles/side")
    }

    private func install() async throws {
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
    }

    private func record() async throws -> HostHelperInstallRecord {
        let data = try #require(await host.files["\(directory)/installed.json"]?.contents)
        return try JSONDecoder().decode(HostHelperInstallRecord.self, from: data)
    }

    @Test func asksTheHostsOwnNodeWithTheBundledScriptAndItsHome() async throws {
        _ = try await installer.read()
        let lister = try #require(bundle.files[HostHelperScript.extensionFoldersPath])
        let expected = HostHelperScript.Step.listExtensionFolders(
            node: ScriptedHelperHost.node, lister: String(decoding: lister, as: UTF8.self),
            home: ScriptedHelperHost.home)
        #expect(await host.steps.contains(expected))
    }

    @Test func theSheetListsEveryExtensionFileAndTheInstallWritesThem() async throws {
        await withProfiles()
        let before = await host.filePaths()
        let plan = try HostHelperInstallPlan(reading: try await installer.read(), bundle: bundle)
        for file in [Self.piFile, Self.ompFile, Self.workFile, Self.sideFile] {
            #expect(plan.files.contains(file), "\(file)")
        }
        try await install()
        #expect(await host.filePaths().subtracting(before) == Set(plan.files))
        let extensionText = try #require(bundle.files[HostHelperScript.extensionPath])
        for file in [Self.piFile, Self.ompFile, Self.workFile, Self.sideFile] {
            #expect(await host.files[file]?.contents == extensionText, "\(file)")
        }
    }

    @Test func theRecordListsEachFileAndEveryFolderTheInstallCreated() async throws {
        await host.seedFolder("\(ScriptedHelperHost.home)/.omp/profiles/work")
        await host.seedFolder("/home/me/.pi/agent")
        try await install()
        let record = try await record()
        for file in [Self.piFile, Self.ompFile, Self.workFile] {
            #expect(record.files.contains(file), "\(file)")
        }
        for folder in [
            "/home/me/.pi/agent/extensions", "/home/me/.omp/agent", "/home/me/.omp/agent/extensions",
            "/home/me/.omp/profiles/work/agent", "/home/me/.omp/profiles/work/agent/extensions",
        ] {
            #expect(record.folders.contains(folder), "\(folder)")
        }
        // The user's, from before the install.
        for folder in ["/home/me/.pi", "/home/me/.pi/agent", "/home/me/.omp", "/home/me/.omp/profiles/work"] {
            #expect(!record.folders.contains(folder), "\(folder)")
        }
    }

    @Test func aHostWithNeitherProgramGetsBothFoldersAndRemovalTakesThemAgain() async throws {
        let foldersBefore = await host.folders
        try await install()
        #expect(await host.files[Self.piFile] != nil)
        #expect(await host.files[Self.ompFile] != nil)
        try await installer.remove(over: try await installer.read())
        #expect(await host.filePaths().isEmpty)
        #expect(await host.folders == foldersBefore)
    }

    @Test func removalDeletesTheFilesThenOnlyCreatedFoldersThatAreNowEmpty() async throws {
        await withProfiles()
        await host.seedFolder("/home/me/.pi/agent/extensions")
        try await install()
        // Another extension of the user's, in a folder the install created.
        let mine = "/home/me/.omp/agent/extensions/mine.js"
        await host.seedFile(mine, Data("mine".utf8))
        await host.configure { $0.clearLog() }

        try await installer.remove(over: try await installer.read())

        let left = await host.filePaths()
        #expect(left == [mine])
        let folders = await host.folders
        // Holds the user's file.
        #expect(folders["/home/me/.omp/agent/extensions"] != nil)
        // Created by the install and now empty.
        #expect(folders["/home/me/.omp/profiles/work/agent"] == nil)
        // From before the install, even though empty now.
        #expect(folders["/home/me/.pi/agent/extensions"] != nil)
        #expect(folders["/home/me/.omp/profiles/work"] != nil)
        let steps = await host.journal
        let files = try #require(steps.firstIndex { $0.hasPrefix("removeFiles") && $0.contains(Self.piFile) })
        let emptied = try #require(steps.firstIndex { $0.hasPrefix("removeEmptyFolders") && $0.contains("/.omp/agent") })
        #expect(files < emptied)
    }

    @Test func aRecordThatIsGoneStillClearsTheExtensions() async throws {
        await withProfiles()
        try await install()
        await host.removeFile("\(directory)/installed.json")
        try await installer.remove(over: try await installer.read())
        #expect(await host.filePaths().isEmpty)
    }

    @Test func aProfileAddedAfterTheInstallIsOfferedARepairThatOnlyAddsIt() async throws {
        try await install()
        #expect(try await installer.read().installAction == nil)
        await host.seedFolder("\(ScriptedHelperHost.home)/.omp/profiles/work")
        await host.configure { $0.clearLog() }

        let reading = try await installer.read()
        #expect(reading.installAction == .repair)
        #expect(reading.status == .installed(version: HostHelperCompatibility.bundled, updateAvailable: false))
        _ = try await installer.install(over: reading, bundle: bundle)

        #expect(await host.files[Self.workFile] != nil)
        #expect(await !host.journal.contains("promote"))
        let record = try await record()
        #expect(record.files.contains(Self.workFile))
        #expect(record.files.contains(Self.piFile))
        #expect(try await installer.read().installAction == nil)
    }

    @Test func anExtensionFileTheUserDeletedComesBackWithARepair() async throws {
        try await install()
        await host.removeFile(Self.piFile)
        let reading = try await installer.read()
        #expect(reading.installAction == .repair)
        _ = try await installer.install(over: reading, bundle: bundle)
        #expect(await host.files[Self.piFile] != nil)
    }

    @Test func aHostThatCannotListItsFoldersIsNotInstalledOnBlindly() async throws {
        await withProfiles()
        await host.configure { $0.extensionFoldersFailure = "node: bad option" }
        let reading = try await installer.read()
        #expect(throws: HostHelperError.extensionFoldersUnreadable) {
            _ = try HostHelperInstallPlan(reading: reading, bundle: bundle)
        }
        await #expect(throws: HostHelperError.extensionFoldersUnreadable) {
            _ = try await installer.install(over: reading, bundle: bundle)
        }
        #expect(await host.writes.isEmpty)
    }

    @Test func removalWorksEvenIfTheFoldersCannotBeListed() async throws {
        await withProfiles()
        try await install()
        await host.configure { $0.extensionFoldersFailure = "node: gone" }
        try await installer.remove(over: try await installer.read())
        #expect(await host.filePaths().isEmpty)
    }

    @Test func aHostWithoutNodeIsNotAskedForFolders() async throws {
        await host.configure { $0.node = .missing }
        _ = try await installer.read()
        #expect(await !host.journal.contains("listExtensionFolders"))
    }

    @Test func theRemovalConfirmationMentionsTheExtensions() {
        #expect(HostHelperSheet.removalMessage.contains("Pi and Oh My Pi extensions"))
    }
}

@Suite("Host Helper probe of hex fields")
struct HostHelperProbeHexTests {
    private func probe(_ line: String) throws -> HostHelperProbe {
        let lines = ["n begin", "home /h", "data /h/d", "config /h/c", line, "n end"]
        return try HostHelperProbe(stdout: Data((lines.joined(separator: "\n") + "\n").utf8), nonce: "n")
    }

    @Test func hexReadsAsItsBytes() throws {
        #expect(try probe("manifest 00fFa5").manifest == Data([0x00, 0xFF, 0xA5]))
        #expect(try probe("record 7b7d").record == Data([0x7B, 0x7D]))
    }

    /// `é` is two UTF-8 bytes and one Character, so its length alone passes as hex.
    @Test(arguments: ["é", "00é", "é00", "zz", "+1", "0"])
    func whatIsNotHexReadsAsNothing(_ hex: String) throws {
        #expect(try probe("manifest \(hex)").manifest == nil)
        #expect(try probe("record \(hex)").record == nil)
    }
}

@Suite("Host Helper status by platform")
struct HostHelperPlatformTests {
    private let host = ScriptedHelperHost()
    private var installer: HostHelperInstaller { HostHelperInstaller(host: host) }

    @Test func aNativeWindowsCoreHostIsUnsupportedAndSaysWhatComesWithTheHelper() async throws {
        await host.configure { $0.platform = .nativeWindows }
        let reading = try await installer.read()
        #expect(reading.status == .unsupportedPlatform(.nativeWindows))
        #expect(reading.installAction == nil)
        #expect(!reading.offersRemoval)
        #expect(!reading.offersLinger)
        // No POSIX shell there to run anything in.
        #expect(await host.scripts.isEmpty)
        let copy = HostHelperPresentation(reading.status).detail
        #expect(copy.contains("Agent Notifications (in-app banners included)"))
        #expect(copy.contains("Live Activity"))
        #expect(copy.contains("Usage"))
        #expect(copy.contains("not available"))
        #expect(copy.contains("Host Helper"))
    }

    @Test func aLinuxHostWithoutSystemdIsOfferedNoInstall() async throws {
        await host.configure { $0.hasSystemd = false }
        let reading = try await installer.read()
        #expect(reading.status == .unsupportedPlatform(.noSystemd))
        #expect(reading.installAction == nil)
    }

    @Test func aHostWithNothingInstalledOffersTheInstall() async throws {
        let reading = try await installer.read()
        #expect(reading.status == .notInstalled)
        #expect(reading.installAction == .install)
        #expect(!reading.offersRemoval)
    }
}

/// An `installed.json` copied from stock Heeler, or restored from another Host,
/// names things this app never installed. The scripted Host only records, so
/// nothing here runs launchctl or touches a file.
@Suite("Host Helper foreign install records")
struct HostHelperForeignRecordTests {
    struct Foreign: Sendable, CustomTestStringConvertible {
        var name: String
        var isMac = false
        var files: [String] = []
        var folders: [String] = []
        var label: String?
        var testDescription: String { name }
        /// What the refusal names.
        var entry: String { label ?? files.first ?? folders.first ?? "" }
    }

    static let cases: [Foreign] = [
        Foreign(name: "stock launchd label", isMac: true, label: "dev.bybee.heeler.host-helper"),
        Foreign(name: "another label of this app's", isMac: true, label: "com.samuelreed.kevin.other"),
        Foreign(
            name: "stock property list", isMac: true,
            files: ["/Users/me/Library/LaunchAgents/dev.bybee.heeler.host-helper.plist"]),
        Foreign(name: "stock unit", files: ["/home/me/.config/systemd/user/heeler-host-helper.service"]),
        Foreign(name: "stock extension", files: ["/home/me/.pi/agent/extensions/heeler-session.js"]),
        Foreign(name: "our file name elsewhere", files: ["/home/me/Documents/kevin-session.js"]),
        Foreign(name: "another account's home", files: ["/home/other/.pi/agent/extensions/kevin-session.js"]),
        Foreign(name: "a Mac's property list on Linux", files: [ScriptedHelperHost.launchAgent]),
        Foreign(name: "any file", files: ["/etc/passwd"]),
        Foreign(name: "a path that climbs", files: ["/home/me/.pi/agent/extensions/../../../kevin-session.js"]),
        Foreign(name: "a relative path", files: ["kevin-session.js"]),
        Foreign(
            name: "no profile of this name",
            files: ["/home/me/.omp/profiles/default/agent/extensions/kevin-session.js"]),
        Foreign(name: "stock data folder", folders: ["/home/me/.local/share/heeler"]),
        Foreign(name: "a folder of the user's", folders: ["/home/me/Documents"]),
        Foreign(name: "the root", folders: ["/"]),
    ]

    private let bundle = HostHelperFixture.bundle()

    /// A Host with this app's Helper, whose record has `foreign` in it too.
    private func installed(_ foreign: Foreign) async throws -> (ScriptedHelperHost, HostHelperInstaller, String) {
        let host: ScriptedHelperHost
        if foreign.isMac {
            host = await ScriptedHelperHost.macOS()
        } else {
            host = ScriptedHelperHost()
        }
        let installer = HostHelperInstaller(host: host, bundle: { HostHelperFixture.bundle() }, healthGap: {})
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        let directory = foreign.isMac ? ScriptedHelperHost.macHelperDirectory : ScriptedHelperHost.helperDirectory
        let path = "\(directory)/installed.json"
        let written = try #require(await host.files[path]?.contents)
        var record = try JSONDecoder().decode(HostHelperInstallRecord.self, from: written)
        record.files += foreign.files
        record.folders += foreign.folders
        if let label = foreign.label { record.launchAgentLabel = label }
        for file in foreign.files where Self.canExist(file) { await host.seedFile(file, Data("theirs".utf8)) }
        for folder in foreign.folders { await host.seedFolder(folder) }
        await host.seedFile(path, try JSONEncoder().encode(record))
        await host.configure { $0.clearLog() }
        return (host, installer, directory)
    }

    private static func canExist(_ path: String) -> Bool { path.hasPrefix("/") && !path.contains("..") }

    @Test(arguments: HostHelperForeignRecordTests.cases)
    func removalDoesNothingButNameTheEntry(_ foreign: Foreign) async throws {
        let (host, installer, _) = try await installed(foreign)
        let reading = try await installer.read()
        await host.configure { $0.clearLog() }
        let before = await (host.filePaths(), host.folders)

        do {
            try await installer.remove(over: reading) { Issue.record("an edit was undone") }
            Issue.record("the removal ran")
        } catch let error as HostHelperError {
            #expect(error.message.contains(foreign.entry), "\(error.message)")
        }

        #expect(await host.journal.isEmpty)
        #expect(await host.filePaths() == before.0)
        #expect(await host.folders == before.1)
    }

    @Test(arguments: HostHelperForeignRecordTests.cases)
    func tidyingDoesNothing(_ foreign: Foreign) async throws {
        let (host, installer, directory) = try await installed(foreign)
        // An app folder gone with the record left reads as an interrupted install.
        await host.removeFolder("\(directory)/app")
        let before = await (host.filePaths(), host.folders)

        _ = try await installer.readLoadingAgent()

        #expect(await !host.journal.contains { $0.hasPrefix("tidy") })
        #expect(await host.filePaths() == before.0)
        #expect(await host.folders == before.1)
    }

    @Test(arguments: HostHelperForeignRecordTests.cases)
    func aRepairWritesOurOwnRecordAndLeavesTheirsAlone(_ foreign: Foreign) async throws {
        let (host, installer, _) = try await installed(foreign)
        let reading = try await installer.read()
        #expect(reading.installAction == .repair)

        _ = try await installer.install(over: reading, bundle: bundle)
        try await installer.remove(over: try await installer.read())

        for file in foreign.files where Self.canExist(file) {
            #expect(await host.files[file]?.contents == Data("theirs".utf8), "\(file)")
        }
        for folder in foreign.folders where folder != "/" {
            #expect(await host.folders[folder] != nil, "\(folder)")
        }
        // A bare file name also ends the paths this app writes itself.
        if foreign.label != nil || (foreign.entry.hasPrefix("/") && foreign.entry.count > 1) {
            #expect(await !host.journal.contains { $0.contains(foreign.entry) })
        }
    }

    @MainActor
    @Test func theSheetSaysWhyNothingWillBeRemoved() async throws {
        let foreign = Foreign(name: "stock extension", files: ["/home/me/.pi/agent/extensions/heeler-session.js"])
        let (host, _, _) = try await installed(foreign)
        let core = ScriptedCoreHost(helper: host, channel: .refused)
        let bundle = bundle
        let store = HostHelperStore(connect: { core.transport() }, bundle: { bundle })

        await store.refresh()
        #expect(store.detail?.contains(foreign.entry) == true)
        #expect(store.needsAttention)
        #expect(store.installAction == .repair)

        await store.remove()
        #expect(store.failure?.contains(foreign.entry) == true)
        #expect(await host.files[foreign.entry] != nil)
    }
}

/// A record that is there but cannot be checked, and a Helper folder that leads
/// into another app's. The scripted Host only records.
@Suite("Host Helper records and folders it will not change")
struct HostHelperRefusalTests {
    enum Record: String, Sendable, CaseIterable {
        case truncated, withoutFolders, ofALaterVersion, unreadable, notThisApps

        var contents: Data {
            let text =
                switch self {
                case .truncated: #"{"version":1,"files":["#
                case .withoutFolders: #"{"version":1,"files":[]}"#
                case .ofALaterVersion: #"{"version":2,"files":[],"folders":[]}"#
                case .unreadable: #"{"version":1,"files":[],"folders":[]}"#
                case .notThisApps: #"{"version":1,"files":["/etc/passwd"],"folders":[]}"#
                }
            return Data(text.utf8)
        }
    }

    private let bundle = HostHelperFixture.bundle()

    private func installed(onMac: Bool) async throws -> (ScriptedHelperHost, HostHelperInstaller, String) {
        let host: ScriptedHelperHost
        if onMac {
            host = await ScriptedHelperHost.macOS()
        } else {
            host = ScriptedHelperHost()
        }
        let installer = HostHelperInstaller(host: host, bundle: { HostHelperFixture.bundle() }, healthGap: {})
        _ = try await installer.install(over: try await installer.read(), bundle: bundle)
        await host.configure { $0.clearLog() }
        return (host, installer, onMac ? ScriptedHelperHost.macHelperDirectory : ScriptedHelperHost.helperDirectory)
    }

    private func spoil(_ record: Record, on host: ScriptedHelperHost, in directory: String) async {
        await host.seedFile("\(directory)/installed.json", record.contents)
        if record == .unreadable { await host.configure { $0.recordUnreadable = true } }
        await host.configure { $0.clearLog() }
    }

    /// What a read alone may do: look.
    private func changes(on host: ScriptedHelperHost) async -> [String] {
        await host.journal.filter { line in
            !["probe", "listExtensionFolders", "launchctl print"].contains { line.hasPrefix($0) }
        }
    }

    private func refusedRemoval(
        _ installer: HostHelperInstaller, on host: ScriptedHelperHost, naming part: String
    ) async throws {
        let reading = try await installer.read()
        await host.configure { $0.clearLog() }
        do {
            try await installer.remove(over: reading) { Issue.record("an edit was undone") }
            Issue.record("the removal ran")
        } catch let error as HostHelperError {
            #expect(error.message.contains(part), "\(error.message)")
        }
        #expect(await host.journal.isEmpty)
    }

    @Test(arguments: Record.allCases, [false, true])
    func aRecordThatCannotBeCheckedRemovesNothing(_ record: Record, onMac: Bool) async throws {
        let (host, installer, directory) = try await installed(onMac: onMac)
        await spoil(record, on: host, in: directory)
        let before = await (host.filePaths(), host.folders)

        try await refusedRemoval(installer, on: host, naming: "installed.json")

        #expect(await host.filePaths() == before.0)
        #expect(await host.folders == before.1)
    }

    @Test(arguments: Record.allCases, [false, true])
    func aRecordThatCannotBeCheckedIsNotTidiedBy(_ record: Record, onMac: Bool) async throws {
        let (host, installer, directory) = try await installed(onMac: onMac)
        await host.removeFolder("\(directory)/app")
        await spoil(record, on: host, in: directory)
        let before = await host.filePaths()

        _ = try await installer.readLoadingAgent()

        #expect(await changes(on: host).isEmpty)
        #expect(await host.filePaths() == before)
    }

    @Test(arguments: Record.allCases)
    func aRecordThatCannotBeCheckedLoadsNoAgent(_ record: Record) async throws {
        let (host, installer, directory) = try await installed(onMac: true)
        // With the app's own record, this fixture is one a read loads again.
        await host.configure { $0.agentLoaded = false }
        _ = try await installer.readLoadingAgent()
        #expect(await host.agentLoaded)

        await host.configure { $0.agentLoaded = false }
        await spoil(record, on: host, in: directory)

        let reading = try await installer.readLoadingAgent()

        #expect(reading.refusal != nil)
        #expect(await changes(on: host).isEmpty)
        #expect(await !host.agentLoaded)
    }

    @Test(arguments: Record.allCases.filter { $0 != .unreadable })
    func aRepairReplacesSuchARecord(_ record: Record) async throws {
        let (host, installer, directory) = try await installed(onMac: false)
        await spoil(record, on: host, in: directory)
        let reading = try await installer.read()
        #expect(reading.installAction == .repair)

        _ = try await installer.install(over: reading, bundle: bundle)
        try await installer.remove(over: try await installer.read())

        #expect(await host.folders[directory] == nil)
    }

    @Test(arguments: [false, true])
    func aSharedFolderIsNeverChanged(onMac: Bool) async throws {
        let (host, installer, directory) = try await installed(onMac: onMac)
        await host.configure {
            $0.helperDirectoryShared = true
            $0.agentLoaded = false
        }
        let before = await host.filePaths()

        let reading = try await installer.read()
        #expect(reading.installAction == nil)
        try await refusedRemoval(installer, on: host, naming: directory)

        await host.configure { $0.clearLog() }
        await #expect(throws: HostHelperError.self) {
            _ = try await installer.install(over: reading, bundle: bundle)
        }
        let paths = try #require(TmuxPaths(executable: "/opt/homebrew/bin/tmux", socket: "/private/tmp/tmux-501/work"))
        try await installer.writeTmuxPaths(paths, over: reading)
        _ = try await installer.readLoadingAgent()

        #expect(await changes(on: host).isEmpty)
        #expect(await host.filePaths() == before)
    }

    @Test func aSharedFolderTakesNoFirstInstall() async throws {
        let host = ScriptedHelperHost()
        await host.configure { $0.helperDirectoryShared = true }
        let installer = HostHelperInstaller(host: host, bundle: { HostHelperFixture.bundle() }, healthGap: {})
        let reading = try await installer.read()
        await host.configure { $0.clearLog() }

        await #expect(throws: HostHelperError.self) {
            _ = try await installer.install(over: reading, bundle: bundle)
        }

        #expect(await host.journal.isEmpty)
    }

    @Test func aSharedFolderInterruptedPartwayIsNotTidied() async throws {
        let (host, installer, directory) = try await installed(onMac: false)
        await host.removeFolder("\(directory)/app")
        await host.configure { $0.helperDirectoryShared = true }

        _ = try await installer.readLoadingAgent()

        #expect(await changes(on: host).isEmpty)
    }

    @MainActor
    @Test func theSheetSaysTheFolderIsShared() async throws {
        let (host, _, directory) = try await installed(onMac: false)
        await host.configure { $0.helperDirectoryShared = true }
        let core = ScriptedCoreHost(helper: host, channel: .refused)
        let bundle = bundle
        let store = HostHelperStore(connect: { core.transport() }, bundle: { bundle })

        await store.refresh()

        #expect(store.detail?.contains(directory) == true)
        #expect(store.needsAttention)
        #expect(store.installAction == nil)
    }

    /// The scripted Host runs no shell, so this holds the scripts to carrying
    /// the same test of the folder that the probe reports.
    @Test func theScriptsThatEmptyTheFolderCheckWhereItLeads() {
        let directory = ScriptedHelperHost.helperDirectory
        let steps: [HostHelperScript.Step] = [
            .probe, .removeTree(directory, keeping: ["tmux"]),
            .tidyInterruptedInstall(
                directory: directory, record: nil, quietMinutes: nil, service: .systemd(unit: ScriptedHelperHost.unit)),
        ]
        for step in steps {
            let text = HostHelperScript(step, nonce: "n").text
            #expect(text.contains("-ef"), "\(step)")
            #expect(text.contains("heeler/host-helper"), "\(step)")
        }
    }
}

/// A Helper install that stops partway picks up where it stopped (ADR 0033): the
/// staging folder is named by the manifest, each file is hashed on the Host, and
/// only what is not there already is sent.
@Suite("Host Helper resumable install")
struct HostHelperResumeTests {
    private let host = ScriptedHelperHost()
    private let bundle = HostHelperFixture.bundle()
    /// Two 40 KB files first in the manifest, so the first script holds one of them
    /// and the second the rest.
    private let split = HostHelperFixture.bundle(extraFiles: [
        "a/big1.js": Data((String(repeating: "a", count: 40_000) + "\n").utf8),
        "b/big2.js": Data((String(repeating: "b", count: 40_000) + "\n").utf8),
    ])
    private let app = "\(ScriptedHelperHost.helperDirectory)/app"
    private var installer: HostHelperInstaller { HostHelperInstaller(host: host, scriptBytes: 64 * 1_024) }
    private var staging: String { HostHelperFixture.staging(bundle) }

    private func install(
        _ bundle: HostHelperBundle? = nil, progress: @escaping @Sendable (HostHelperInstallProgress) -> Void = { _ in }
    ) async throws -> HostHelperReading {
        try await installer.install(
            over: try await installer.read(), bundle: bundle ?? self.bundle, progress: progress)
    }

    /// The link drops while the second script is sent. The shell reads a whole
    /// script before it runs any of it, so that script's files are lost together
    /// and the first script's one file has landed.
    private func interrupted() async throws {
        await host.configure { $0.dropsLinkAtUploadNamed = "push.js" }
        await #expect(throws: HostHelperError.self) { _ = try await install(split) }
        await host.configure {
            $0.dropsLinkAtUploadNamed = nil
            $0.restoreLink()
            $0.clearLog()
        }
    }

    private static let lost = [
        "b/big2.js", "extensions/extension-folders.js", "extensions/kevin-session.js", "main.js", "package.json",
        "shared/delivery/push.js", "version.json", "manifest.json",
    ]

    @Test func aStagingFolderIsNamedByTheManifestItWillInstall() async throws {
        await #expect(throws: HostHelperError.self) {
            await host.configure { $0.failUploadsNamed = "version.json" }
            _ = try await install()
        }
        let folders = await host.folders.keys.filter { $0.contains("/staging-") }
        #expect(folders.contains(staging))
        #expect(Set(folders.map { ($0 as NSString).lastPathComponent }.filter { $0.hasPrefix("staging-") }) == [
            (staging as NSString).lastPathComponent,
        ])
    }

    @Test func anInstallInterruptedAfterSomeScriptsResumesWithOnlyTheRest() async throws {
        await host.configure { $0.dropsLinkAtUploadNamed = "push.js" }
        await #expect(throws: HostHelperError.self) { _ = try await install(split) }
        let first = HostHelperFixture.staging(split)
        #expect(await host.sentInline == ["a/big1.js"])
        #expect(await host.files["\(first)/a/big1.js"] != nil)
        #expect(await host.files["\(first)/main.js"] == nil)
        await host.configure {
            $0.dropsLinkAtUploadNamed = nil
            $0.restoreLink()
            $0.clearLog()
        }

        _ = try await install(split)

        #expect(await host.sentInline == Self.lost)
        for file in split.manifest.files {
            #expect(await host.files["\(app)/\(file.path)"]?.contents == split.files[file.path], "\(file.path)")
        }
        #expect(await host.files["\(app)/manifest.json"]?.contents == split.manifestData)
        #expect(await !host.filePaths().contains { $0.contains("/staging-") })
    }

    @Test func aScriptIsAllOrNothingSoTheScriptCutShortStagesNone() async throws {
        await host.configure { $0.dropsLinkAtUploadNamed = "version.json" }
        await #expect(throws: HostHelperError.self) { _ = try await install() }
        #expect(await host.filePaths().filter { $0.contains("/staging-") }.isEmpty)
    }

    @Test func aStagedFileThatDoesNotMatchIsSentAgain() async throws {
        try await interrupted()
        await host.configure { $0.seedFile("\(HostHelperFixture.staging(split))/a/big1.js", Data("corrupt".utf8)) }

        _ = try await install(split)

        let sent = await host.sentInline
        #expect(sent.contains("a/big1.js"))
        #expect(await host.files["\(app)/a/big1.js"]?.contents == split.files["a/big1.js"])
    }

    @Test func aFileStagingHoldsThatNothingNamesDoesNotComeIntoPlace() async throws {
        try await interrupted()
        await host.configure {
            $0.seedFile("\(HostHelperFixture.staging(split))/extra.js", Data("extra".utf8))
            $0.seedFile("\(HostHelperFixture.staging(split))/main.js\(HostHelperScript.partSuffix)dead", Data("half".utf8))
        }

        _ = try await install(split)

        #expect(await host.files["\(app)/extra.js"] == nil)
        #expect(await host.files["\(app)/main.js\(HostHelperScript.partSuffix)dead"] == nil)
        #expect(await host.files["\(app)/main.js"]?.contents == split.files["main.js"])
    }

    @Test func aLinkInStagingIsRefusedAndNothingIsSentOrReplaced() async throws {
        try await interrupted()
        await host.configure {
            $0.removeFile("\(HostHelperFixture.staging(split))/a/big1.js")
            $0.linkPaths.insert("\(HostHelperFixture.staging(split))/a/big1.js")
        }

        await #expect(throws: HostHelperError.stagingForeign(path: "a/big1.js")) { _ = try await install(split) }

        #expect(await host.sentInline.isEmpty)
        #expect(await !host.journal.contains("promote"))
        #expect(await host.filePaths().filter { $0.hasPrefix("\(app)/") }.isEmpty)
        #expect(await !host.journal.contains { $0.hasPrefix("systemctl") })
    }

    @Test func aStagingFolderThatCannotBeReadWholeIsNotTrusted() async throws {
        try await interrupted()
        await host.configure { $0.stagingScanFails = true }

        await #expect(throws: HostHelperError.stagingUnreadable) { _ = try await install(split) }

        #expect(await host.sentInline.isEmpty)
        #expect(await !host.journal.contains("promote"))
    }

    @Test func aCompleteStagingLeftByAStopThatFailedIsSwitchedWithNothingSent() async throws {
        _ = try await installer.install(
            over: try await installer.read(), bundle: HostHelperFixture.bundle(version: "0.0.1"))
        await host.configure {
            $0.systemctlFailure = "Access denied"
            $0.clearLog()
        }
        await #expect(throws: HostHelperError.stepFailed(step: "Stopping the service", detail: "Access denied")) {
            _ = try await install()
        }
        await host.configure {
            $0.systemctlFailure = nil
            $0.clearLog()
        }

        _ = try await install()

        #expect(await host.sentInline.isEmpty)
        #expect(await host.copiedLocally.isEmpty)
        #expect(await host.journal.contains("promote"))
        #expect(await host.files["\(app)/version.json"]?.contents == bundle.files["version.json"])
    }

    @Test func anUpdateCopiesWhatIsUnchangedOnTheHostAndSendsTheRest() async throws {
        _ = try await installer.install(
            over: try await installer.read(), bundle: HostHelperFixture.bundle(version: "0.0.1"))
        await host.configure { $0.clearLog() }

        _ = try await install()

        #expect(await host.sentInline == ["version.json", "manifest.json"])
        #expect(
            await host.copiedLocally == [
                "extensions/extension-folders.js", "extensions/kevin-session.js", "main.js", "package.json",
                "shared/delivery/push.js",
            ])
        #expect(await host.files["\(app)/main.js"]?.contents == bundle.files["main.js"])
    }

    @Test func aFileTheHelperInPlaceNoLongerHasIsSentAfterAll() async throws {
        _ = try await installer.install(
            over: try await installer.read(), bundle: HostHelperFixture.bundle(version: "0.0.1"))
        let older = try await installer.read()
        await host.removeFile("\(app)/main.js")
        await host.configure { $0.clearLog() }

        _ = try await installer.install(over: older, bundle: bundle)

        #expect(await host.sentInline.contains("main.js"))
        #expect(await host.files["\(app)/main.js"]?.contents == bundle.files["main.js"])
    }

    @Test func manyFilesGoInAHandfulOfExecsRatherThanOneEach() async throws {
        let extra = Dictionary(uniqueKeysWithValues: (0..<90).map { ("pages/file\($0).js", Data("export const n = \($0);\n".utf8)) })
        let big = HostHelperFixture.bundle(extraFiles: extra)

        _ = try await install(big)

        let stages = await host.steps.filter {
            if case .stageFiles = $0 { true } else { false }
        }
        #expect(stages.count == 1)
        #expect(await host.writes.filter { $0.path.contains("/staging-") }.isEmpty)
        #expect(await host.files["\(app)/pages/file89.js"]?.contents == extra["pages/file89.js"])
    }

    @Test func aFileThatIsNotPlainTextGoesOverSFTPAndIsStillChecked() async throws {
        let binary = Data([0x00, 0x01, 0xFE, 0xFF])
        let mixed = HostHelperFixture.bundle(extraFiles: ["data.bin": binary])

        _ = try await install(mixed)

        #expect(
            await host.writes.map(\.path).contains(
                "\(HostHelperFixture.staging(mixed))/data.bin\(HostHelperScript.uploadSuffix)"))
        #expect(await host.sentInline.contains("data.bin") == false)
        #expect(await host.files["\(app)/data.bin"]?.contents == binary)
        #expect(await host.files["\(HostHelperFixture.staging(mixed))/data.bin\(HostHelperScript.uploadSuffix)"] == nil)
    }

    @Test func aSFTPFileThatArrivesWrongIsNeverRenamedIntoTheStagingFolder() async throws {
        let mixed = HostHelperFixture.bundle(extraFiles: ["data.bin": Data([0x00, 0x01, 0xFE, 0xFF])])
        await host.configure { $0.corruptUploadNamed = "data.bin" }

        await #expect(throws: HostHelperError.verificationFailed) { _ = try await install(mixed) }

        let staged = HostHelperFixture.staging(mixed)
        #expect(await host.files["\(staged)/data.bin"] == nil)
        #expect(await host.files["\(staged)/data.bin\(HostHelperScript.uploadSuffix)"] == nil)
        #expect(await !host.journal.contains("promote"))
    }

    @Test func stagingOfOtherManifestsGoesOnceTheSwitchHasHappened() async throws {
        let stale = "\(ScriptedHelperHost.helperDirectory)/staging-\(String(repeating: "0", count: 64))"
        await host.seedFile("\(stale)/main.js", Data("old".utf8))

        _ = try await install()

        #expect(await !host.filePaths().contains { $0.contains("/staging-") })
        #expect(await host.files["\(app)/main.js"]?.contents == bundle.files["main.js"])
    }

    @Test func staleStagingStaysWhileTheInstallThatCouldUseItFails() async throws {
        let stale = "\(ScriptedHelperHost.helperDirectory)/staging-\(String(repeating: "0", count: 64))"
        await host.seedFile("\(stale)/main.js", Data("old".utf8))
        await host.configure { $0.failUploadsNamed = "version.json" }

        await #expect(throws: HostHelperError.self) { _ = try await install() }

        #expect(await host.files["\(stale)/main.js"] != nil)
    }

    @Test func progressCountsFilesLeftDownToNone() async throws {
        let seen = OSAllocatedUnfairLock<[HostHelperInstallProgress]>(initialState: [])

        _ = try await install { progress in seen.withLock { $0.append(progress) } }

        let left = seen.withLock { $0.map(\.filesLeft) }
        #expect(left.first == bundle.manifest.files.count + 1)
        #expect(left.last == 0)
        #expect(left == left.sorted(by: >))
        #expect(seen.withLock { Set($0.map(\.total)) } == [bundle.manifest.files.count + 1])
    }

    @Test func aReadClearsStagingAnEarlierAppNamedAtRandomButKeepsOneNamedByAManifest() async throws {
        let directory = ScriptedHelperHost.helperDirectory
        await host.seedFile("\(directory)/staging-8D99F76C/main.js", Data("old".utf8))
        await host.seedFile("\(HostHelperFixture.staging(bundle))/main.js", Data("staged".utf8))

        _ = try await installer.check()

        #expect(await host.files["\(directory)/staging-8D99F76C/main.js"] == nil)
        #expect(await host.files["\(HostHelperFixture.staging(bundle))/main.js"] != nil)
    }

    @Test func aResumedInstallStartsItsProgressWithOnlyTheFilesLeft() async throws {
        try await interrupted()
        let seen = OSAllocatedUnfairLock<[HostHelperInstallProgress]>(initialState: [])

        _ = try await install(split) { progress in seen.withLock { $0.append(progress) } }

        #expect(seen.withLock { $0.first?.filesLeft } == Self.lost.count)
        #expect(seen.withLock { $0.first?.total } == split.manifest.files.count + 1)
    }

    @Test func aHostWithoutAHashToolSendsNothingAndSaysSo() async throws {
        await host.configure { $0.hashToolMissing = true }

        await #expect(throws: HostHelperError.noHashTool) { _ = try await install() }

        #expect(await host.sentInline.isEmpty)
        #expect(await !host.journal.contains("promote"))
    }

    @Test func theScriptsThatTouchStagingCheckForLinksAndOtherOwners() {
        let text = HostHelperScript(.hashTree(root: "/h/staging-x", forInstall: true), nonce: "n").text
        #expect(text.contains("! -type f ! -type d"))
        #expect(text.contains("! -user"))
        let inline = HostHelperScript.StagedFile(path: "main.js", sha256: "ab", source: .inline(Data("x\n".utf8)))
        let copy = HostHelperScript.StagedFile(path: "sub/two.js", sha256: "cd", source: .installed)
        let stage = HostHelperScript(
            .stageFiles(staging: "/h/staging-x", app: "/h/app", files: [inline, copy]), nonce: "n"
        ).text
        #expect(stage.contains("head -c 2"))
        // A copy refuses a link at the file, below it or at the folder itself,
        // and a file that is not the user's own.
        for link in ["/h/app", "/h/app/sub", "/h/app/sub/two.js"] {
            #expect(stage.contains("[ ! -h '\(link)' ]"), "\(link)")
        }
        #expect(stage.contains("[ -O '/h/app/sub/two.js' ]"))
    }

    @MainActor
    @Test func productionBundledHelperInstallsInOneCompressedBatchWithoutHealthGapBlock() async throws {
        let realBundle = try HostHelperBundle.load()
        let helper = await ScriptedHelperHost.macOS()
        let core = ScriptedCoreHost(helper: helper, channel: .refused)
        let healthGaps = OSAllocatedUnfairLock(initialState: 0)
        let store = HostHelperStore(
            connect: { core.transport() },
            bundle: { realBundle },
            healthGap: { healthGaps.withLock { $0 += 1 } })
        await store.refresh()
        await helper.configure { $0.clearLog() }

        await store.install()

        #expect(store.failure == nil)
        #expect(store.status == .installed(version: HostHelperCompatibility.bundled, updateAvailable: false))
        #expect(healthGaps.withLock { $0 } == 0)

        let steps = await helper.steps
        let stageSteps = steps.filter {
            if case .stageFiles = $0 { true } else { false }
        }
        let hashSteps = steps.filter {
            if case .hashTree = $0 { true } else { false }
        }
        #expect(stageSteps.count == 1)
        #expect(hashSteps.count == 1)
        #expect(steps.count <= 11)

        let stageScripts = await helper.scripts.filter { $0.contains("__HEELER_ARCHIVE_") }
        #expect(stageScripts.count == 1)
        let archiveScriptBytes = try #require(stageScripts.first?.utf8.count)
        #expect(archiveScriptBytes < 420_000)
    }
}
