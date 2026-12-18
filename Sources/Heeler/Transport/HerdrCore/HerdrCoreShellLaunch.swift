import Foundation

/// How Heeler reaches an agent through the user's own interactive shell on a
/// herdr-core Host (ADR 0032), so the agent gets the PATH and variables the
/// shell's startup files set, and no shell stays behind. Pure: it builds an argv
/// or a script and reads what the script prints.
///
/// `scripts/test-herdr-core-shell-launch.py` runs both through real shells.
enum HerdrCoreShellLaunch {
    /// The output was cut short or does not read as this script's.
    struct MalformedOutput: Error, Equatable {}

    struct Discovery: Equatable, Sendable {
        /// The asked-for programs the interactive shell can run.
        let executables: Set<String>
        /// The asked-for program's own words for its version, as it printed them.
        let version: String?
        /// Account aliases discovered on the Host (e.g. `claude-rush`, `claude-sigint`, `agy-sigint`).
        let aliases: [AgentAccountAlias]

        init(executables: Set<String>, version: String?, aliases: [AgentAccountAlias] = []) {
            self.executables = executables
            self.version = version
            self.aliases = aliases
        }
    }

    /// A native Windows launch goes through Windows PowerShell: always there, and
    /// the only form recorded on a Windows machine. PowerShell 7's profile is not read.
    static let windowsShell = "powershell.exe"

    /// The shell replaces itself with `program`. Each argument stays a separate
    /// argv entry, so nothing in one ever reaches the shell's command string.
    /// PowerShell does not replace itself, so there the agent is its child, each
    /// word a literal in `-Command`, and the Terminal ends when it exits.
    static func argv(
        shell: String, program: [String], cwd: String? = nil, environment: [String: String] = [:]
    ) -> [String] {
        if shell == windowsShell {
            var statements: [String] = []
            if let cwd {
                statements.append("Set-Location -LiteralPath \(PowerShellCommand.literal(cwd)) -ErrorAction Stop")
            }
            for key in environment.keys.sorted() where UsageAccountFile.isVariable(key) {
                if let value = environment[key] {
                    statements.append("$env:\(key) = \(PowerShellCommand.literal(value))")
                }
            }
            let words = program.map(PowerShellCommand.literal).joined(separator: " ")
            statements.append("& \(words)")
            statements.append("exit $LASTEXITCODE")
            return [shell, "-Command", statements.joined(separator: "; ")]
        }
        return isFish(shell)
            ? [shell, "-ic", "exec $argv[2..]", "fish"] + program
            : [shell, "-ic", "exec \"$@\"", shell] + program
    }

    /// What a POSIX launch's `argv` holds: the shell, which the Terminal's own process
    /// is while it reads its startup files, and the program its `exec` replaces it
    /// with under the same pid. Nil for any argv `argv(shell:program:)` did not build.
    static func launch(in argv: [String]) -> (shell: String, program: [String])? {
        guard argv.count > 4, let shell = argv.first, shell != windowsShell else { return nil }
        let body = isFish(shell) ? ["-ic", "exec $argv[2..]", "fish"] : ["-ic", "exec \"$@\"", shell]
        guard Array(argv[1...3]) == body else { return nil }
        return (shell, Array(argv.dropFirst(4)))
    }

    /// The name a process running `shell` goes by, as `HostProcessReader` reads it:
    /// the kernel's name on Linux, argv[0]'s last path part on macOS.
    static func processName(of shell: String) -> String {
        shell.split(separator: "/").last.map(String.init) ?? shell
    }

    /// A script for `/bin/sh`, for one bounded exec: the interactive shell looks
    /// for each program and asks one for its version in that same run. The inner
    /// script parses under POSIX shells and fish alike. Its markers start their
    /// own lines after whatever the startup files print. A child `/bin/sh` does the
    /// looking, with the PATH the startup files set: it sees no alias or function
    /// of the shell's, which the launch's `exec` could not run either.
    static func discoveryScript(
        shell: String?, executables: [String], versionOf versioned: String, nonce: String
    ) -> Data {
        let quoted = HerdrCoreLocator.quoted
        var lines = ["printf '\\n%s\\n' \(quoted(beginMarker(nonce)))"]
        func isOnPath(_ program: String) -> String {
            "/bin/sh -c 'command -v \"$1\"' sh \(quoted(program)) >/dev/null 2>&1"
        }
        for executable in executables {
            lines.append("\(isOnPath(executable)) && printf 'agent %s\\n' \(quoted(executable))")
        }
        // Discover harness account aliases (ccam allowlist + ~/.<exec>-<label> profiles
        // backed by either a PATH wrapper like claude-rush/agy-sigint or harness markers).
        // Run inside /bin/sh with the interactive shell's PATH so it parses identically
        // under bash, zsh, and fish.
        lines.append(aliasDiscoverySubshell)
        lines += [
            "printf 'version '",
            "\(isOnPath(versioned)) && \(quoted(versioned)) --version </dev/null 2>/dev/null",
            "printf '\\n%s\\n' \(quoted(endMarker(nonce)))",
            "exit 0",
        ]
        let executable = shell.map(quoted) ?? #""${SHELL:-/bin/sh}""#
        return Data("\(executable) -lic \(quoted(lines.joined(separator: "\n")))".utf8)
    }

    /// POSIX `/bin/sh` snippet invoked from the user's interactive shell (inheriting its PATH)
    /// to emit `alias <kind> <name> <exec|env> <target>` lines for harness account aliases.
    private static let aliasDiscoverySubshell: String = {
        let body = #"""
            has_ccam=0
            if [ -f "$HOME/.config/ccam/accounts" ]; then
              has_ccam=1
              while IFS= read -r raw || [ -n "$raw" ]; do
                label=$(printf '%s' "$raw" | sed 's/#.*//; s/^[[:space:]]*//; s/[[:space:]]*$//')
                [ -z "$label" ] && continue
                dir="$HOME/.claude-$label"
                [ -d "$dir" ] || continue
                cmd="claude-$label"
                if command -v "$cmd" >/dev/null 2>&1; then
                  printf 'alias claude %s exec %s\n' "$cmd" "$cmd"
                else
                  printf 'alias claude %s env %s\n' "$cmd" "$dir"
                fi
              done < "$HOME/.config/ccam/accounts"
            fi
            for kind in claude codex agy omp pi gemini grok opencode droid; do
              for dir in "$HOME/.${kind}-"*; do
                [ -d "$dir" ] || continue
                base=${dir##*/}
                label=${base#."${kind}"-}
                case "$label" in ""|*.*|*[[:space:]]*|*/*) continue ;; esac
                cmd="${kind}-${label}"
                if command -v "$cmd" >/dev/null 2>&1; then
                  printf 'alias %s %s exec %s\n' "$kind" "$cmd" "$cmd"
                else
                  marker=0
                  case "$kind" in
                    claude) [ "$has_ccam" = 0 ] && { [ -f "$dir/.claude.json" ] || [ -d "$dir/projects" ]; } && marker=1 ;;
                    codex) [ -f "$dir/auth.json" ] || [ -f "$dir/config.toml" ] || [ -d "$dir/sessions" ] && marker=1 ;;
                    omp|pi|grok) [ -d "$dir/sessions" ] && marker=1 ;;
                  esac
                  [ "$marker" = 1 ] && printf 'alias %s %s env %s\n' "$kind" "$cmd" "$dir"
                fi
              done
            done
            true
            """#
        return "/bin/sh -c \(HerdrCoreLocator.quoted(body)) 2>/dev/null"
    }()

    /// A script for `/bin/sh` that asks the program an Agent runs for its version,
    /// found as that Agent found it: with its own PATH, from its own directory, and
    /// no startup file in between, since a login shell's PATH can find another
    /// release (herdr compatibility, OpenCode on a signed-in Linux core). With no
    /// PATH it searches where `execvp` does, and with its directory gone it reads
    /// no version. Its output reads as discovery's, with the version alone.
    static func versionScript(program: String, path: String?, directory: String?, nonce: String) -> Data {
        let quoted = HerdrCoreLocator.quoted
        let end = "printf '\\n%s\\n' \(quoted(endMarker(nonce)))"
        var lines = [
            "printf '\\n%s\\n' \(quoted(beginMarker(nonce)))",
            "PATH=\(quoted(path ?? "/bin:/usr/bin")); export PATH",
        ]
        if let directory, !directory.isEmpty {
            lines.append("cd \(quoted(directory)) 2>/dev/null || { \(end); exit 0; }")
        }
        lines += [
            "printf 'version '",
            "command -v \(quoted(program)) >/dev/null 2>&1 && \(quoted(program)) --version </dev/null 2>/dev/null",
            end,
            "exit 0",
        ]
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    /// The same look through Windows PowerShell, a whole command line for one
    /// bounded exec. It loads the profile a launch's `-Command` loads, and counts every
    /// command type, since `&` runs them all. An exec can refuse a program a Terminal
    /// runs (herdr compatibility), so a version that does not come changes no listing.
    /// Nothing here has run on a Windows machine.
    static func windowsDiscoveryCommand(executables: [String], versionOf versioned: String, nonce: String) -> String {
        let literal = PowerShellCommand.literal
        let programs = executables.map(literal).joined(separator: ", ")
        return PowerShellCommand.encoded(
            """
            \(HerdrCoreLocator.windowsPrelude)
            say ''
            say \(literal(beginMarker(nonce)))
            foreach ($p in @(\(programs))) {
                if (Get-Command $p -ErrorAction SilentlyContinue) { say ('agent ' + $p) }
            }
            $v = $null
            if (Get-Command \(literal(versioned)) -ErrorAction SilentlyContinue) {
                try { $v = @($null | & \(literal(versioned)) --version 2>$null)[0] } catch { $v = $null }
            }
            say ('version ' + $v)
            say \(literal(endMarker(nonce)))
            exit 0
            """,
            loadingProfile: true)
    }

    /// Reads only what lies between the markers, which startup files never reach.
    static func parseDiscovery(stdout: Data, nonce: String) throws -> Discovery {
        let lines = stdout.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false)
            .map { String(decoding: $0, as: UTF8.self) }
        guard let begin = lines.firstIndex(of: beginMarker(nonce)),
            let end = lines.lastIndex(of: endMarker(nonce)), begin < end
        else { throw MalformedOutput() }
        var executables: Set<String> = []
        var version: String?
        var execAliases: [String: AgentAccountAlias] = [:]
        var envAliases: [String: AgentAccountAlias] = [:]
        for line in lines[(begin + 1)..<end] {
            if line.hasPrefix("agent ") {
                executables.insert(String(line.dropFirst("agent ".count)))
            } else if line.hasPrefix("alias ") {
                if let parsed = parseAliasLine(String(line.dropFirst("alias ".count))) {
                    let key = "\(parsed.kind.rawValue)|\(parsed.name.lowercased())"
                    switch parsed.mechanism {
                    case .executable:
                        execAliases[key] = parsed
                    case .configDirectory:
                        envAliases[key] = parsed
                    }
                }
            } else if version == nil, line.hasPrefix("version ") {
                let text = line.dropFirst("version ".count).trimmingCharacters(in: .whitespaces)
                version = text.isEmpty ? nil : text
            }
        }
        var aliases: [AgentAccountAlias] = Array(execAliases.values)
        for (key, alias) in envAliases where execAliases[key] == nil {
            aliases.append(alias)
        }
        aliases.sort { lhs, rhs in
            if lhs.kind.rawValue != rhs.kind.rawValue {
                return lhs.kind.rawValue < rhs.kind.rawValue
            }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        return Discovery(executables: executables, version: version, aliases: aliases)
    }

    private static func parseAliasLine(_ body: String) -> AgentAccountAlias? {
        let parts = body.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard parts.count == 4,
            let kind = SupportedAgentKind(rawValue: String(parts[0]))
        else { return nil }
        let name = String(parts[1])
        let mode = String(parts[2])
        let target = String(parts[3]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !target.isEmpty else { return nil }
        switch mode {
        case "exec":
            guard AgentAccountAlias.isSafeExecutableName(target) else { return nil }
            return AgentAccountAlias(kind: kind, name: name, mechanism: .executable(target))
        case "env":
            guard RemoteHostPath.isAbsolute(target) || target.hasPrefix("~/") else { return nil }
            return AgentAccountAlias(
                kind: kind,
                name: name,
                mechanism: .configDirectory(path: target, variable: kind.configDirectoryVariable))
        default:
            return nil
        }
    }

    private static func isFish(_ shell: String) -> Bool {
        processName(of: shell) == "fish"
    }

    private static func beginMarker(_ nonce: String) -> String { "__HEELER_AGENTS_BEGIN_\(nonce)" }
    private static func endMarker(_ nonce: String) -> String { "__HEELER_AGENTS_END_\(nonce)" }
}
