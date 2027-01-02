import Foundation
#if canImport(zlib)
import zlib
#endif

/// One exec's worth of Host Helper work (ADR 0033): the POSIX script, and the
/// step it carries out, so a scripted Host can act on the step while the script
/// itself runs against real shells in `scripts/test-host-helper-scripts.py`.
struct HostHelperScript: Sendable, Equatable {
    enum Step: Sendable, Equatable {
        /// Everything the app needs to know, in one read that changes nothing.
        case probe
        /// Only the directories the Helper's paths come from.
        case locate
        /// Runs the Helper's `extensions/extension-folders.js`, by its text since
        /// the Helper may not be on this Host yet.
        case listExtensionFolders(node: String, lister: String, home: String)
        /// Creates each folder that is missing, parents first, and says which.
        /// `privateFolder` ends at 0700 whether or not it was new.
        case makeFolders([String], privateFolder: String)
        /// Clears a previous `app` an install replaced, then makes a private
        /// staging directory and its subfolders, or finds the one a stopped install
        /// left. Other staging folders stay: one of them may be the one this
        /// install resumes. A staging folder that is a link is refused. First puts
        /// back what a `promote` that never finished replaced, and says `busy`,
        /// touching nothing, while one may still be running.
        case prepareStaging(directory: String, staging: String, folders: [String], service: Service)
        /// Each regular file's SHA-256 under `root`, but its `manifest.json`. For an
        /// install of the staging folder, its `manifest.json` too, a `foreign` line
        /// for each entry that is no plain file or folder, is another user's or is
        /// over 4 MB, and a `scan-end <status>` line after each of its
        /// `stagingScanCount` scans. Only the user's own regular files are hashed.
        /// A scan that fails, or whose output is cut at 2000 lines, has no
        /// `scan-end 0`, which the app reads as a folder it cannot trust.
        case hashTree(root: String, forInstall: Bool = false)
        /// Puts each file in staging: copied from the Helper in place, written from
        /// the script's own text, or taken from where SFTP left it; hashed where it
        /// is and renamed into its place only if the hash is the one given. Says
        /// `staged` or `mismatch` for each. The shell reads the whole script before
        /// it runs any of it, so a script cut short stages nothing.
        case stageFiles(staging: String, app: String, files: [StagedFile])
        /// Removes every staging folder in the Helper directory.
        case removeStaging(directory: String)
        /// Stops the service, moves `staging` to `app`, writes the service's file as
        /// `serviceFile` and starts it, all in one exec that a lost connection does
        /// not stop. Where an `app` was there, the new one also has to stay up, and
        /// anything that fails puts back that `app` and its service file and starts
        /// them. Ends by saying `at <phase>`, the `PromotePhase` it got to, and
        /// `rolled-back` or `rollback-failed` if it came to that.
        case promote(staging: String, app: String, service: Service, serviceFile: String)
        case systemctl([String])
        case launchctl([String])
        /// A LaunchAgent's own fields from `launchctl print`, and its exit status.
        case launchdHealth(service: String)
        /// Boots a LaunchAgent out and, once it is gone, deletes its property list
        /// in the same exec, so no read in between finds a list to load back.
        case bootOutAndRemove(service: String, propertyList: String)
        case enableLinger(user: String)
        case removeFiles([String])
        /// Removes each folder that is empty, in the order given.
        case removeEmptyFolders([String])
        case removeTree(String, keeping: [String] = [])
        /// Clears what an install that never finished left in the Helper directory
        /// and beside the files `record` names: staging folders, a previous `app`
        /// and half-written temporary files. With a record, and no Helper in place, no
        /// file it names on the Host and nothing else in the directory, the record
        /// goes too, with each of its folders that is then empty. With `quietMinutes`,
        /// anything of those written more recently may be an install still running,
        /// and the step leaves everything as it is. A `promote` that never finished
        /// is taken back first, as `prepareStaging` does.
        case tidyInterruptedInstall(
            directory: String, record: RecordedPaths?, quietMinutes: Int?, service: Service)
        /// Runs the Helper's own Usage query for a session, whose folder it makes
        /// so the Helper comes to follow that session's core. The whole answer
        /// is framed and capped, so a cut-off report can never read as complete.
        case usageQuery(
            timeZone: String, claudeLimits: Bool, codexLimits: Bool = true,
            agyLimits: Bool = true, session: String, force: Bool = false)
        /// Runs the Helper's own Usage query for a tmux server, whose stored
        /// paths live under `tmux/<socket>`, and writes `storedPaths` there when
        /// the Helper is installed so it comes to follow that server too. Makes
        /// no core session folder.
        case tmuxUsageQuery(
            timeZone: String, claudeLimits: Bool, codexLimits: Bool = true,
            agyLimits: Bool = true, socket: String, storedPaths: String? = nil, force: Bool = false)
        case refreshTmuxPaths(socket: String, storedPaths: String)
        case rexUsageQuery(
            timeZone: String, claudeLimits: Bool, codexLimits: Bool = true,
            agyLimits: Bool = true, socketPath: String? = nil, force: Bool = false)
        case refreshRexSocket(socketPath: String)
    }

    enum Service: Sendable, Equatable {
        case systemd(unit: String)
        case launchd(uid: String, propertyList: String)

        var file: String {
            switch self {
            case .systemd(let unit): unit
            case .launchd(_, let propertyList): propertyList
            }
        }
    }

    enum PromotePhase: String, Sendable {
        case stop
        case swap
        case start
        case health
    }

    /// One file for `stageFiles`.
    struct StagedFile: Sendable, Equatable {
        enum Source: Sendable, Equatable {
            /// The file of the same path in the Helper in place.
            case installed
            /// The file's bytes, which travel in the script: UTF-8 text without NUL.
            case inline(Data)
            /// The file SFTP wrote beside its place, named with `uploadSuffix`. It
            /// is taken in only if its hash matches, and removed either way.
            case uploaded
        }

        let path: String
        let sha256: String
        let source: Source

        /// Whether `data` can travel in a script's own text.
        static func canTravelInScript(_ data: Data) -> Bool {
            data.count <= inlineLimit && !data.contains(0) && String(data: data, encoding: .utf8) != nil
        }

        /// The most one file may weigh to go in a script.
        static let inlineLimit = 1_048_576
    }

    /// What an install record names, for `tidyInterruptedInstall`.
    struct RecordedPaths: Sendable, Equatable {
        var files: [String]
        /// The record's folders and the Helper directory, deepest first.
        var folders: [String]
    }

    /// The unit's name, one per SSH user.
    static let unitName = "kevin-host-helper.service"
    /// The Helper directory under the user's data home.
    static let helperDirectorySuffix = "kevin/host-helper"
    /// Where stock Heeler keeps its Helper under the same data directory.
    static let stockHelperDirectorySuffix = "heeler/host-helper"
    /// What the probe says of a Helper directory that leads elsewhere.
    static let sharedDirectoryLine = "helper-directory-shared"
    /// Where the Helper's files sit in that directory, apart from the
    /// registrations and seen marks that outlive a replacement.
    static let appFolderName = "app"
    static let manifestFileName = "manifest.json"
    static let stagingPrefix = "staging-"
    /// Emitted by `.prepareStaging` when the staging folder did not exist before
    /// `mkdir`, so the caller knows it is empty and owned by this user.
    static let stagingFreshLine = "staging-fresh"
    /// A shell pattern for the one staging folder name an install resumes: its
    /// prefix and the 64 hex digits of its manifest's SHA-256. Any other
    /// `staging-*` is what an earlier app version left, and is cleared.
    static let resumableStagingPattern = stagingPrefix + String(repeating: "[0-9a-f]", count: 64)
    /// What `stageFiles` names a file until its hash has matched.
    static let partSuffix = ".part-"
    /// Where a `promote` keeps the `app` and service file it replaces, until the
    /// new ones have stayed up. While it is there, `app` is not settled.
    static let rollbackFolderName = "rollback"
    /// How long an untouched rollback folder may still be a running `promote`'s. Its
    /// exec ends within 30 seconds, and BSD `find` rounds an age up to whole minutes.
    static let rollbackMinutes = 2
    static let rolledBackLine = "rolled-back"
    static let rollbackFailedLine = "rollback-failed"
    /// What the probe says while a `promote` may still be running.
    static let updateFinishingLine = "update-finishing"
    /// What a file sent over SFTP is named until `stageFiles` has checked it.
    static let uploadSuffix = ".upload"
    /// How many scans a `.hashTree` of an install runs, each ending in `scan-end`.
    static let stagingScanCount = 4
    /// The install record, which the Helper directory holds.
    static let recordFileName = "installed.json"
    /// What an SFTP write names its file until it renames it into place.
    static let temporarySuffix = ".tmp-"
    /// How long a leftover has to lie untouched before a read takes it for one. An
    /// install writes each file within one SFTP request's deadline of the last.
    static let quietMinutesBeforeTidying = 5
    /// What the Helper places in each folder Pi and Oh My Pi load extensions from.
    static let extensionFileName = "kevin-session.js"
    /// That folder's name in an Agent's own directory.
    static let extensionFolderName = "extensions"
    /// Beside it, where the extension keeps a Rex terminal's session, one
    /// `<pid>.json` per process (ADR 0056).
    static let rexSessionFolderName = "kevin-session"
    /// What every extension that reports inside a Rex terminal reads, so a
    /// copy without it is one from before it could.
    static let rexExtensionMark = "Rex session report format v2"
    /// That file in the Helper's tree.
    static let extensionPath = "extensions/\(extensionFileName)"
    /// The script that finds those folders, in the Helper's tree.
    static let extensionFoldersPath = "extensions/extension-folders.js"

    let step: Step
    let nonce: String
    let text: String

    init(_ step: Step, nonce: String) {
        self.step = step
        self.nonce = nonce
        text = Self.text(for: step, nonce: nonce)
    }

    /// A user unit's `systemctl` under the runtime directory a login would
    /// have, since a Host without `pam_systemd` leaves it unset. Every
    /// `systemctl --user` the app runs starts this way.
    static func systemctlCommand(_ arguments: [String]) -> String {
        let quoted = arguments.map(quote).joined(separator: " ")
        return "XDG_RUNTIME_DIR=\"${XDG_RUNTIME_DIR:-/run/user/$(id -u)}\" systemctl --user \(quoted)"
    }

    static func quote(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func text(for step: Step, nonce: String) -> String {
        let lines: [String]
        switch step {
        case .probe: lines = probe
        case .locate: lines = locations
        case .listExtensionFolders(let node, let lister, let home):
            // The script itself is this shell's stdin, so Node must not read it.
            lines = ["\(quote(node)) --input-type=module -e \(quote(lister)) \(quote(home)) </dev/null"]
        case .makeFolders(let folders, let privateFolder):
            // A function, so a failure still ends the frame and the app learns
            // which folders it would otherwise leave behind.
            lines = ["umask 077", "__h_make() {"]
                + folders.map { folder in
                    let path = quote(folder)
                    return "if [ ! -d \(path) ]; then mkdir -- \(path) || return 1; "
                        + "printf 'created %s\\n' \(path); fi"
                }
                // Paths are absolute, and BSD chmod takes no `--`.
                + ["chmod 700 \(quote(privateFolder)) || return 1", "}", "__h_make"]
        case .prepareStaging(let directory, let staging, let folders, let service):
            let dir = quote(directory)
            let folder = quote(staging)
            lines = ["LC_ALL=C; export LC_ALL", "umask 077"]
                + rollback(directory: directory, service: service, nonce: nonce) + [
                "if ! __h_recover; then printf '\(busyLine)\\n'; else",
                "rm -rf -- \(dir)/\(appFolderName).old-*",
                "if [ -h \(folder) ] || { [ -e \(folder) ] && [ ! -d \(folder) ]; }; then "
                    + "printf '%s\\n' 'The staging folder is not a plain folder.' >&2; exit 1; fi",
                "if [ ! -e \(folder) ]; then __h_fresh=1; else __h_fresh=0; fi",
                "mkdir -p -- \(([staging] + folders).map(quote).joined(separator: " ")) || exit 1",
                pickHashTool,
                "if [ -z \"$__h_sum\" ]; then printf 'hash-tool-missing\\n'; "
                    + "elif [ \"$__h_fresh\" = 1 ]; then printf '\(stagingFreshLine)\\n'; fi",
                "fi",
            ]
        case .hashTree(let root, let forInstall):
            lines = hashes(under: quote(root), forInstall: forInstall)
        case .stageFiles(let staging, let app, let files):
            lines = stageFiles(staging: staging, app: app, files: files, nonce: nonce)
        case .removeStaging(let directory):
            lines = ["rm -rf -- \(quote(directory))/\(stagingPrefix)*"]
        case .promote(let staging, let app, let service, let serviceFile):
            lines = promote(staging: staging, app: app, service: service, serviceFile: serviceFile, nonce: nonce)
        case .systemctl(let arguments):
            lines = ["LC_ALL=C; export LC_ALL", systemctlCommand(arguments)]
        case .launchctl(let arguments):
            lines = ["LC_ALL=C; export LC_ALL", "launchctl \(arguments.map(quote).joined(separator: " "))"]
        case .launchdHealth(let service):
            lines = [
                "LC_ALL=C; export LC_ALL",
                "__h_print=$(launchctl print \(quote(service)))",
                "__h_print_status=$?",
                ownFieldsOfPrint(prefix: ""),
                "(exit \"$__h_print_status\")",
            ]
        case .bootOutAndRemove(let service, let propertyList):
            let done = HostHelperLaunchAgent.bootoutDone.map(String.init).joined(separator: "|")
            lines = [
                "LC_ALL=C; export LC_ALL",
                "launchctl bootout \(quote(service))",
                "__h_bootout=$?",
                "case \"$__h_bootout\" in \(done)) rm -f -- \(quote(propertyList)) ;; esac",
                "(exit \"$__h_bootout\")",
            ]
        case .enableLinger(let user):
            // Never waits on an administrator's password: a refusal comes back.
            lines = ["LC_ALL=C; export LC_ALL", "loginctl --no-ask-password enable-linger \(quote(user))"]
        case .removeFiles(let files):
            lines = files.isEmpty ? [":"] : ["rm -f -- \(files.map(quote).joined(separator: " "))"]
        case .removeEmptyFolders(let folders):
            lines = folders.isEmpty ? [":"] : folders.map { "rmdir -- \(quote($0)) 2>/dev/null || :" }
        case .removeTree(let path, let keeping):
            if keeping.isEmpty {
                lines = ["rm -rf -- \(quote(path))"]
            } else {
                let keep = keeping.map { "! -name \(quote($0))" }.joined(separator: " ")
                lines = [
                    "if \(leadsElsewhere(directory: path)); then",
                    "  printf '%s\\n' 'The Host Helper folder leads elsewhere, so nothing was removed.' >&2",
                    "  (exit 1)",
                    "elif [ -d \(quote(path)) ]; then",
                    "  (cd \(quote(path)) && find . -mindepth 1 -maxdepth 1 \(keep) -exec rm -rf -- {} +) || exit 1",
                    "  rmdir -- \(quote(path)) 2>/dev/null || :",
                    "fi",
                ]
            }
        case .tidyInterruptedInstall(let directory, let record, let quietMinutes, let service):
            lines = ["LC_ALL=C; export LC_ALL"] + rollback(directory: directory, service: service, nonce: nonce)
                + tidy(directory: directory, record: record, quietMinutes: quietMinutes)
        case .usageQuery(let timeZone, let claudeLimits, let codexLimits, let agyLimits, let session, let force):
            lines = usageQuery(
                timeZone: timeZone, claudeLimits: claudeLimits, codexLimits: codexLimits,
                agyLimits: agyLimits, force: force, folder: "sessions", flag: "--session",
                name: session, prepare: ["  mkdir -p -- \"$__h_target\" || return 1"], nonce: nonce)
        case .tmuxUsageQuery(let timeZone, let claudeLimits, let codexLimits, let agyLimits, let socket, let storedPaths, let force):
            let prepare: [String] =
                if let storedPaths, !storedPaths.isEmpty {
                    writeStoredTmuxPaths(storedPaths, nonce: nonce, failCommand: nil)
                } else {
                    []
                }
            lines = usageQuery(
                timeZone: timeZone, claudeLimits: claudeLimits, codexLimits: codexLimits,
                agyLimits: agyLimits, force: force, folder: "tmux", flag: "--tmux",
                name: socket, prepare: prepare, nonce: nonce)
        case .refreshTmuxPaths(let socket, let storedPaths):
            lines = [
                "LC_ALL=C; export LC_ALL",
                "umask 077",
                dataHome,
                "__h_dir=\"$__h_data\"/\(quote(helperDirectorySuffix))",
                "__h_app=\"$__h_dir\"/\(quote(appFolderName))",
                "__h_target=\"$__h_dir\"/tmux/\(quote(socket))",
                "if [ -f \"$__h_app/main.js\" ] || [ -f \"$__h_target/paths.json\" ]; then",
            ] + writeStoredTmuxPaths(storedPaths, nonce: nonce, failCommand: "exit 1") + [
                "fi",
            ]
        case .rexUsageQuery(let timeZone, let claudeLimits, let codexLimits, let agyLimits, let socketPath, let force):
            var prepare = [
                "  [ -f \"$__h_app/rex/follower.js\" ] || { printf 'helper-outdated\\n'; return 0; }",
                "  mkdir -p -- \"$__h_target\" || return 1",
            ]
            if let socketPath, !socketPath.isEmpty, let stored = storedRexSocketText(path: socketPath) {
                prepare += writeStoredRexSocket(stored, nonce: nonce, failCommand: nil)
            }
            lines = usageQuery(
                timeZone: timeZone, claudeLimits: claudeLimits, codexLimits: codexLimits,
                agyLimits: agyLimits, force: force, folder: "rex", flag: "--rex",
                name: nil, prepare: prepare, nonce: nonce)
        case .refreshRexSocket(let socketPath):
            if let stored = storedRexSocketText(path: socketPath) {
                lines = [
                    "LC_ALL=C; export LC_ALL",
                    "umask 077",
                    dataHome,
                    "__h_dir=\"$__h_data\"/\(quote(helperDirectorySuffix))",
                    "__h_app=\"$__h_dir\"/\(quote(appFolderName))",
                    "__h_target=\"$__h_dir\"/rex",
                    "if [ -f \"$__h_app/main.js\" ]; then",
                ] + writeStoredRexSocket(stored, nonce: nonce, failCommand: "exit 1") + [
                    "fi",
                ]
            } else {
                lines = [":"]
            }
        }
        return (["printf '%s begin\\n' \(quote(nonce))"] + lines
            + ["__h_status=$?", "printf '%s end\\n' \(quote(nonce))", "exit \"$__h_status\""])
            .joined(separator: "\n") + "\n"
    }

    /// Application Support on a Mac, whatever `XDG_DATA_HOME` an SSH login has.
    private static let dataHome =
        "case \"$(uname -s)\" in Darwin) __h_data=\"$HOME/Library/Application Support\";; "
        + "*) case \"$XDG_DATA_HOME\" in /*) __h_data=\"$XDG_DATA_HOME\";; *) __h_data=\"$HOME/.local/share\";; esac;; esac"

    private static let locations = [
        dataHome,
        "case \"$XDG_CONFIG_HOME\" in /*) __h_config=\"$XDG_CONFIG_HOME\";; *) __h_config=\"$HOME/.config\";; esac",
        "printf 'home %s\\n' \"$HOME\"",
        "printf 'data %s\\n' \"$__h_data\"",
        "printf 'config %s\\n' \"$__h_config\"",
        "printf 'clock %s\\n' \"$(date +%s)\"",
    ]

    private static func writeStoredTmuxPaths(
        _ storedPaths: String, nonce: String, failCommand: String?
    ) -> [String] {
        let want = storedPaths.trimmingCharacters(in: .newlines)
        guard let failCommand else {
            return [
                "  if mkdir -p -- \"$__h_target\" 2>/dev/null; then",
                "    __h_paths=\"$__h_target/paths.json\"",
                "    __h_want=\(quote(want))",
                "    if [ ! -f \"$__h_paths\" ] || [ \"$(cat \"$__h_paths\" 2>/dev/null)\" != \"$__h_want\" ]; then",
                "      __h_tmp=\"$__h_paths\(temporarySuffix)\(nonce)\"",
                "      (printf '%s\\n' \"$__h_want\" > \"$__h_tmp\" && [ ! -d \"$__h_paths\" ] && mv -f -- \"$__h_tmp\" \"$__h_paths\") 2>/dev/null || rm -f -- \"$__h_tmp\" 2>/dev/null || :",
                "    fi",
                "  fi",
            ]
        }
        return [
            "  mkdir -p -- \"$__h_target\" || \(failCommand)",
            "  __h_paths=\"$__h_target/paths.json\"",
            "  __h_want=\(quote(want))",
            "  if [ ! -f \"$__h_paths\" ] || [ \"$(cat \"$__h_paths\" 2>/dev/null)\" != \"$__h_want\" ]; then",
            "    __h_tmp=\"$__h_paths\(temporarySuffix)\(nonce)\"",
            "    if printf '%s\\n' \"$__h_want\" > \"$__h_tmp\" && [ ! -d \"$__h_paths\" ] && mv -f -- \"$__h_tmp\" \"$__h_paths\"; then :; else rm -f -- \"$__h_tmp\"; \(failCommand); fi",
            "  fi",
        ]
    }

    static func storedRexSocket(_ socket: RexSocket) -> Data? {
        guard !socket.isWindowsPipe else { return nil }
        return storedRexSocketText(path: socket.path).map { Data(($0 + "\n").utf8) }
    }

    private static func storedRexSocketText(path: String) -> String? {
        guard !RexSocket.isWindowsPipeAddress(path), RemoteShellPath.isQuotableAbsolute(path), !path.hasSuffix("/")
        else { return nil }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(["socket": path]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func writeStoredRexSocket(
        _ storedSocket: String, nonce: String, failCommand: String?
    ) -> [String] {
        let want = storedSocket.trimmingCharacters(in: .newlines)
        guard let failCommand else {
            return [
                "  if mkdir -p -- \"$__h_target\" 2>/dev/null; then",
                "    __h_sock=\"$__h_target/socket.json\"",
                "    __h_want=\(quote(want))",
                "    if [ ! -f \"$__h_sock\" ] || [ \"$(cat \"$__h_sock\" 2>/dev/null)\" != \"$__h_want\" ]; then",
                "      __h_tmp=\"$__h_sock\(temporarySuffix)\(nonce)\"",
                "      (printf '%s\\n' \"$__h_want\" > \"$__h_tmp\" && [ ! -d \"$__h_sock\" ] && mv -f -- \"$__h_tmp\" \"$__h_sock\") 2>/dev/null || rm -f -- \"$__h_tmp\" 2>/dev/null || :",
                "    fi",
                "  fi",
            ]
        }
        return [
            "  mkdir -p -- \"$__h_target\" || \(failCommand)",
            "  __h_sock=\"$__h_target/socket.json\"",
            "  __h_want=\(quote(want))",
            "  if [ ! -f \"$__h_sock\" ] || [ \"$(cat \"$__h_sock\" 2>/dev/null)\" != \"$__h_want\" ]; then",
            "    __h_tmp=\"$__h_sock\(temporarySuffix)\(nonce)\"",
            "    if printf '%s\\n' \"$__h_want\" > \"$__h_tmp\" && [ ! -d \"$__h_sock\" ] && mv -f -- \"$__h_tmp\" \"$__h_sock\"; then :; else rm -f -- \"$__h_tmp\"; \(failCommand); fi",
            "  fi",
        ]
    }

    private static func usageQuery(
        timeZone: String, claudeLimits: Bool, codexLimits: Bool, agyLimits: Bool,
        force: Bool = false,
        folder: String, flag: String, name: String?,
        prepare: [String], nonce: String
    ) -> [String] {
        let missing = "printf '%s\\n' '{\"version\":1,\"runtime\":\"missing\"}'"
        let flags = claudeLimits ? " --claude-limits" : ""
        let targetFlag = name.map { "\(flag) \(quote($0))" } ?? flag
        let query = "\"$__h_app/usage-query.js\" --tz \(quote(timeZone)) \(targetFlag)\(flags)"
        let targetLine =
            if let name {
                "__h_target=\"$__h_dir\"/\(folder)/\(quote(name))"
            } else {
                "__h_target=\"$__h_dir\"/\(folder)"
            }
        var setupExtra: [String] = []
        let runRecorded: [String]
        let runService: [String]
        if codexLimits && agyLimits && !force {
            runRecorded = ["  \"$__h_node\" \(query)"]
            runService = ["      \"$__h_service_node\" \(query)"]
        } else {
            setupExtra.append("  __h_extra=''")
            if !codexLimits {
                setupExtra.append(
                    "  grep -q 'no-codex-limits' \"$__h_app/usage-query.js\" 2>/dev/null && __h_extra=\"$__h_extra --no-codex-limits\""
                )
            }
            if !agyLimits {
                setupExtra.append(
                    "  grep -q 'no-agy-limits' \"$__h_app/usage-query.js\" 2>/dev/null && __h_extra=\"$__h_extra --no-agy-limits\""
                )
            }
            if force {
                setupExtra.append(
                    "  grep -q 'force' \"$__h_app/usage-query.js\" 2>/dev/null && __h_extra=\"$__h_extra --force\""
                )
            }
            runRecorded = ["  \"$__h_node\" \(query)$__h_extra"]
            runService = ["      \"$__h_service_node\" \(query)$__h_extra"]
        }
        return [
            "LC_ALL=C; export LC_ALL",
            "umask 077",
            "(",
            "printf '%s\\n' \(quote("__HEELER_USAGE_BEGIN_\(nonce)"))",
            dataHome,
            "__h_dir=\"$__h_data\"/\(quote(helperDirectorySuffix))",
            "__h_app=\"$__h_dir\"/\(quote(appFolderName))",
            targetLine,
            nodeGoneFunction,
            "__h_usage() {",
            "  [ -f \"$__h_app/main.js\" ] || { printf 'helper-absent\\n'; return 0; }",
            "  [ -f \"$__h_app/usage-query.js\" ] || { printf 'helper-outdated\\n'; return 0; }",
        ] + prepare + [
            "  if ! IFS= read -r __h_node < \"$__h_target/runtime-node\"; then \(missing); return 0; fi 2>/dev/null",
            "  case \"$__h_node\" in /*) ;; *) \(missing); return 0 ;; esac",
        ] + setupExtra + runRecorded + [
            "  __h_result=$?",
            "  case \"$__h_result\" in 126|127) ;; *) return \"$__h_result\" ;; esac",
            // The record names the binary the Helper started on, while the
            // service can name a manager's link that now leads to another one,
            // or the Node.js a Repair chose. That one runs the query until the
            // Helper starts on it and records it: a Repair restarts the Helper,
            // while one still running on a removed binary records that binary
            // again each time it reaches the core, until its next start. A
            // service on the same lost Node.js never will. Only the query runs
            // here: the Helper starts its background refresh on the recorded
            // binary, so that refresh fails until then (ADR 0033).
            "  case \"$(uname -s)\" in",
            "  Darwin) __h_service_node=$(launchctl print \"user/$(id -u)/\(HostHelperLaunchAgent.label)\" 2>/dev/null | \(programOfPrint)) ;;",
            "  *) case \"$XDG_CONFIG_HOME\" in /*) __h_config=\"$XDG_CONFIG_HOME\";; *) __h_config=\"$HOME/.config\";; esac",
            "     __h_service_node=$(\(programOfUnit)) ;;",
            "  esac",
            "  case \"$__h_service_node\" in *\\\\*) ;; /*)",
            "    if [ \"$__h_service_node\" != \"$__h_node\" ] && [ -f \"$__h_service_node\" ] && [ -x \"$__h_service_node\" ]; then",
        ] + runService + [
            "      __h_result=$?",
            "      case \"$__h_result\" in 126|127) ;; *) return \"$__h_result\" ;; esac",
            "    fi ;;",
            "  esac",
            "  if __h_node_gone \"$__h_service_node\"; then printf '\(serviceNodeGoneLine)\\n'; else \(missing); fi",
            "  return 0",
            "}",
            "__h_usage",
            "__h_result=$?",
            "printf '\\n%s:%s\\n' \(quote("__HEELER_USAGE_END_\(nonce)")) \"$__h_result\"",
            ") | head -c 1048576",
        ]
    }

    /// What the probe and a Usage read say of a service whose Node.js has gone.
    static let serviceNodeGoneLine = "helper-node-gone"
    /// What the probe says of a Helper directory holding something an install
    /// leaves only when it stops partway.
    static let leftoverLine = "leftover"
    /// What `tidyInterruptedInstall` says when something it would remove may still
    /// be an install's, or once it has removed the record.
    static let busyLine = "busy"
    static let recordRemovedLine = "record-removed"

    private static func promote(
        staging: String, app: String, service: Service, serviceFile: String, nonce: String
    ) -> [String] {
        let directory = (app as NSString).deletingLastPathComponent
        let at = { (phase: PromotePhase) in "  __h_at=\(phase.rawValue)" }
        let delimiter = "__HEELER_SERVICE_\(nonce)"
        return ["LC_ALL=C; export LC_ALL", "umask 077", "trap '' HUP PIPE"]
            + rollback(directory: directory, service: service, nonce: nonce) + [
            "__h_staging=\(quote(staging))",
            "__h_keep() {",
            "  [ ! -f \"$__h_file\" ] || { cp -- \"$__h_file\" \"$__h_back/service.part\" "
                + "&& mv -- \"$__h_back/service.part\" \"$__h_back/service\"; }",
            "}",
            "__h_swap() {",
            "  [ -z \"$__h_kept\" ] || mv -- \"$__h_app\" \"$__h_back/app\" || return",
            "  mv -- \"$__h_staging\" \"$__h_app\" || return",
            "  cat > \"$__h_file\(temporarySuffix)\(nonce)\" <<'\(delimiter)' || return",
            serviceFile + (serviceFile.hasSuffix("\n") ? "" : "\n") + delimiter,
            "  mv -f -- \"$__h_file\(temporarySuffix)\(nonce)\" \"$__h_file\"",
            "}",
            "__h_stays_up() {",
            "  __h_seen=; __h_held=0",
            "  for __h_read in 1 2 3 4 5 6 7 8 9 10 11 12; do",
            "    sleep 1",
            "    __h_now=$(__h_pid)",
            "    case \"$__h_now\" in '' | 0 | *[!0-9]*) __h_seen=; continue ;; esac",
            "    if [ \"$__h_now\" = \"$__h_seen\" ]; then __h_held=$((__h_held + 1)); "
                + "else __h_seen=$__h_now; __h_held=1; fi",
            "    [ \"$__h_held\" -lt 5 ] || return 0",
            "  done",
            "  return 1",
            "}",
            "__h_replace() {",
            at(.swap),
            "  __h_said=",
            "  __h_swap || return",
            at(.start),
            "  __h_start || return",
            "  [ -n \"$__h_kept\" ] || return 0",
            at(.health),
            "  __h_stays_up",
            "}",
            "__h_promote() {",
            at(.stop),
            "  __h_kept=; __h_said=; __h_end=",
            // Nothing another `promote` may be moving is looked at before this.
            "  mkdir -- \"$__h_back\" && printf '' > \"$__h_back/owner-\(nonce)\" || return",
            "  [ -d \"$__h_staging\" ] || { __h_said='The staging folder has gone.'; __h_drop; return 1; }",
            "  if __h_has_app; then __h_keep || { __h_drop; return 1; }; __h_kept=1; fi",
            "  __h_stop || { __h_failed=$?; __h_drop; return \"$__h_failed\"; }",
            "  __h_replace; __h_failed=$?",
            "  if [ \"$__h_failed\" = 0 ]; then",
            "    rm -rf -- \"$__h_staging\" || :",
            "    rm -rf -- \"$__h_dir\"/\(stagingPrefix)* || :",
            "  fi",
            "  if [ \"$__h_failed\" = 0 ] || [ -z \"$__h_kept\" ]; then",
            "    __h_retire && return \"$__h_failed\"",
            "    return",
            "  fi",
            "  __h_why=$__h_said",
            "  if __h_undo; then __h_end=\(rolledBackLine); else __h_end=\(rollbackFailedLine); fi",
            "  __h_said=$__h_why",
            "  return \"$__h_failed\"",
            "}",
            // bash 3.2 puts what a dropped connection refused into the next file or
            // `$(...)`, so nothing is printed before all of it has settled.
            "__h_promote; __h_failed=$?",
            "printf 'at %s\\n' \"$__h_at\"",
            "[ -z \"$__h_end\" ] || printf '%s\\n' \"$__h_end\"",
            "[ -z \"$__h_said\" ] || printf '%s\\n' \"$__h_said\" >&2",
            "(exit \"$__h_failed\")",
        ]
    }

    /// `__h_undo` puts back what `rollback/` holds from wherever a `promote`, or an
    /// earlier undo, stopped. `__h_recover` runs it once neither can be running.
    private static func rollback(directory: String, service: Service, nonce: String) -> [String] {
        let owner = "\"$__h_back/owner-\(nonce)\""
        let retired = "\"$__h_dir/\(appFolderName).old-\(nonce)\""
        return [
            "__h_dir=\(quote(directory))",
            "__h_app=\"$__h_dir/\(appFolderName)\"",
            "__h_back=\"$__h_dir/\(rollbackFolderName)\"",
            "__h_file=\(quote(service.file))",
        ] + serviceFunctions(service) + [
            updateFinishingFunction,
            "__h_has_app() { [ -e \"$__h_app\" ] || [ -h \"$__h_app\" ]; }",
            // The commit point: any read may clear an old `app`.
            "__h_retire() { mv -- \"$__h_back\" \(retired) && rm -rf -- \(retired); }",
            "__h_drop() { [ ! -e \(owner) ] || __h_retire; }",
            "__h_undo() {",
            "  __h_stop || return",
            "  if [ -e \"$__h_back/app\" ] || [ -h \"$__h_back/app\" ]; then",
            "    rm -rf -- \"$__h_app\" && mv -- \"$__h_back/app\" \"$__h_app\" || return",
            "  fi",
            "  if [ -f \"$__h_back/service\" ]; then",
            "    cp -- \"$__h_back/service\" \"$__h_file\(temporarySuffix)\(nonce)\" "
                + "&& mv -f -- \"$__h_file\(temporarySuffix)\(nonce)\" \"$__h_file\" || return",
            "  fi",
            "  __h_started=0",
            // A first install may have stopped before it had an `app`.
            "  if __h_has_app; then __h_start; __h_started=$?; fi",
            "  __h_retire && return \"$__h_started\"",
            "}",
            // Named before its age is read, so only one of two readers renames it.
            "__h_recover() {",
            "  [ -e \"$__h_back\" ] || return 0",
            "  for __h_owner in \"$__h_back\"/owner-*; do :; done",
            "  __h_update_finishing && return 1",
            "  rmdir -- \"$__h_back\" 2>/dev/null && return 0",
            "  mv -- \"$__h_owner\" \(owner) 2>/dev/null || return 1",
            "  __h_undo",
            "  [ ! -e \"$__h_back\" ]",
            "}",
        ]
    }

    /// A failed `find` counts as an update still running.
    private static let updateFinishingFunction =
        "__h_update_finishing() { [ -e \"$__h_dir/\(rollbackFolderName)\" ] || return 1; "
        + "__h_recent=$(find \"$__h_dir/\(rollbackFolderName)\" -maxdepth 0 -mmin -\(rollbackMinutes) -print) || return 0; "
        + "[ -n \"$__h_recent\" ]; }"

    private static func serviceFunctions(_ service: Service) -> [String] {
        let hearing = { (command: String) in "  __h_said=$(\(command) 2>&1) || return" }
        switch service {
        case .systemd(let unit):
            let systemctl = { (verb: String) in systemctlCommand([verb, unitName]) }
            return [
                "__h_stop() {",
                "  [ -e \(quote(unit)) ] || return 0",
                "  __h_said=$(\(systemctl("stop")) 2>&1) && return 0",
                "  __h_code=$?",
                // systemd never read the unit file, or could not, and runs nothing of it.
                "  case $(\(systemctlCommand(["show", unitName, "-p", "LoadState", "-p", "ActiveState"])) 2>/dev/null) in",
                "  *LoadState=loaded*) ;;",
                "  *ActiveState=inactive* | *ActiveState=failed*) return 0 ;;",
                "  esac",
                "  return \"$__h_code\"",
                "}",
                "__h_start() {",
                hearing(systemctlCommand(["daemon-reload"])),
                // A unit that failed for good refuses to start until this clears it.
                "  \(systemctl("reset-failed")) >/dev/null 2>&1",
                hearing(systemctl("enable")),
                hearing(systemctl("restart")),
                "}",
                "__h_pid() { \(systemctlCommand(["show", unitName, "-p", "MainPID"])) 2>/dev/null | sed -n 's/^MainPID=//p'; }",
            ]
        case .launchd(let uid, let propertyList):
            let name = quote(HostHelperLaunchAgent.service(uid: uid))
            let done = HostHelperLaunchAgent.bootoutDone.map(String.init).joined(separator: "|")
            return [
                "__h_stop() {",
                "  __h_said=$(launchctl bootout \(name) 2>&1); __h_code=$?",
                "  case \"$__h_code\" in \(done)) return 0 ;; esac",
                "  launchctl print \(name) >/dev/null 2>&1 && return \"$__h_code\"",
                "  return 0",
                "}",
                // launchd can refuse for a moment after a `bootout`. Never
                // `kickstart`, which blocked for minutes in the VM (ADR 0033).
                "__h_start() {",
                "  for __h_wait in 1 1 0; do",
                "    __h_said=$(launchctl bootstrap \(quote(HostHelperLaunchAgent.domain(uid: uid))) "
                    + "\(quote(propertyList)) 2>&1) && return 0",
                "    __h_code=$?",
                "    sleep \"$__h_wait\"",
                "  done",
                "  return \"$__h_code\"",
                "}",
                "__h_pid() { launchctl print \(name) 2>/dev/null | sed -n 's/^\tpid = //p'; }",
            ]
        }
    }

    /// A failed `find` reads as busy, so a Host that cannot say what is recent
    /// loses nothing. A function, so that stopping early still ends the frame and
    /// the app reads `busy`.
    private static func tidy(directory: String, record: RecordedPaths?, quietMinutes: Int?) -> [String] {
        ["__h_tidy() {"] + tidyBody(directory: directory, record: record, quietMinutes: quietMinutes)
            + ["}", "__h_tidy"]
    }

    private static func tidyBody(directory: String, record: RecordedPaths?, quietMinutes: Int?) -> [String] {
        let files = record?.files ?? []
        let busy = "{ printf '\(busyLine)\\n'; return 0; }"
        let oldStaging = "for __h_old in ./\(stagingPrefix)*; do case \"$__h_old\" in ./\(resumableStagingPattern)) ;; "
            + "*) if [ -e \"$__h_old\" ] || [ -h \"$__h_old\" ]; then rm -rf -- \"$__h_old\" || return 1; fi;; esac; done"
        let leftovers = "./\(appFolderName).old-* ./\(recordFileName)\(temporarySuffix)*"
        var lines = [
            "umask 077", "if \(leadsElsewhere(directory: directory)); then return 0; fi",
            "cd \(quote(directory)) 2>/dev/null || return 0",
            "if [ -e \"$__h_back\" ]; then __h_recover || \(busy); printf '\(rolledBackLine)\\n'; fi",
        ]
        if let quietMinutes {
            let recent = "-mmin -\(quietMinutes) -print"
            lines += [
                "__h_recent=$(find . \\( -path './\(stagingPrefix)*' -o -path './\(appFolderName).old-*' "
                    + "-o -path './\(recordFileName)*' \\) \(recent)) || \(busy)",
                "[ -z \"$__h_recent\" ] || \(busy)",
            ]
            for file in files {
                let folder = quote((file as NSString).deletingLastPathComponent)
                let pattern = quote((file as NSString).lastPathComponent + temporarySuffix + "*")
                lines.append(
                    "if [ -d \(folder) ]; then __h_recent=$(find \(folder) -maxdepth 1 -name \(pattern) \(recent)) "
                        + "|| \(busy); [ -z \"$__h_recent\" ] || \(busy); fi")
            }
        }
        lines.append("rm -rf -- \(leftovers) || return 1")
        lines.append(oldStaging)
        if !files.isEmpty {
            lines.append("rm -f -- \(files.map { quote($0) + "\(temporarySuffix)*" }.joined(separator: " ")) || return 1")
        }
        guard let record else { return lines }
        let app = quote(appFolderName)
        let conditions =
            ["[ -z \"$__h_others\" ]", "[ ! -e \(app) ]", "[ ! -h \(app) ]", "[ -f \(quote(recordFileName)) ]"]
            + files.map { "[ ! -e \(quote($0)) ]" } + files.map { "[ ! -h \(quote($0)) ]" }
        return lines + [
            "__h_others=$(find . -mindepth 1 -maxdepth 1 ! -name \(quote(recordFileName)) ! -name 'tmux' "
                + "! -name '\(resumableStagingPattern)' -print) || __h_others=unread",
            "if \(conditions.joined(separator: " && ")); then",
            "rm -f -- \(quote(recordFileName)) || return 1",
            "cd /",
        ] + record.folders.map { "rmdir -- \(quote($0)) 2>/dev/null || :" } + [
            "printf '\(recordRemovedLine)\\n'",
            "fi",
            ":",
        ]
    }

    /// A shell test that is true when the Helper directory is not the app's own:
    /// a link stands at it, at `kevin` above it, or at `tmux` or `rex` inside it,
    /// or stock Heeler's directory is the same one. Takes shell words.
    private static func leadsElsewhere(parent: String, root: String, stock: String) -> String {
        "{ [ -h \(parent) ] || [ -h \(root) ] || [ -h \(root)/tmux ] || [ -h \(root)/rex ] "
            + "|| { [ -d \(root) ] && [ \(root) -ef \(stock) ]; }; }"
    }

    private static func leadsElsewhere(directory: String) -> String {
        let parent = (directory as NSString).deletingLastPathComponent
        let data = (parent as NSString).deletingLastPathComponent
        return leadsElsewhere(
            parent: quote(parent), root: quote(directory), stock: quote("\(data)/\(stockHelperDirectorySuffix)"))
    }

    /// Prints `$__h_print` without its nested dictionaries, whose values, the
    /// service's environment among them, never leave the Host.
    private static func ownFieldsOfPrint(prefix: String) -> String {
        "printf '%s\\n' \"$__h_print\" | while IFS= read -r __h_line; do "
            + "case \"$__h_line\" in \"\t\t\"*) ;; *) printf '\(prefix)%s\\n' \"$__h_line\" ;; esac; done"
    }

    /// The Node.js a loaded LaunchAgent would start next, from `launchctl print`.
    private static let programOfPrint = "sed -n 's/^\tprogram = //p'"
    /// The same from the unit as `HostHelperUnit` wrote it. `__h_node_gone` reads
    /// nothing into a path that still holds a backslash, which this does not undo.
    private static let programOfUnit =
        "sed -n 's/^ExecStart=\"\\(.*\\)\" \".*$/\\1/p' \"$__h_config/systemd/user/\(unitName)\" 2>/dev/null "
        + "| sed 's/%%/%/g; s/\\$\\$/$/g'"
    /// True for a path a service names that cannot run now.
    private static let nodeGoneFunction =
        "__h_node_gone() { case \"$1\" in *\\\\*) return 1 ;; /*) "
        + "if [ -f \"$1\" ] && [ -x \"$1\" ]; then return 1; fi; return 0 ;; esac; return 1; }"

    private static let pickHashTool =
        "if command -v sha256sum >/dev/null 2>&1; then __h_sum=sha256sum; "
        + "elif command -v shasum >/dev/null 2>&1; then __h_sum='shasum -a 256'; else __h_sum=; fi"

    /// A tree's hashes as `hash <sum> <path under root>` lines, or one
    /// `hash-tool-missing` line on a Host with neither tool. For an install, see
    /// `Step.hashTree`.
    private static func hashes(under root: String, forInstall: Bool = false) -> [String] {
        let manifest = forInstall ? "" : " ! -path \"$__h_root/\(manifestFileName)\""
        let body =
            forInstall
            ? installScans
            : "find \"$__h_root\" -type f\(manifest) -exec $__h_sum {} + 2>/dev/null "
                + "| while read -r __h_hash __h_path; do "
                + "printf 'hash %s %s\\n' \"$__h_hash\" \"${__h_path#\"$__h_root\"/}\"; done; "
        return [
            pickHashTool,
            "if [ -z \"$__h_sum\" ]; then printf 'hash-tool-missing\\n'; else "
                + "__h_root=\(root); " + body + "fi",
            ":",
        ]
    }

    /// The scans of an install's staging folder. Each runs `find` in a brace
    /// group that ends with its own status, so that a `find` that failed, or
    /// whose output `head` cut, shows as a missing or nonzero `scan-end`.
    private static let installScans: String = {
        let owner = "\"$(id -un)\""
        let foreign = [
            "\\( ! -type f ! -type d \\) -print", "! -user \(owner) -print", "-type f -size +4096k -print",
        ].map { expression in
            "{ find \"$__h_root\" \(expression); printf 'scan-end %s\\n' \"$?\"; } 2>/dev/null | head -n 2001 "
                + "| while IFS= read -r __h_path; do case \"$__h_path\" in 'scan-end '*) printf '%s\\n' \"$__h_path\";; "
                + "*) printf 'foreign %s\\n' \"${__h_path#\"$__h_root\"/}\";; esac; done; "
        }
        let hashed =
            "{ find \"$__h_root\" -type f -user \(owner) ! -size +4096k -exec $__h_sum {} +; printf 'scan-end %s\\n' \"$?\"; } 2>/dev/null "
            + "| head -n 2001 | while read -r __h_hash __h_path; do case \"$__h_hash\" in "
            + "scan-end) printf 'scan-end %s\\n' \"$__h_path\";; "
            + "*) printf 'hash %s %s\\n' \"$__h_hash\" \"${__h_path#\"$__h_root\"/}\";; esac; done; "
        return foreign.joined() + hashed
    }()

    /// A shell test that neither the folder the files are in, any folder below it
    /// down to the file's own, nor the file itself is a link.
    private static func noLinks(from root: String, to path: String) -> String {
        var current = root
        var chain = [root]
        for component in path.split(separator: "/") {
            current += "/\(component)"
            chain.append(current)
        }
        return chain.map { "[ ! -h \(quote($0)) ]" }.joined(separator: " && ")
    }

    /// The script of `stageFiles`. Each file lands under a private temp path and is
    /// renamed into place only once its hash matches. Batches of four or more files
    /// pack inline files into a gzipped POSIX ustar archive keyed by integer index
    /// and verify the entire batch in one `$__h_sum` invocation instead of forking
    /// a hash process per file. A function wraps the whole script so a truncated
    /// transfer stages nothing.
    private static func stageFiles(staging: String, app: String, files: [StagedFile], nonce: String) -> [String] {
        if files.count >= 4 {
            return stageFilesBatched(staging: staging, app: app, files: files, nonce: nonce)
        }
        var lines = [
            "umask 077",
            "__h_land() {",
            "  __h_got=$($__h_sum < \"$3\" 2>/dev/null)",
            "  __h_got=${__h_got%% *}",
            "  if [ \"$__h_got\" = \"$2\" ] && mv -f -- \"$3\" \"$4\"; then printf 'staged %s\\n' \"$1\"; "
                + "else rm -f -- \"$3\"; printf 'mismatch %s\\n' \"$1\"; fi",
            "}",
            "__h_stage_all() {",
            pickHashTool,
            "if [ -z \"$__h_sum\" ]; then printf 'hash-tool-missing\\n'; return 0; fi",
        ]
        for (index, file) in files.enumerated() {
            let target = "\(staging)/\(file.path)"
            let part = quote("\(target)\(partSuffix)\(nonce)")
            let land = { (from: String) in
                "__h_land \(quote(file.path)) \(quote(file.sha256)) \(from) \(quote(target))"
            }
            switch file.source {
            case .installed:
                let source = quote("\(app)/\(file.path)")
                lines.append(
                    "if [ -f \(source) ] && [ -O \(source) ] && \(noLinks(from: app, to: file.path)) "
                        + "&& cp -- \(source) \(part) 2>/dev/null; then "
                        + "\(land(part)); else rm -f -- \(part); printf 'mismatch %s\\n' \(quote(file.path)); fi")
            case .uploaded:
                let upload = quote("\(target)\(uploadSuffix)")
                lines.append(
                    "if [ -f \(upload) ] && [ ! -h \(upload) ]; then "
                        + "\(land(upload)); "
                        + "else rm -f -- \(upload); printf 'mismatch %s\\n' \(quote(file.path)); fi")
            case .inline(let data):
                let delimiter = "__HEELER_FILE_\(nonce)_\(index)"
                var text = String(decoding: data, as: UTF8.self)
                if !text.hasSuffix("\n") { text += "\n" }
                lines.append("cat <<'\(delimiter)' | head -c \(data.count) > \(part)")
                lines.append(text + delimiter)
                lines.append(land(part))
            }
        }
        return lines + ["}", "__h_stage_all", ":"]
    }

    private static func stageFilesBatched(
        staging: String, app: String, files: [StagedFile], nonce: String
    ) -> [String] {
        let tmp = quote("\(staging)/.batch-\(nonce)")
        var lines = [
            "umask 077",
            "__h_stage_all() {",
            pickHashTool,
            "if [ -z \"$__h_sum\" ]; then printf 'hash-tool-missing\\n'; return 0; fi",
            "__h_tmp=\(tmp)",
            "rm -rf -- \"$__h_tmp\"",
            "mkdir -p -- \"$__h_tmp\" || return 1",
        ]
        var inlineEntries: [(name: String, data: Data)] = []
        for (index, file) in files.enumerated() {
            if case .inline(let data) = file.source {
                inlineEntries.append((name: "\(index)", data: data))
            }
        }
        if !inlineEntries.isEmpty {
            let tarData = ustarArchive(entries: inlineEntries)
            let gzipped = gzipCompress(tarData)
            let payload = (gzipped ?? tarData).base64EncodedString(options: [.lineLength76Characters, .endLineWithLineFeed])
            let tarFlags = gzipped != nil ? "-xzf" : "-xf"
            let delimiter = "__HEELER_ARCHIVE_\(nonce)"
            lines.append("if base64 -d </dev/null >/dev/null 2>&1; then __h_b64='base64 -d'; else __h_b64='base64 -D'; fi")
            lines.append("$__h_b64 <<'\(delimiter)' | tar \(tarFlags) - -C \"$__h_tmp\" 2>/dev/null")
            lines.append(payload)
            lines.append(delimiter)
        }
        for (index, file) in files.enumerated() {
            let stagedItem = "\"$__h_tmp/\(index)\""
            switch file.source {
            case .inline:
                break
            case .installed:
                let source = quote("\(app)/\(file.path)")
                lines.append(
                    "if [ -f \(source) ] && [ -O \(source) ] && \(noLinks(from: app, to: file.path)) "
                        + "&& cp -- \(source) \(stagedItem) 2>/dev/null; then :; "
                        + "else printf 'mismatch %s\\n' \(quote(file.path)); fi")
            case .uploaded:
                let upload = quote("\(staging)/\(file.path)\(uploadSuffix)")
                lines.append(
                    "if [ -f \(upload) ] && [ ! -h \(upload) ] && mv -f -- \(upload) \(stagedItem) 2>/dev/null; then :; "
                        + "else rm -f -- \(upload); printf 'mismatch %s\\n' \(quote(file.path)); fi")
            }
        }
        lines.append(
            "(cd \"$__h_tmp\" && find . -maxdepth 1 -type f -exec $__h_sum {} + 2>/dev/null) "
                + "| while read -r __h_got __h_idx; do")
        lines.append("  __h_idx=${__h_idx#./}")
        lines.append("  case \"$__h_idx\" in")
        for (index, file) in files.enumerated() {
            let target = quote("\(staging)/\(file.path)")
            lines.append(
                "  \(index)) if [ \"$__h_got\" = \(quote(file.sha256)) ] && mv -f -- \"$__h_tmp/\(index)\" \(target); "
                    + "then printf 'staged %s\\n' \(quote(file.path)); else printf 'mismatch %s\\n' \(quote(file.path)); fi ;;")
        }
        lines.append("  esac")
        lines.append("done")
        lines.append("rm -rf -- \"$__h_tmp\"")
        return lines + ["}", "__h_stage_all", ":"]
    }

    private static func ustarArchive(entries: [(name: String, data: Data)]) -> Data {
        var out = Data()
        for (name, data) in entries {
            var header = [UInt8](repeating: 0, count: 512)
            let nameBytes = Array(name.utf8.prefix(100))
            header.replaceSubrange(0..<nameBytes.count, with: nameBytes)
            func writeASCII(_ text: String, at offset: Int) {
                let bytes = Array(text.utf8)
                header.replaceSubrange(offset..<(offset + bytes.count), with: bytes)
            }
            writeASCII("0000600\0", at: 100)
            writeASCII("0000000\0", at: 108)
            writeASCII("0000000\0", at: 116)
            writeASCII(String(format: "%011llo\0", UInt64(data.count)), at: 124)
            writeASCII("00000000000\0", at: 136)
            for i in 148..<156 { header[i] = 0x20 }
            header[156] = 0x30
            writeASCII("ustar\0", at: 257)
            writeASCII("00", at: 263)
            let checksum = header.reduce(0) { $0 + Int($1) }
            writeASCII(String(format: "%06o\0 ", checksum), at: 148)
            out.append(contentsOf: header)
            out.append(data)
            let remainder = data.count % 512
            if remainder != 0 {
                out.append(Data(repeating: 0, count: 512 - remainder))
            }
        }
        out.append(Data(repeating: 0, count: 1024))
        return out
    }

    private static func gzipCompress(_ data: Data) -> Data? {
        #if canImport(zlib)
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16,
            8,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else { return nil }
        defer { deflateEnd(&stream) }
        var output = Data(count: max(Int(deflateBound(&stream, uLong(data.count))) + 32, 64))
        let status: Int32 = data.withUnsafeBytes { inputPtr in
            output.withUnsafeMutableBytes { outputPtr in
                stream.next_in = UnsafeMutablePointer<Bytef>(
                    mutating: inputPtr.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(data.count)
                stream.next_out = outputPtr.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(outputPtr.count)
                return deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { return nil }
        output.count = Int(stream.total_out)
        return output
        #else
        return nil
        #endif
    }

    private static let helperParentWord =
        "\"$__h_data/\((helperDirectorySuffix as NSString).deletingLastPathComponent)\""
    private static let stockDirectoryWord = "\"$__h_data/\(stockHelperDirectorySuffix)\""

    private static let probe: [String] = [
        "LC_ALL=C; export LC_ALL",
        "__h_kernel=$(uname -s)",
        "printf 'kernel %s\\n' \"$__h_kernel\"",
        "__h_user=$(id -un)",
        "printf 'user %s\\n' \"$__h_user\"",
    ] + locations + [
        "( \(NodeToolchainProbe.nodeOnlyScript) )",
        nodeGoneFunction,
        "if [ \"$__h_kernel\" = Darwin ]; then",
        "__h_uid=$(id -u)",
        "printf 'uid %s\\n' \"$__h_uid\"",
        "if [ -f \"$HOME/Library/LaunchAgents/\(HostHelperLaunchAgent.fileName)\" ]; then printf 'launch-agent-file\\n'; fi",
        "__h_print=$(launchctl print \"user/$__h_uid/\(HostHelperLaunchAgent.label)\" 2>&1)",
        "printf 'launchd-exit %s\\n' \"$?\"",
        ownFieldsOfPrint(prefix: "launchd "),
        "__h_service_node=$(printf '%s\\n' \"$__h_print\" | \(programOfPrint))",
        "else",
        // A user who has never logged in through logind has no record to show,
        // and the file is what logind itself keeps.
        "__h_linger=$(loginctl show-user \"$__h_user\" -p Linger 2>/dev/null)",
        "case \"$__h_linger\" in Linger=yes) printf 'linger yes\\n';; Linger=no) printf 'linger no\\n';; "
            + "*) if [ -e \"/var/lib/systemd/linger/$__h_user\" ]; then printf 'linger yes\\n'; "
            + "else printf 'linger no\\n'; fi;; esac",
        "if command -v systemctl >/dev/null 2>&1; then "
            + "if __h_unit=$(\(systemctlCommand(["show", unitName, "-p", "LoadState", "-p", "ActiveState", "-p", "Result", "-p", "NRestarts"])) 2>/dev/null); then "
            + "printf '%s\\n' \"$__h_unit\" | while IFS= read -r __h_line; do printf 'unit %s\\n' \"$__h_line\"; done; "
            + "else printf 'unit-unreachable\\n'; fi; else printf 'no-systemd\\n'; fi",
        "__h_service_node=$(\(programOfUnit))",
        "fi",
        "if __h_node_gone \"$__h_service_node\"; then printf '\(serviceNodeGoneLine)\\n'; fi",
        "__h_dir=\"$__h_data/\(helperDirectorySuffix)\"",
        "__h_app=\"$__h_dir/\(appFolderName)\"",
        "__h_hex() { od -An -v -tx1 \"$1\" | tr -d ' \\n'; }",
        // A record that is there and cannot be read still prints its line.
        "if [ -f \"$__h_dir/\(recordFileName)\" ]; then printf 'record %s\\n' \"$(__h_hex \"$__h_dir/\(recordFileName)\")\"; "
            + "elif [ -e \"$__h_dir/\(recordFileName)\" ] || [ -h \"$__h_dir/\(recordFileName)\" ]; then printf 'record \\n'; fi",
        "if \(leadsElsewhere(parent: helperParentWord, root: "\"$__h_dir\"", stock: stockDirectoryWord)); then "
            + "printf '\(sharedDirectoryLine)\\n'; fi",
        updateFinishingFunction,
        "if __h_update_finishing; then printf '\(updateFinishingLine)\\n'; fi",
        "for __h_left in \"$__h_dir\"/\(rollbackFolderName) \"$__h_dir\"/\(stagingPrefix)* \"$__h_dir\"/\(appFolderName).old-* "
            + "\"$__h_dir\"/\(recordFileName)\(temporarySuffix)*; do "
            + "case \"$__h_left\" in \"$__h_dir\"/\(resumableStagingPattern)) continue;; esac; "
            + "if [ -e \"$__h_left\" ] || [ -h \"$__h_left\" ]; then printf '\(leftoverLine)\\n'; break; fi; done",
        "if [ -e \"$__h_app\" ]; then printf 'app-present\\n'; "
            + "if [ -f \"$__h_app/\(manifestFileName)\" ]; then printf 'manifest %s\\n' \"$(__h_hex \"$__h_app/\(manifestFileName)\")\"; fi; fi",
        "if [ -d \"$__h_app\" ]; then",
    ] + hashes(under: "\"$__h_app\"") + [
        "fi",
    ]
}

/// What registers the Helper's service on a Host.
enum HostHelperServiceManager: Sendable, Equatable {
    case systemd
    case launchd
}

/// The service's state: a user unit's as `systemctl show` gives it, or a
/// LaunchAgent's as `launchctl print` does.
struct HostHelperHealth: Sendable, Equatable {
    var loadState: String
    var activeState: String
    var result: String
    var restarts: Int
    /// Nil under systemd.
    var launchd: Launchd?

    /// What only launchd's answer has. In a VM of macOS 26.5 launchd reported no
    /// failed state in the longest watch, about five minutes, and one read could
    /// catch a run about to die (ADR 0033).
    struct Launchd: Sendable, Equatable {
        var pid: Int?
        /// Whether two reads over ten seconds apart found one run. Nil until asked.
        var staysRunning: Bool?
    }

    static let launchdNotFound = "not-found"
    /// What `launchctl print` exits with for a label the domain does not hold.
    static let launchctlNotLoadedStatus: Int32 = 113

    /// Running, or between two runs of a restart that may yet work. On launchd,
    /// the moment before a run counts too, unless two reads have said otherwise.
    var isUp: Bool {
        if let launchd {
            return launchd.staysRunning ?? (activeState == "running" || activeState == "xpcproxy")
        }
        return activeState == "active" || activeState == "activating" || activeState == "reloading"
    }
    var isLoaded: Bool { loadState == "loaded" }

    init(loadState: String, activeState: String, result: String, restarts: Int, launchd: Launchd? = nil) {
        self.loadState = loadState
        self.activeState = activeState
        self.result = result
        self.restarts = restarts
        self.launchd = launchd
    }

    /// One read of `launchctl print`. Only the service's own fields count: its
    /// nested dictionaries carry a `state` of their own, one tab deeper.
    init(launchctlPrint text: String, exitStatus: Int32) {
        var fields: [String: String] = [:]
        for line in text.split(separator: "\n") where line.hasPrefix("\t") && !line.hasPrefix("\t\t") {
            guard let separator = line.range(of: " = ") else { continue }
            fields[String(line[line.index(after: line.startIndex)..<separator.lowerBound])] =
                String(line[separator.upperBound...])
        }
        let state = exitStatus == 0 ? fields["state"] : nil
        let runs = Int(fields["runs"] ?? "") ?? 0
        let result: String
        if let signal = fields["last terminating signal"] {
            result = "signal \(signal)"
        } else if let code = fields["last exit code"], code != "(never exited)" {
            result = "exit \(code)"
        } else if exitStatus != 0, exitStatus != Self.launchctlNotLoadedStatus {
            result = "launchctl exit \(exitStatus)"
        } else {
            result = ""
        }
        self.init(
            loadState: exitStatus == Self.launchctlNotLoadedStatus ? Self.launchdNotFound : (state == nil ? "unknown" : "loaded"),
            activeState: state ?? "inactive",
            result: result,
            restarts: max(runs, 1) - 1,
            launchd: Launchd(pid: Int(fields["pid"] ?? "")))
    }

    /// Whether this read and a later one are both running, as the same process.
    func isSameRun(as later: HostHelperHealth) -> Bool {
        guard activeState == "running", later.activeState == "running", let pid = launchd?.pid else { return false }
        return pid == later.launchd?.pid
    }
}

/// What a probe found. Nothing here has been interpreted yet.
struct HostHelperProbe: Sendable, Equatable {
    enum Node: Sendable, Equatable {
        case found(path: String)
        case tooOld(version: String)
        case missing
    }

    var kernel = ""
    var user = ""
    /// Only a Mac's probe says, for naming launchd's domain.
    var uid = ""
    var locations: Locations
    var node = Node.missing
    var lingerOn = false
    var hasSystemd = true
    /// Nil when systemd's user manager could not be reached.
    var health: HostHelperHealth?
    /// Whether the LaunchAgent's property list is in the user's LaunchAgents folder.
    var launchAgentFilePresent = false
    /// The Node.js the service names cannot run now. A process already running on
    /// it carries on, so nothing else about the service shows this.
    var serviceNodeGone = false
    var appPresent = false
    var manifest: Data?
    var record: Data?
    /// The probe saw an `installed.json`, whether or not it could read it.
    var recordPresent = false
    var hasRecord: Bool { recordPresent || record != nil }
    /// The Helper directory leads somewhere else, or is stock Heeler's too.
    var helperDirectoryShared = false
    /// Something only an install stopped partway leaves is in the Helper directory.
    var leftovers = false
    /// Another exec may still be replacing the Helper, so none of this is settled.
    var updateFinishing = false
    var hashToolMissing = false
    var hashes: [String: String] = [:]
    /// Nil when nothing asked, or the Host could not say.
    var extensionFolders: [ExtensionFolder]?

    struct Locations: Sendable, Equatable {
        var home: String
        var dataHome: String
        var configHome: String
        /// The Host's own clock, in epoch seconds, read in the same exec.
        var macEpoch: Int?
    }

    /// A folder Pi or Oh My Pi loads extensions from, which need not exist yet.
    struct ExtensionFolder: Decodable, Sendable, Equatable {
        var path: String
        /// Whether Heeler's extension is in it.
        var installed: Bool
    }

    struct Unreadable: Error, Equatable {}

    /// The word this file's script tests `uname -s` against. It stays a literal
    /// because scripts/test-host-helper-scripts.py compiles this file without the locator.
    var manager: HostHelperServiceManager { kernel == "Darwin" ? .launchd : .systemd }

    /// Reads the bytes between the script's markers, so shell startup output
    /// around them is ignored.
    static func framedLines(stdout: Data, nonce: String) throws -> [String] {
        let lines = String(decoding: stdout, as: UTF8.self).split(separator: "\n", omittingEmptySubsequences: false)
        guard let begin = lines.lastIndex(of: "\(nonce) begin"[...]),
            let end = lines[begin...].lastIndex(of: "\(nonce) end"[...])
        else { throw Unreadable() }
        return lines[(begin + 1)..<end].map(String.init)
    }

    static func parseLocations(_ lines: [String]) throws -> Locations {
        var home: String?
        var data: String?
        var config: String?
        var clock: Int?
        for line in lines {
            let (key, value) = split(line)
            switch key {
            case "home": home = value
            case "data": data = value
            case "config": config = value
            case "clock": clock = Int(value)
            default: break
            }
        }
        guard let home, let data, let config, home.hasPrefix("/"), data.hasPrefix("/"), config.hasPrefix("/")
        else { throw Unreadable() }
        return Locations(home: home, dataHome: data, configHome: config, macEpoch: clock)
    }

    init(locations: Locations) {
        self.locations = locations
    }

    init(stdout: Data, nonce: String) throws {
        let lines = try Self.framedLines(stdout: stdout, nonce: nonce)
        self.init(locations: try Self.parseLocations(lines))
        var unit: [String: String] = [:]
        var unitReachable = false
        var launchdExit: Int32?
        var launchdLines: [String] = []
        for line in lines {
            let (key, value) = Self.split(line)
            switch key {
            case "kernel": kernel = value
            case "user": user = value
            case "uid": uid = value
            case "launch-agent-file": launchAgentFilePresent = true
            case "launchd-exit": launchdExit = Int32(value)
            case "launchd": launchdLines.append(value)
            case "node": node = .found(path: value)
            case "node-old": node = .tooOld(version: value)
            case "node-missing": node = .missing
            case "linger": lingerOn = value == "yes"
            case "no-systemd": hasSystemd = false
            case "unit":
                unitReachable = true
                let pair = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                if pair.count == 2 { unit[String(pair[0])] = String(pair[1]) }
            case HostHelperScript.serviceNodeGoneLine: serviceNodeGone = true
            case "app-present": appPresent = true
            case "manifest": manifest = Self.bytes(hex: value)
            case "record":
                recordPresent = true
                record = Self.bytes(hex: value)
            case HostHelperScript.sharedDirectoryLine: helperDirectoryShared = true
            case HostHelperScript.leftoverLine: leftovers = true
            case HostHelperScript.updateFinishingLine: updateFinishing = true
            case "hash-tool-missing": hashToolMissing = true
            case "hash":
                let pair = value.split(separator: " ", maxSplits: 1)
                if pair.count == 2 { hashes[String(pair[1])] = String(pair[0]) }
            default: break
            }
        }
        if unitReachable {
            health = HostHelperHealth(
                loadState: unit["LoadState"] ?? "",
                activeState: unit["ActiveState"] ?? "",
                result: unit["Result"] ?? "",
                restarts: Int(unit["NRestarts"] ?? "") ?? 0)
        }
        if let launchdExit {
            health = HostHelperHealth(
                launchctlPrint: launchdLines.joined(separator: "\n"), exitStatus: launchdExit)
        }
    }

    private static func split(_ line: String) -> (key: String, value: String) {
        guard let space = line.firstIndex(of: " ") else { return (line, "") }
        return (String(line[..<space]), String(line[line.index(after: space)...]))
    }

    private static func bytes(hex: String) -> Data? {
        // Counted in bytes: the Host chooses this text, so it need not be ASCII.
        let digits = Array(hex.utf8)
        guard digits.count.isMultiple(of: 2) else { return nil }
        var data = Data(capacity: digits.count / 2)
        for index in stride(from: 0, to: digits.count, by: 2) {
            guard let high = Character(UnicodeScalar(digits[index])).hexDigitValue,
                let low = Character(UnicodeScalar(digits[index + 1])).hexDigitValue
            else { return nil }
            data.append(UInt8(high << 4 | low))
        }
        return data
    }

    /// The JSON line of a `.listExtensionFolders` run.
    static func parseExtensionFolders(stdout: Data, nonce: String) throws -> [ExtensionFolder] {
        struct Listing: Decodable { let folders: [ExtensionFolder] }
        let line = try framedLines(stdout: stdout, nonce: nonce).first { $0.hasPrefix("{") }
        guard let line, let listing = try? JSONDecoder().decode(Listing.self, from: Data(line.utf8)),
            listing.folders.allSatisfy({ $0.path.hasPrefix("/") })
        else { throw Unreadable() }
        return listing.folders
    }

    /// What a `.hashTree` run of an install's staging folder found.
    struct StagingTree: Equatable, Sendable {
        var hashes: [String: String]
        var foreign: [String]
        /// The status each scan ended with, in the order the lines came.
        var scanStatuses: [String]

        static let fresh = StagingTree(
            hashes: [:], foreign: [],
            scanStatuses: Array(repeating: "0", count: HostHelperScript.stagingScanCount))

        /// Every scan ran to its end and succeeded, so nothing was cut off or
        /// unreadable.
        var isComplete: Bool {
            scanStatuses.count == HostHelperScript.stagingScanCount && scanStatuses.allSatisfy { $0 == "0" }
        }
    }

    /// The hashes and the `foreign` lines of a `.hashTree` run for an install;
    /// nil when the Host cannot hash.
    static func parseStagingTree(stdout: Data, nonce: String) throws -> StagingTree? {
        guard let hashes = try parseHashes(stdout: stdout, nonce: nonce) else { return nil }
        var foreign: [String] = []
        var statuses: [String] = []
        for line in try framedLines(stdout: stdout, nonce: nonce) {
            let (key, value) = split(line)
            if key == "foreign" { foreign.append(value) }
            if key == "scan-end" { statuses.append(value) }
        }
        return StagingTree(hashes: hashes, foreign: foreign, scanStatuses: statuses)
    }

    /// What a `.stageFiles` run said of each file: `staged` or `mismatch`.
    struct StagedFiles: Equatable, Sendable {
        var staged: Set<String>
        var mismatched: Set<String>
    }

    /// Nil when the Host cannot hash.
    static func parseStagedFiles(stdout: Data, nonce: String) throws -> StagedFiles? {
        var result = StagedFiles(staged: [], mismatched: [])
        for line in try framedLines(stdout: stdout, nonce: nonce) {
            let (key, value) = split(line)
            switch key {
            case "hash-tool-missing": return nil
            case "staged": result.staged.insert(value)
            case "mismatch": result.mismatched.insert(value)
            default: break
            }
        }
        return result
    }

    /// `hash <sum> <path>` lines of a `.hashTree` run.
    static func parseHashes(stdout: Data, nonce: String) throws -> [String: String]? {
        var hashes: [String: String] = [:]
        for line in try framedLines(stdout: stdout, nonce: nonce) {
            let (key, value) = split(line)
            if key == "hash-tool-missing" { return nil }
            guard key == "hash" else { continue }
            let pair = value.split(separator: " ", maxSplits: 1)
            if pair.count == 2 { hashes[String(pair[1])] = String(pair[0]) }
        }
        return hashes
    }
}

/// The Helper as a LaunchAgent (ADR 0033): one per SSH user, in `user/<uid>`, the
/// only domain a plain SSH exec could use with or without a desktop login in a VM
/// of macOS 26.5. There that domain refused a property list without
/// `LimitLoadToSessionType`.
enum HostHelperLaunchAgent {
    static let label = AppIdentity.qualified("host-helper")
    static let fileName = "\(label).plist"
    /// Beside the Helper's other files, and not in the `app` folder an update replaces.
    static let logFileName = "helper.log"
    /// In a VM of macOS 26.5, launchd's minimum runtime was ten seconds and a run
    /// that died sooner was not restarted before it had passed, so two reads this
    /// far apart should not meet the same pid in a Helper that dies at start (ADR 0033).
    static let healthGap = Duration.seconds(11)
    /// `bootout`'s answers for stopped now, or nothing to stop. A VM of macOS 26.5
    /// answered 3 for a label it did not hold. 113, `launchctl print`'s answer for
    /// that, was not seen here, and can only mean the same.
    static let bootoutDone: [Int32] = [0, 3, HostHelperHealth.launchctlNotLoadedStatus]

    static func domain(uid: String) -> String { "user/\(uid)" }
    static func service(uid: String) -> String { "\(domain(uid: uid))/\(label)" }

    /// Node.js by its absolute path, as launchd's `PATH` holds only system directories.
    static func propertyList(nodePath: String, mainPath: String, logPath: String) throws -> Data {
        let list: [String: Any] = [
            "Label": label,
            "ProgramArguments": [nodePath, mainPath],
            "KeepAlive": true,
            "RunAtLoad": true,
            "LimitLoadToSessionType": "Background",
            "StandardOutPath": logPath,
            "StandardErrorPath": logPath,
        ]
        return try PropertyListSerialization.data(fromPropertyList: list, format: .xml, options: 0)
    }
}

/// The user unit: the absolute Node.js path, because a user unit's `PATH` holds
/// only system directories, and a restart whenever it stops. A Helper that
/// cannot even start, for example after Node.js moved, hits the start limit
/// within seconds and ends failed for good, which Host detail shows.
enum HostHelperUnit {
    static func text(nodePath: String, mainPath: String) -> String {
        """
        [Unit]
        Description=Heeler Host Helper
        StartLimitIntervalSec=10
        StartLimitBurst=5

        [Service]
        ExecStart=\(argument(nodePath)) \(argument(mainPath))
        Restart=always
        RestartSec=1

        [Install]
        WantedBy=default.target

        """
    }

    /// A word of `ExecStart`: systemd's own quoting, and `%` and `$` escaped
    /// because it would expand them.
    private static func argument(_ word: String) -> String {
        let escaped = word
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "%", with: "%%")
            .replacingOccurrences(of: "$", with: "$$")
        return "\"\(escaped)\""
    }
}
