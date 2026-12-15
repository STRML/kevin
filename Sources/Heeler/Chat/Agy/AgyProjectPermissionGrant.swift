import Foundation

/// Infers clean, project-scoped Antigravity CLI permission rules (`command(...)`,
/// `write_file(...)`, `mcp(...)`) from a permission prompt and updates
/// `~/.gemini/config/projects/<id>.json` so `agy` and `agy-sigint` pick them up
/// automatically via `agy-project-flag`.
enum AgyProjectPermissionRule {
    struct Suggestion: Hashable, Sendable {
        /// One or more `agy` permission grant strings, e.g. `["command(make test-app)"]`.
        let rules: [String]
        /// Short human label for picker chips, e.g. `make test-app`.
        let label: String
        /// True when the suggestion fell back to the exact command string (e.g. inline `-c` script or destructive tool).
        let isExactFallback: Bool

        var displayRuleText: String {
            rules.joined(separator: "\n")
        }
    }

    struct Inference: Hashable, Sendable {
        let primary: Suggestion
        let alternatives: [Suggestion]

        var allSuggestions: [Suggestion] {
            [primary] + alternatives
        }
    }

    // MARK: - Public inference entry point

    /// Derives the smart default rule(s) and optional broader/narrower alternatives
    /// for an Antigravity CLI permission dialog. Returns nil for non-permission dialogs
    /// (questions, trust prompts, plans) or when no safe rule can be inferred.
    static func infer(
        for dialog: BlockedDialog,
        request: ChatPendingRequest? = nil,
        agentDirectory: String? = nil,
        projectRoot: String? = nil
    ) -> Inference? {
        guard dialog.program == .agy else { return nil }
        switch dialog.kind {
        case .agyCommand:
            if dialog.subject.toolName == "plan" { return nil }
            if dialog.subject.toolName == "call_mcp_tool" {
                let raw = BlockedRequestMatch.agyRequest(on: dialog, call: request)
                return inferMCP(raw)
            }
            let raw = BlockedRequestMatch.agyRequest(on: dialog, call: request)
            return inferCommand(raw)
        case .agySubagentApproval:
            guard let command = dialog.subject.command, !command.isEmpty else { return nil }
            return inferCommand(command)
        case .agyFileEdit, .agyFileCreate:
            let rawPath = BlockedRequestMatch.agyRequest(on: dialog, call: request)
            return inferFileAccess(rawPath, ruleKind: "write_file", agentDirectory: agentDirectory, projectRoot: projectRoot)
        case .agyFileAccess:
            let rawPath = BlockedRequestMatch.agyRequest(on: dialog, call: request)
            let ruleKind = Self.fileAccessRuleKind(for: dialog.subject.toolName)
            return inferFileAccess(rawPath, ruleKind: ruleKind, agentDirectory: agentDirectory, projectRoot: projectRoot)
        case .agyQuestion, .agyWorkspaceTrust:
            return nil
        default:
            return nil
        }
    }

    /// Parses user-edited rule text into normalized, non-empty `agy` grant rules.
    /// Bare command strings (without a `kind(...)` wrapper) are wrapped in `defaultWrapper`.
    static func normalizeEditedRules(_ text: String, defaultWrapper: String = "command") -> [String] {
        let lines = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var seen: Set<String> = []
        var result: [String] = []
        for line in lines {
            guard !line.contains("…") else { continue }
            let normalized: String
            if isKnownRuleFormat(line) {
                normalized = line
            } else {
                normalized = "\(defaultWrapper)(\(line))"
            }
            if seen.insert(normalized).inserted {
                result.append(normalized)
            }
        }
        return result
    }

    private enum PersistentScope {
        case projectPersist
        case inConversation
    }

    /// Returns the 1-based option ordinal for `agy`'s project-scoped persist option
    /// (`Persist to <project>`, never `Persist to settings.json`) ONLY when that
    /// option's quoted target is at least as specific as the rule(s) being saved.
    /// Selecting it triggers `agy`'s own in-process permission reload.
    static func safeProjectPersistOptionOrdinal(in dialog: BlockedDialog, for rules: [String]) -> Int? {
        safePersistentOptionOrdinal(in: dialog, for: rules, scope: .projectPersist)
    }

    /// Returns the 1-based option ordinal for `agy`'s in-conversation persistent approval
    /// ONLY when that option's quoted target is at least as specific as the rule(s)
    /// being saved (never broader, and never `Persist to settings.json`).
    static func safeInConversationOptionOrdinal(in dialog: BlockedDialog, for rules: [String]) -> Int? {
        safePersistentOptionOrdinal(in: dialog, for: rules, scope: .inConversation)
    }

    /// True when `ordinal` selects `agy`'s own `(Persist to <project>)` option and the rule(s)
    /// Kevin is saving differ from the single exact target `agy` will write (for example,
    /// Kevin inferred a broader clean subcommand prefix or multiple rules). In that case,
    /// re-merging Kevin's rules after `agy` handles the keypress guarantees `agy`'s own
    /// project-file write cannot clobber Kevin's saved rule(s).
    static func needsPostPersistMerge(ordinal: Int, in dialog: BlockedDialog, for rules: [String]) -> Bool {
        guard let option = dialog.option(ordinal), option.role == .approvePersistent else { return false }
        let lowered = option.label.lowercased()
        guard lowered.contains("persist to "), !lowered.contains("settings.json") else { return false }
        guard rules.count == 1, let rule = rules.first, let agyPrefix = extractQuotedPrefix(from: option.label) else {
            return true
        }
        switch dialog.kind {
        case .agyCommand where dialog.subject.toolName == "call_mcp_tool":
            return unwrapRule(rule, kind: "mcp") != agyPrefix
        case .agyFileEdit, .agyFileCreate, .agyFileAccess:
            let saved = unwrapRule(rule, kind: "write_file") ?? unwrapRule(rule, kind: "read_file")
            return saved.map(normalizePath) != normalizePath(agyPrefix)
        default:
            return unwrapRule(rule, kind: "command") != agyPrefix
        }
    }

    private static func safePersistentOptionOrdinal(
        in dialog: BlockedDialog,
        for rules: [String],
        scope: PersistentScope
    ) -> Int? {
        guard !rules.isEmpty else { return nil }
        for option in dialog.options where option.role == .approvePersistent {
            let lowered = option.label.lowercased()
            guard !lowered.contains("settings.json") else { continue }
            switch scope {
            case .projectPersist:
                guard lowered.contains("persist to ") else { continue }
            case .inConversation:
                guard lowered.contains("in this conversation") || lowered.contains("for this conversation") else {
                    continue
                }
            }
            guard let agyPrefix = extractQuotedPrefix(from: option.label),
                  !agyPrefix.isEmpty,
                  !agyPrefix.contains("…")
            else {
                continue
            }
            if isAgyPrefixCovered(agyPrefix, by: rules, in: dialog) {
                return option.ordinal
            }
        }
        return nil
    }

    private static func isAgyPrefixCovered(_ agyPrefix: String, by rules: [String], in dialog: BlockedDialog) -> Bool {
        switch dialog.kind {
        case .agyCommand where dialog.subject.toolName == "call_mcp_tool":
            let savedMCP = rules.compactMap { unwrapRule($0, kind: "mcp") }
            return savedMCP.contains { saved in
                if agyPrefix == saved { return true }
                if saved.hasSuffix("/*") {
                    return agyPrefix.hasPrefix(String(saved.dropLast()))
                }
                return agyPrefix.hasPrefix(saved + "/")
            }
        case .agyFileEdit, .agyFileCreate, .agyFileAccess:
            let normalizedAgy = normalizePath(agyPrefix)
            let savedPaths = rules.compactMap { unwrapRule($0, kind: "write_file") ?? unwrapRule($0, kind: "read_file") }
                .map(normalizePath)
            return savedPaths.contains { saved in
                normalizedAgy == saved || normalizedAgy.hasPrefix(saved + "/")
            }
        case .agyCommand where dialog.subject.toolName == nil, .agySubagentApproval:
            let savedCommands = rules.compactMap { unwrapRule($0, kind: "command") }
            return savedCommands.contains { saved in
                agyPrefix == saved
                    || agyPrefix.hasPrefix(saved + " ")
                    || agyPrefix.hasPrefix(saved + "/")
            }
        default:
            return false
        }
    }

    // MARK: - Command inference

    static func inferCommand(_ rawCommand: String) -> Inference? {
        let trimmed = rawCommand.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let segments = splitShellSegments(trimmed)
        guard !segments.isEmpty else { return nil }

        // Filter out directory-change / shell-setup boilerplate (`cd ... &&`, `export ...`, `set ...`)
        // and read-only pipe filters (`| tail`, `| head`, `| jq`, `| grep`) when real commands exist.
        var candidateSegments: [ShellSegment] = []
        for segment in segments {
            let tokens = stripLeadingEnvAndRedirections(segment.tokens)
            guard let first = tokens.first else { continue }
            let base = commandBasename(first)
            if Self.setupBoilerplateCommands.contains(base) { continue }
            if segment.precededByPipe, Self.pipeFilterCommands.contains(base) { continue }
            candidateSegments.append(ShellSegment(tokens: tokens, precededByPipe: segment.precededByPipe))
        }

        // If every segment was filtered (e.g. a standalone `cd` or `tail`), keep the first non-empty segment.
        if candidateSegments.isEmpty {
            for segment in segments {
                let tokens = stripLeadingEnvAndRedirections(segment.tokens)
                if !tokens.isEmpty {
                    candidateSegments.append(ShellSegment(tokens: tokens, precededByPipe: segment.precededByPipe))
                    break
                }
            }
        }
        guard !candidateSegments.isEmpty else { return nil }

        // When a compound command mixes real commands with trivial utilities (`echo`, `sleep`, `pwd`),
        // prefer only the non-trivial commands so we don't emit unnecessary rules for `echo done`.
        let nonTrivial = candidateSegments.filter { seg in
            guard let first = seg.tokens.first else { return false }
            return !Self.trivialUtilityCommands.contains(commandBasename(first))
        }
        let targetSegments = nonTrivial.isEmpty ? [candidateSegments[0]] : nonTrivial

        var primaryRules: [String] = []
        var primaryLabels: [String] = []
        var sawExactFallback = false
        var singleSegmentAlternatives: [Suggestion] = []

        for (index, segment) in targetSegments.enumerated() {
            guard let inferred = inferSingleCommand(tokens: segment.tokens) else { continue }
            for rule in inferred.primary.rules where !primaryRules.contains(rule) {
                primaryRules.append(rule)
            }
            if !primaryLabels.contains(inferred.primary.label) {
                primaryLabels.append(inferred.primary.label)
            }
            if inferred.primary.isExactFallback {
                sawExactFallback = true
            }
            if index == 0, targetSegments.count == 1 {
                singleSegmentAlternatives = inferred.alternatives
            }
            if primaryRules.count >= 4 { break }
        }

        guard !primaryRules.isEmpty else { return nil }

        let primary = Suggestion(
            rules: primaryRules,
            label: primaryLabels.joined(separator: " && "),
            isExactFallback: sawExactFallback)

        var alternatives: [Suggestion] = []
        var seenRuleSets: Set<[String]> = [primary.rules]

        for alt in singleSegmentAlternatives {
            if seenRuleSets.insert(alt.rules).inserted {
                alternatives.append(alt)
            }
        }

        // Offer the full single command as an exact alternative if it wasn't truncated and differs from primary.
        if !trimmed.contains("…"), targetSegments.count == 1 {
            let exactClean = stripLeadingEnvAndRedirections(targetSegments[0].tokens)
                .map(\.raw)
                .joined(separator: " ")
            if !exactClean.isEmpty {
                let exactRule = ["command(\(exactClean))"]
                if seenRuleSets.insert(exactRule).inserted {
                    alternatives.append(
                        Suggestion(rules: exactRule, label: String(localized: "Exact command"), isExactFallback: true))
                }
            }
        }

        return Inference(primary: primary, alternatives: alternatives)
    }

    private static func inferSingleCommand(tokens: [ShellToken]) -> Inference? {
        guard let first = tokens.first, !first.raw.isEmpty, !first.raw.contains("…") else { return nil }

        let executable = first.unquoted
        let base = commandBasename(first)

        // Never drop `sudo`: recurse on the inner command and re-prefix `sudo`.
        if base == "sudo" {
            let afterSudo = dropSudoFlags(Array(tokens.dropFirst()))
            guard let inner = inferSingleCommand(tokens: afterSudo),
                let innerPrefix = inner.primary.rules.first.flatMap({ unwrapRule($0, kind: "command") })
            else {
                return exactSuggestion(for: tokens)
            }
            let prefix = "\(executable) \(innerPrefix)"
            let primary = Suggestion(rules: ["command(\(prefix))"], label: prefix, isExactFallback: inner.primary.isExactFallback)
            let alts = inner.alternatives.compactMap { alt -> Suggestion? in
                guard let p = alt.rules.first.flatMap({ unwrapRule($0, kind: "command") }) else { return nil }
                let full = "\(executable) \(p)"
                return Suggestion(rules: ["command(\(full))"], label: full, isExactFallback: alt.isExactFallback)
            }
            return Inference(primary: primary, alternatives: alts)
        }

        // Destructive or eval-like commands: never reduce to a bare binary name.
        if Self.destructiveOrEvalCommands.contains(base) {
            return exactSuggestion(for: tokens)
        }

        // Shell / script interpreters (`bash`, `python3`, `node`, `ruby`, ...).
        if Self.scriptInterpreters.contains(base) {
            return inferInterpreterCommand(tokens: tokens, executable: executable, base: base)
        }

        // `make` (optional `-C <dir>` / `-f <file>`, plus target, stripping `VAR=val`).
        if base == "make" || base == "gmake" {
            return inferMakeCommand(tokens: tokens, executable: executable)
        }

        // `git` (preserve `-C <dir>` and 1- or 2-level subcommands).
        if base == "git" {
            return inferGitCommand(tokens: tokens, executable: executable)
        }

        // `ssh` (preserve leading flags + host, drop volatile remote command).
        if base == "ssh" {
            return inferSSHCommand(tokens: tokens, executable: executable)
        }

        // `nix` (`nix run <ref>`, `nix build`, `nix flake check`).
        if base == "nix" {
            return inferNixCommand(tokens: tokens, executable: executable)
        }

        // `npm`, `pnpm`, `yarn`, `bun`, `npx`, `bunx`.
        if Self.jsPackageManagers.contains(base) {
            return inferJSPackageManager(tokens: tokens, executable: executable, base: base)
        }

        // `uv run <tool>`, `poetry run <tool>`, `bundle exec <tool>`, `xcrun <tool> [subcmd]`.
        if Self.runnerCLIs.contains(base) {
            return inferRunnerCLI(tokens: tokens, executable: executable, base: base)
        }

        // Multi-level subcommand CLIs (`gh`, `asc`, `docker`, `podman`, `az`, `aws`, `gcloud`, `swarm`, `swift`, ...).
        if let maxDepth = Self.subcommandCLIDepth[base] {
            return inferSubcommandCLI(tokens: tokens, executable: executable, base: base, maxDepth: maxDepth)
        }

        // Direct script or path invocation (`/path/to/script.sh ...`, `./scripts/foo.py ...`).
        if executable.contains("/") {
            let primary = Suggestion(rules: ["command(\(executable))"], label: executable, isExactFallback: false)
            var alts: [Suggestion] = []
            // If it's a script inside a dedicated scripts folder, offer the folder prefix as a broader alternative.
            if executable.hasPrefix("/"), let dirPrefix = directoryPrefixForScript(executable) {
                alts.append(Suggestion(rules: ["command(\(dirPrefix))"], label: dirPrefix, isExactFallback: false))
            }
            return Inference(primary: primary, alternatives: alts)
        }

        // Generic CLI: binary name only (avoid capturing positional filenames/arguments).
        let primary = Suggestion(rules: ["command(\(executable))"], label: executable, isExactFallback: false)
        return Inference(primary: primary, alternatives: [])
    }

    private static func inferInterpreterCommand(
        tokens: [ShellToken], executable: String, base: String
    ) -> Inference? {
        var idx = 1
        var kept: [String] = [executable]

        while idx < tokens.count {
            let tok = tokens[idx]
            let val = tok.unquoted

            // Inline code flags (`-c`, `-e`, `--eval`, `-lc`, `-ec`) -> never strip down to `bash -c`!
            if isInlineCodeFlag(val, interpreter: base) {
                return exactSuggestion(for: tokens)
            }

            // `python3 -m <module> [subcmd]`
            if (base.hasPrefix("python")) && val == "-m", idx + 1 < tokens.count {
                let module = tokens[idx + 1]
                guard !module.raw.contains("…") else { return nil }
                kept.append("-m")
                kept.append(module.unquoted)
                // Keep subcommand for module runners like `python3 -m pip install`.
                if Self.pythonSubcommandModules.contains(module.unquoted),
                    idx + 2 < tokens.count,
                    isPlainSubcommandToken(tokens[idx + 2])
                {
                    let withSub = (kept + [tokens[idx + 2].unquoted]).joined(separator: " ")
                    let withoutSub = kept.joined(separator: " ")
                    return Inference(
                        primary: Suggestion(rules: ["command(\(withSub))"], label: withSub, isExactFallback: false),
                        alternatives: [Suggestion(rules: ["command(\(withoutSub))"], label: withoutSub, isExactFallback: false)])
                }
                let prefix = kept.joined(separator: " ")
                return Inference(
                    primary: Suggestion(rules: ["command(\(prefix))"], label: prefix, isExactFallback: false),
                    alternatives: [])
            }

            if val == "--" {
                idx += 1
                break
            }
            if val.hasPrefix("-") {
                kept.append(tok.raw)
                // Flags taking an argument like `bash -o pipefail`.
                if val == "-o" || val == "+o", idx + 1 < tokens.count {
                    kept.append(tokens[idx + 1].raw)
                    idx += 2
                    continue
                }
                idx += 1
                continue
            }

            // First non-flag token is the script path.
            guard !tok.raw.contains("…") else { return nil }
            kept.append(tok.unquoted)
            let prefix = kept.joined(separator: " ")
            var alts: [Suggestion] = []
            if tok.unquoted.hasPrefix("/"), let dirPrefix = directoryPrefixForScript(tok.unquoted) {
                let dirRule = (kept.dropLast() + [dirPrefix]).joined(separator: " ")
                alts.append(Suggestion(rules: ["command(\(dirRule))"], label: dirRule, isExactFallback: false))
            }
            return Inference(
                primary: Suggestion(rules: ["command(\(prefix))"], label: prefix, isExactFallback: false),
                alternatives: alts)
        }

        // Bare interpreter invocation with no script (e.g. `node --version`): keep exact rather than whitelisting bare `bash`.
        return exactSuggestion(for: tokens)
    }

    private static func inferMakeCommand(tokens: [ShellToken], executable: String) -> Inference? {
        var idx = 1
        var kept: [String] = [executable]
        var foundTarget = false

        while idx < tokens.count {
            let tok = tokens[idx]
            let val = tok.unquoted
            if val == "-C" || val == "-f" || val == "--directory" || val == "--file" {
                if idx + 1 < tokens.count, !tokens[idx + 1].raw.contains("…") {
                    kept.append(val)
                    kept.append(tokens[idx + 1].raw)
                    idx += 2
                    continue
                }
                break
            }
            if val.hasPrefix("-") {
                // Skip simple flags like `-j8`, `-s`, `-k` before target? No: agy prefix-matches literally,
                // so stop before flags if we haven't kept them, or keep leading short flags before the target.
                kept.append(tok.raw)
                idx += 1
                continue
            }
            if isEnvAssignment(val) {
                // `make BUILD=88 archive` -> skip leading variable overrides? Actually prefix match requires
                // matching the literal prefix, so stop before `VAR=val` if it precedes the target!
                break
            }
            if !tok.raw.contains("…") {
                kept.append(val)
                foundTarget = true
            }
            break
        }

        let prefix = kept.joined(separator: " ")
        let primary = Suggestion(rules: ["command(\(prefix))"], label: prefix, isExactFallback: false)
        var alts: [Suggestion] = []
        if foundTarget, prefix != executable {
            alts.append(Suggestion(rules: ["command(\(executable))"], label: executable, isExactFallback: false))
        }
        return Inference(primary: primary, alternatives: alts)
    }

    private static func inferGitCommand(tokens: [ShellToken], executable: String) -> Inference? {
        var idx = 1
        var kept: [String] = [executable]
        var repoScopedPrefix: String?

        while idx < tokens.count {
            let tok = tokens[idx]
            let val = tok.unquoted
            if val == "-C" || val == "--git-dir" || val == "--work-tree" || val == "-c" {
                if idx + 1 < tokens.count, !tokens[idx + 1].raw.contains("…") {
                    kept.append(val)
                    kept.append(tokens[idx + 1].raw)
                    if val == "-C" {
                        repoScopedPrefix = kept.joined(separator: " ")
                    }
                    idx += 2
                    continue
                }
                break
            }
            if val.hasPrefix("-") {
                kept.append(tok.raw)
                idx += 1
                continue
            }
            // First non-flag token is the git subcommand (`status`, `commit`, `worktree`, `push`, ...).
            guard !tok.raw.contains("…") else { break }
            kept.append(val)
            idx += 1
            // Two-level git subcommands (`git worktree add`, `git remote set-url`, `git stash pop`).
            if Self.twoLevelGitSubcommands.contains(val),
                idx < tokens.count,
                isPlainSubcommandToken(tokens[idx])
            {
                kept.append(tokens[idx].unquoted)
            }
            break
        }

        let prefix = kept.joined(separator: " ")
        let primary = Suggestion(rules: ["command(\(prefix))"], label: prefix, isExactFallback: false)
        var alts: [Suggestion] = []
        if let repoScopedPrefix, repoScopedPrefix != prefix {
            alts.append(Suggestion(rules: ["command(\(repoScopedPrefix))"], label: repoScopedPrefix, isExactFallback: false))
        }
        if prefix != executable {
            alts.append(Suggestion(rules: ["command(\(executable))"], label: executable, isExactFallback: false))
        }
        return Inference(primary: primary, alternatives: alts)
    }

    private static func inferSSHCommand(tokens: [ShellToken], executable: String) -> Inference? {
        var idx = 1
        var kept: [String] = [executable]
        var hostToken: String?

        // Flags in ssh that consume the next argument.
        let valueFlags: Set<String> = [
            "-b", "-c", "-D", "-E", "-e", "-F", "-I", "-i", "-J", "-L", "-l",
            "-m", "-O", "-o", "-p", "-Q", "-R", "-S", "-W", "-w",
        ]

        while idx < tokens.count {
            let tok = tokens[idx]
            let val = tok.unquoted
            if val == "--" {
                idx += 1
                if idx < tokens.count, !tokens[idx].raw.contains("…") {
                    kept.append(val)
                    kept.append(tokens[idx].raw)
                    hostToken = tokens[idx].unquoted
                    idx += 1
                }
                break
            }
            if valueFlags.contains(val), idx + 1 < tokens.count {
                guard !tokens[idx + 1].raw.contains("…") else { break }
                kept.append(val)
                kept.append(tokens[idx + 1].raw)
                idx += 2
                continue
            }
            if val.hasPrefix("-") {
                kept.append(tok.raw)
                idx += 1
                continue
            }
            guard !tok.raw.contains("…") else { break }
            kept.append(tok.raw)
            hostToken = val
            idx += 1
            break
        }

        guard hostToken != nil else {
            return exactSuggestion(for: tokens)
        }

        let hostPrefix = kept.joined(separator: " ")
        let primary = Suggestion(rules: ["command(\(hostPrefix))"], label: hostPrefix, isExactFallback: false)
        var alts: [Suggestion] = []

        // If the remote command starts with a clean script invocation like `'bash ~/bench/queue-status.sh ...'`,
        // offer a narrower remote-script prefix matching Sam's `local-llm.json` pattern.
        if idx < tokens.count {
            let remoteRaw = tokens[idx...].map(\.raw).joined(separator: " ")
            if let remoteScriptPrefix = inferSSHRemotePrefix(remoteRaw: remoteRaw) {
                let narrowed = "\(hostPrefix) \(remoteScriptPrefix)"
                if !narrowed.contains("…") {
                    alts.append(Suggestion(rules: ["command(\(narrowed))"], label: narrowed, isExactFallback: false))
                }
            }
        }
        return Inference(primary: primary, alternatives: alts)
    }

    private static func inferSSHRemotePrefix(remoteRaw: String) -> String? {
        let trimmed = remoteRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return nil }
        let quote: Character? =
            (trimmed.first == "'" && trimmed.last == "'") ? "'"
            : (trimmed.first == "\"" && trimmed.last == "\"") ? "\""
            : nil
        let inner = quote != nil ? String(trimmed.dropFirst().dropLast()) : trimmed
        let innerTokens = tokenizeShell(inner)
        guard let first = innerTokens.first else { return nil }
        let base = commandBasename(first)
        if Self.scriptInterpreters.contains(base), innerTokens.count >= 2 {
            let script = innerTokens[1].unquoted
            guard !script.hasPrefix("-"), !script.contains("…") else { return nil }
            let prefix = "\(first.unquoted) \(script)"
            // Open quote without closing quote matches `agy` prefix-match rules in `local-llm.json`
            // (e.g. `command(ssh -n studio1 'bash ~/bench/queue-status.sh)`).
            return quote.map { "\($0)\(prefix)" } ?? prefix
        }
        return nil
    }

    private static func inferNixCommand(tokens: [ShellToken], executable: String) -> Inference? {
        guard tokens.count >= 2, isPlainSubcommandToken(tokens[1]) else {
            return Suggestion(rules: ["command(\(executable))"], label: executable, isExactFallback: false)
                .asInference()
        }
        let sub = tokens[1].unquoted
        var kept = [executable, sub]
        if sub == "run" || sub == "shell", tokens.count >= 3, !tokens[2].unquoted.hasPrefix("-"), !tokens[2].raw.contains("…") {
            kept.append(tokens[2].unquoted)
        } else if sub == "flake" || sub == "profile" || sub == "store" || sub == "registry",
            tokens.count >= 3, isPlainSubcommandToken(tokens[2])
        {
            kept.append(tokens[2].unquoted)
        }
        let prefix = kept.joined(separator: " ")
        var alts: [Suggestion] = []
        if kept.count > 2 {
            let broader = "\(executable) \(sub)"
            alts.append(Suggestion(rules: ["command(\(broader))"], label: broader, isExactFallback: false))
        }
        alts.append(Suggestion(rules: ["command(\(executable))"], label: executable, isExactFallback: false))
        return Inference(
            primary: Suggestion(rules: ["command(\(prefix))"], label: prefix, isExactFallback: false),
            alternatives: alts)
    }

    private static func inferJSPackageManager(
        tokens: [ShellToken], executable: String, base: String
    ) -> Inference? {
        var idx = 1
        var kept = [executable]

        // Keep leading workspace filter flags like `pnpm --filter web ...` or `npm --workspace foo ...`.
        while idx < tokens.count {
            let val = tokens[idx].unquoted
            if (val == "--filter" || val == "-F" || val == "--workspace" || val == "-w" || val == "--prefix"),
                idx + 1 < tokens.count, !tokens[idx + 1].raw.contains("…")
            {
                kept.append(val)
                kept.append(tokens[idx + 1].raw)
                idx += 2
                continue
            }
            if val.hasPrefix("-") {
                kept.append(tokens[idx].raw)
                idx += 1
                continue
            }
            break
        }

        guard idx < tokens.count, !tokens[idx].raw.contains("…") else {
            return Suggestion(rules: ["command(\(executable))"], label: executable, isExactFallback: false).asInference()
        }

        let sub = tokens[idx].unquoted
        kept.append(sub)
        idx += 1

        // `npm run <script>`, `pnpm run <script>`, `yarn run <script>`, `bun run <script>`, `npx <pkg>`
        if sub == "run" || sub == "exec" || sub == "dlx" || sub == "x" {
            if idx < tokens.count, !tokens[idx].unquoted.hasPrefix("-"), !tokens[idx].raw.contains("…") {
                kept.append(tokens[idx].unquoted)
            }
        }

        let prefix = kept.joined(separator: " ")
        var alts: [Suggestion] = []
        if kept.count > 2 {
            let two = kept.prefix(2).joined(separator: " ")
            alts.append(Suggestion(rules: ["command(\(two))"], label: two, isExactFallback: false))
        }
        if prefix != executable, base != "npx", base != "bunx" {
            alts.append(Suggestion(rules: ["command(\(executable))"], label: executable, isExactFallback: false))
        }
        return Inference(
            primary: Suggestion(rules: ["command(\(prefix))"], label: prefix, isExactFallback: false),
            alternatives: alts)
    }

    private static func inferRunnerCLI(
        tokens: [ShellToken], executable: String, base: String
    ) -> Inference? {
        var idx = 1
        var kept = [executable]

        // Skip/keep leading flags before subcommand (e.g. `xcrun --sdk iphonesimulator simctl`).
        while idx < tokens.count, tokens[idx].unquoted.hasPrefix("-") {
            let val = tokens[idx].unquoted
            kept.append(tokens[idx].raw)
            if (val == "--sdk" || val == "--toolchain" || val == "--directory" || val == "-C"),
                idx + 1 < tokens.count, !tokens[idx + 1].raw.contains("…")
            {
                kept.append(tokens[idx + 1].raw)
                idx += 2
                continue
            }
            idx += 1
        }

        guard idx < tokens.count, isPlainSubcommandToken(tokens[idx]) else {
            return Suggestion(rules: ["command(\(executable))"], label: executable, isExactFallback: false).asInference()
        }
        let firstSub = tokens[idx].unquoted
        kept.append(firstSub)
        idx += 1

        // `uv run <tool>`, `poetry run <tool>`, `bundle exec <tool>`, `xcrun simctl <action>`, `xcrun notarytool <action>`
        if ((base == "uv" || base == "poetry") && firstSub == "run")
            || (base == "bundle" && firstSub == "exec")
            || (base == "xcrun" && Self.twoLevelXcrunTools.contains(firstSub))
        {
            if idx < tokens.count, !tokens[idx].unquoted.hasPrefix("-"), !tokens[idx].raw.contains("…") {
                kept.append(tokens[idx].unquoted)
            }
        }

        let prefix = kept.joined(separator: " ")
        var alts: [Suggestion] = []
        if kept.count > 2 {
            let broader = kept.dropLast().joined(separator: " ")
            alts.append(Suggestion(rules: ["command(\(broader))"], label: broader, isExactFallback: false))
        }
        if prefix != executable {
            alts.append(Suggestion(rules: ["command(\(executable))"], label: executable, isExactFallback: false))
        }
        return Inference(
            primary: Suggestion(rules: ["command(\(prefix))"], label: prefix, isExactFallback: false),
            alternatives: alts)
    }

    private static func inferSubcommandCLI(
        tokens: [ShellToken], executable: String, base: String, maxDepth: Int
    ) -> Inference? {
        var idx = 1
        var kept = [executable]

        // Keep a single leading scoping flag if present (e.g. `swarm --room kevin post`).
        if let scopingFlags = Self.leadingScopingFlags[base] {
            while idx < tokens.count, scopingFlags.contains(tokens[idx].unquoted), idx + 1 < tokens.count {
                guard !tokens[idx + 1].raw.contains("…") else { break }
                kept.append(tokens[idx].raw)
                kept.append(tokens[idx + 1].raw)
                idx += 2
            }
        }

        var depth = 0
        while idx < tokens.count, depth < maxDepth {
            let tok = tokens[idx]
            guard isPlainSubcommandToken(tok) else { break }
            let word = tok.unquoted
            kept.append(word)
            depth += 1
            idx += 1

            // Stop at 1 level for commands whose 1st subcommand takes positional targets rather than a 2nd subcommand
            // (e.g. `gh api repos/...`, `docker ps`, `docker logs my-container`, `swift test`).
            if depth == 1, let twoLevelSet = Self.twoLevelOnlySubcommands[base], !twoLevelSet.contains(word) {
                break
            }
            if depth == 1, let singleLevelSet = Self.singleLevelOnlySubcommands[base], singleLevelSet.contains(word) {
                break
            }
        }

        let prefix = kept.joined(separator: " ")
        let primary = Suggestion(rules: ["command(\(prefix))"], label: prefix, isExactFallback: false)
        var alts: [Suggestion] = []
        if depth >= 2 {
            let shallower = kept.dropLast().joined(separator: " ")
            alts.append(Suggestion(rules: ["command(\(shallower))"], label: shallower, isExactFallback: false))
        }
        if prefix != executable {
            alts.append(Suggestion(rules: ["command(\(executable))"], label: executable, isExactFallback: false))
        }
        return Inference(primary: primary, alternatives: alts)
    }

    private static func exactSuggestion(for tokens: [ShellToken]) -> Inference? {
        let joined = tokens.map(\.raw).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !joined.isEmpty, !joined.contains("…") else { return nil }
        let primary = Suggestion(rules: ["command(\(joined))"], label: joined, isExactFallback: true)
        return Inference(primary: primary, alternatives: [])
    }

    // MARK: - MCP & File inference

    private static func inferMCP(_ rawSummary: String) -> Inference? {
        let trimmed = rawSummary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("…") else { return nil }

        // Typical formats: `server/tool`, `server / tool`, `server:tool`, or `server/tool (...)`.
        let candidate = trimmed
            .components(separatedBy: CharacterSet(charactersIn: " (\n"))
            .first?
            .trimmingCharacters(in: .whitespaces) ?? trimmed
        let normalized = candidate
            .replacingOccurrences(of: " / ", with: "/")
            .replacingOccurrences(of: ":", with: "/")
        guard !normalized.isEmpty else { return nil }

        let primary = Suggestion(rules: ["mcp(\(normalized))"], label: "mcp(\(normalized))", isExactFallback: false)
        var alts: [Suggestion] = []
        if let slash = normalized.firstIndex(of: "/") {
            let server = String(normalized[..<slash])
            if !server.isEmpty {
                let wildcard = "mcp(\(server)/*)"
                alts.append(Suggestion(rules: [wildcard], label: wildcard, isExactFallback: false))
            }
        }
        return Inference(primary: primary, alternatives: alts)
    }

    static func fileAccessRuleKind(for action: String?) -> String {
        switch action?.lowercased() {
        case "write", "edit", "create", "delete", "remove":
            "write_file"
        default:
            "read_file"
        }
    }

    private static func inferFileAccess(
        _ rawPath: String, ruleKind: String, agentDirectory: String?, projectRoot: String?
    ) -> Inference? {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains("…") else { return nil }

        let absolutePath: String
        if trimmed.hasPrefix("/") {
            absolutePath = normalizePath(trimmed)
        } else if trimmed.hasPrefix("~/") {
            // `agy` file rules require plain absolute paths (no `~`). Cannot expand safely without knowing `$HOME`.
            return nil
        } else if let base = agentDirectory ?? projectRoot, base.hasPrefix("/") {
            absolutePath = normalizePath(base + "/" + trimmed)
        } else {
            return nil
        }

        let normalizedProjectRoot = projectRoot.map(normalizePath)
        let parentDir = parentDirectory(of: absolutePath)

        // Inside the project root: for writes, whitelist the project root itself
        // (recursive in agy). For reads inside the project root (e.g. protected
        // `.git/` or `.env`), agy already allows ordinary workspace reads, so keep
        // the grant scoped to the gated subdirectory or exact file instead of
        // broadening to the whole repo root.
        if let root = normalizedProjectRoot,
            absolutePath == root || absolutePath.hasPrefix(root + "/")
        {
            if ruleKind == "write_file" {
                let primary = Suggestion(
                    rules: ["\(ruleKind)(\(root))"],
                    label: "\(ruleKind)(\((root as NSString).lastPathComponent))",
                    isExactFallback: false)
                var alts: [Suggestion] = []
                if let parentDir, parentDir != root {
                    alts.append(Suggestion(
                        rules: ["\(ruleKind)(\(parentDir))"],
                        label: "\(ruleKind)(\((parentDir as NSString).lastPathComponent))",
                        isExactFallback: false))
                }
                alts.append(Suggestion(
                    rules: ["\(ruleKind)(\(absolutePath))"],
                    label: String(localized: "This file only"),
                    isExactFallback: true))
                return Inference(primary: primary, alternatives: alts)
            }
            if let parentDir, parentDir != root, !isTooBroadDirectory(parentDir) {
                let primary = Suggestion(
                    rules: ["\(ruleKind)(\(parentDir))"],
                    label: "\(ruleKind)(\((parentDir as NSString).lastPathComponent))",
                    isExactFallback: false)
                let exact = Suggestion(
                    rules: ["\(ruleKind)(\(absolutePath))"],
                    label: String(localized: "This file only"),
                    isExactFallback: true)
                return Inference(primary: primary, alternatives: [exact])
            }
            return Suggestion(
                rules: ["\(ruleKind)(\(absolutePath))"],
                label: "\(ruleKind)(\((absolutePath as NSString).lastPathComponent))",
                isExactFallback: true
            ).asInference()
        }

        // Outside the project root: prefer a safe directory scope (never `/`, `/tmp`, `/private/tmp`, `/Users/<u/>`).
        if let appSupportScope = applicationSupportScope(for: absolutePath) {
            let primary = Suggestion(
                rules: ["\(ruleKind)(\(appSupportScope))"],
                label: "\(ruleKind)(\((appSupportScope as NSString).lastPathComponent))",
                isExactFallback: false)
            var alts: [Suggestion] = []
            if let parentDir, parentDir != appSupportScope {
                alts.append(Suggestion(rules: ["\(ruleKind)(\(parentDir))"], label: parentDir, isExactFallback: false))
            }
            alts.append(Suggestion(
                rules: ["\(ruleKind)(\(absolutePath))"],
                label: String(localized: "This file only"),
                isExactFallback: true))
            return Inference(primary: primary, alternatives: alts)
        }

        if let parentDir, !isTooBroadDirectory(parentDir) {
            let primary = Suggestion(
                rules: ["\(ruleKind)(\(parentDir))"],
                label: "\(ruleKind)(\((parentDir as NSString).lastPathComponent))",
                isExactFallback: false)
            let exact = Suggestion(
                rules: ["\(ruleKind)(\(absolutePath))"],
                label: String(localized: "This file only"),
                isExactFallback: true)
            return Inference(primary: primary, alternatives: [exact])
        }

        return Suggestion(
            rules: ["\(ruleKind)(\(absolutePath))"],
            label: "\(ruleKind)(\((absolutePath as NSString).lastPathComponent))",
            isExactFallback: true
        ).asInference()
    }

    // MARK: - Shell tokenization & helpers

    struct ShellToken: Equatable {
        let raw: String
        let unquoted: String
    }

    private struct ShellSegment {
        let tokens: [ShellToken]
        let precededByPipe: Bool
    }

    static func tokenizeShell(_ input: String) -> [ShellToken] {
        var tokens: [ShellToken] = []
        var raw = ""
        var unquoted = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        var hasToken = false

        func flush() {
            guard hasToken else { return }
            tokens.append(ShellToken(raw: raw, unquoted: unquoted))
            raw = ""
            unquoted = ""
            hasToken = false
        }

        for ch in input {
            if escaped {
                raw.append(ch)
                unquoted.append(ch)
                escaped = false
                hasToken = true
                continue
            }
            if inSingle {
                raw.append(ch)
                if ch == "'" {
                    inSingle = false
                } else {
                    unquoted.append(ch)
                }
                hasToken = true
                continue
            }
            if inDouble {
                raw.append(ch)
                if ch == "\\" {
                    escaped = true
                } else if ch == "\"" {
                    inDouble = false
                } else {
                    unquoted.append(ch)
                }
                hasToken = true
                continue
            }

            if ch == "\\" {
                raw.append(ch)
                escaped = true
                hasToken = true
            } else if ch == "'" {
                raw.append(ch)
                inSingle = true
                hasToken = true
            } else if ch == "\"" {
                raw.append(ch)
                inDouble = true
                hasToken = true
            } else if ch.isWhitespace {
                flush()
            } else {
                raw.append(ch)
                unquoted.append(ch)
                hasToken = true
            }
        }
        flush()
        return tokens
    }

    private static func splitShellSegments(_ input: String) -> [ShellSegment] {
        var segments: [ShellSegment] = []
        var current = ""
        var inSingle = false
        var inDouble = false
        var escaped = false
        var parenDepth = 0
        var nextPrecededByPipe = false

        let chars = Array(input)
        var i = 0

        func emit(precededByPipe: Bool) {
            let tokens = tokenizeShell(current)
            if !tokens.isEmpty {
                segments.append(ShellSegment(tokens: tokens, precededByPipe: precededByPipe))
            }
            current = ""
        }

        while i < chars.count {
            let ch = chars[i]
            if escaped {
                current.append(ch)
                escaped = false
                i += 1
                continue
            }
            if inSingle {
                current.append(ch)
                if ch == "'" { inSingle = false }
                i += 1
                continue
            }
            if inDouble {
                current.append(ch)
                if ch == "\\" { escaped = true }
                else if ch == "\"" { inDouble = false }
                i += 1
                continue
            }
            if ch == "\\" {
                current.append(ch)
                escaped = true
                i += 1
                continue
            }
            if ch == "'" {
                current.append(ch)
                inSingle = true
                i += 1
                continue
            }
            if ch == "\"" {
                current.append(ch)
                inDouble = true
                i += 1
                continue
            }
            if ch == "(" {
                parenDepth += 1
                current.append(ch)
                i += 1
                continue
            }
            if ch == ")" {
                if parenDepth > 0 { parenDepth -= 1 }
                current.append(ch)
                i += 1
                continue
            }
            if parenDepth == 0 {
                if ch == "&", i + 1 < chars.count, chars[i + 1] == "&" {
                    emit(precededByPipe: nextPrecededByPipe)
                    nextPrecededByPipe = false
                    i += 2
                    continue
                }
                if ch == "|", i + 1 < chars.count, chars[i + 1] == "|" {
                    emit(precededByPipe: nextPrecededByPipe)
                    nextPrecededByPipe = false
                    i += 2
                    continue
                }
                if ch == "|" {
                    emit(precededByPipe: nextPrecededByPipe)
                    nextPrecededByPipe = true
                    i += 1
                    continue
                }
                if ch == ";" || ch == "\n" {
                    emit(precededByPipe: nextPrecededByPipe)
                    nextPrecededByPipe = false
                    i += 1
                    continue
                }
            }
            current.append(ch)
            i += 1
        }
        emit(precededByPipe: nextPrecededByPipe)
        return segments
    }

    /// Strips leading `KEY=VALUE` assignments, `env [flags] [KEY=VAL]...`, and trailing/embedded shell redirections.
    private static func stripLeadingEnvAndRedirections(_ tokens: [ShellToken]) -> [ShellToken] {
        var idx = 0
        while idx < tokens.count {
            let val = tokens[idx].unquoted
            if isEnvAssignment(val) {
                idx += 1
                continue
            }
            if commandBasename(tokens[idx]) == "env" {
                idx += 1
                while idx < tokens.count {
                    let next = tokens[idx].unquoted
                    if next == "-u" || next == "--unset" || next == "-C" || next == "--chdir" {
                        idx += 2
                        continue
                    }
                    if next.hasPrefix("-") || isEnvAssignment(next) {
                        idx += 1
                        continue
                    }
                    break
                }
                continue
            }
            break
        }
        var cleaned: [ShellToken] = []
        var j = idx
        while j < tokens.count {
            let val = tokens[j].unquoted
            if isRedirectionOperator(val) {
                j += (val == ">" || val == ">>" || val == "<" || val == "1>" || val == "2>" || val == "&>" || val == "2>>") ? 2 : 1
                continue
            }
            cleaned.append(tokens[j])
            j += 1
        }
        return cleaned
    }

    private static func dropSudoFlags(_ tokens: [ShellToken]) -> [ShellToken] {
        let valueFlags: Set<String> = ["-u", "-g", "-C", "-D", "-h", "-p", "-R", "-T", "-U"]
        var idx = 0
        while idx < tokens.count {
            let val = tokens[idx].unquoted
            if val == "--" {
                idx += 1
                break
            }
            if valueFlags.contains(val), idx + 1 < tokens.count {
                idx += 2
                continue
            }
            if val.hasPrefix("-") {
                idx += 1
                continue
            }
            break
        }
        return Array(tokens[idx...])
    }

    private static func commandBasename(_ token: ShellToken) -> String {
        (token.unquoted as NSString).lastPathComponent
    }

    private static func isEnvAssignment(_ text: String) -> Bool {
        guard let eq = text.firstIndex(of: "="), eq > text.startIndex else { return false }
        let name = text[..<eq]
        guard let first = name.first, first.isLetter || first == "_" else { return false }
        return name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "_" }
    }

    private static func isRedirectionOperator(_ text: String) -> Bool {
        if text == ">" || text == ">>" || text == "<" || text == "<<" || text == "<<<"
            || text == "1>" || text == "2>" || text == "2>>" || text == "&>" || text == "2>&1" || text == "1>&2"
        {
            return true
        }
        if (text.hasPrefix("2>") || text.hasPrefix("1>") || text.hasPrefix("&>") || text.hasPrefix(">")),
            text.count > 1
        {
            return true
        }
        return false
    }

    private static func isInlineCodeFlag(_ flag: String, interpreter: String) -> Bool {
        if flag == "-c" || flag == "-e" || flag == "--eval" || flag == "--command" {
            return true
        }
        if (interpreter == "bash" || interpreter == "sh" || interpreter == "zsh"),
            flag.hasPrefix("-"), !flag.hasPrefix("--"), flag.contains("c")
        {
            return true
        }
        return false
    }

    private static func isPlainSubcommandToken(_ token: ShellToken) -> Bool {
        let val = token.unquoted
        guard !val.isEmpty, !val.contains("…") else { return false }
        guard !val.hasPrefix("-"), !val.contains("/"), !val.contains("="), !val.contains(".") else { return false }
        guard let first = val.first, first.isLetter else { return false }
        return val.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ":" }
    }

    private static func directoryPrefixForScript(_ path: String) -> String? {
        let parent = (path as NSString).deletingLastPathComponent
        guard parent.hasPrefix("/"), parent != "/", !isTooBroadDirectory(parent) else { return nil }
        let last = (parent as NSString).lastPathComponent.lowercased()
        // Never generalize `/usr/local/bin/foo` or `/opt/homebrew/bin/foo` to `/opt/homebrew/bin/`.
        if last == "bin" || last == "sbin" || last == "usr" || last == ".local" { return nil }
        return parent.hasSuffix("/") ? parent : parent + "/"
    }

    private static func isKnownRuleFormat(_ rule: String) -> Bool {
        let prefixes = ["command(", "read_file(", "write_file(", "mcp(", "read_url("]
        return prefixes.contains { rule.hasPrefix($0) } && rule.hasSuffix(")")
    }

    private static func unwrapRule(_ rule: String, kind: String) -> String? {
        let prefix = "\(kind)("
        guard rule.hasPrefix(prefix), rule.hasSuffix(")") else { return nil }
        let inner = String(rule.dropFirst(prefix.count).dropLast())
        return inner.isEmpty ? nil : inner
    }

    private static func extractQuotedPrefix(from label: String) -> String? {
        // Strip trailing scope suffixes first so an apostrophe in a project name
        // (e.g. `(Persist to Sam's Repo)`) cannot shift the closing quote.
        var trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = trimmed.range(of: " (persist to ", options: [.caseInsensitive, .backwards]) {
            trimmed = String(trimmed[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for suffix in [" in this conversation", " for this conversation"] {
            if trimmed.lowercased().hasSuffix(suffix) {
                trimmed = String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        // Match agy's known lead-in markers so an earlier apostrophe (e.g. "don't")
        // cannot shift the opening quote.
        let leadIns = ["start with '", "permission for '", "access to '", "tool '", "allow '"]
        for marker in leadIns {
            if let range = trimmed.range(of: marker, options: [.caseInsensitive]),
               let end = trimmed.lastIndex(of: "'"),
               end >= range.upperBound
            {
                let extracted = String(trimmed[range.upperBound..<end])
                if !extracted.isEmpty { return extracted }
            }
        }

        guard let start = trimmed.firstIndex(of: "'"),
            let end = trimmed.lastIndex(of: "'"),
            end > start
        else { return nil }
        return String(trimmed[trimmed.index(after: start)..<end])
    }

    private static func normalizePath(_ path: String) -> String {
        let standardized = (path as NSString).standardizingPath
        if standardized.count > 1, standardized.hasSuffix("/") {
            return String(standardized.dropLast())
        }
        return standardized
    }

    private static func parentDirectory(of path: String) -> String? {
        let parent = (path as NSString).deletingLastPathComponent
        guard !parent.isEmpty, parent != path else { return nil }
        return parent
    }

    private static func applicationSupportScope(for path: String) -> String? {
        guard let range = path.range(of: "/Library/Application Support/") else { return nil }
        let after = path[range.upperBound...]
        guard let firstComponent = after.split(separator: "/").first, !firstComponent.isEmpty else { return nil }
        return String(path[..<range.upperBound]) + String(firstComponent)
    }

    private static func isTooBroadDirectory(_ dir: String) -> Bool {
        let normalized = normalizePath(dir)
        let forbidden: Set<String> = [
            "/", "/tmp", "/private/tmp", "/var", "/private/var", "/var/tmp", "/private/var/tmp",
            "/Users", "/home", "/etc", "/private/etc", "/opt", "/usr", "/usr/local",
        ]
        if forbidden.contains(normalized) { return true }
        let parts = normalized.split(separator: "/")
        // `/Users/<name>` or `/home/<name>` or `/Users/<name>/Library` or `/Users/<name>/Library/Application Support`
        if parts.count == 2, (parts[0] == "Users" || parts[0] == "home") { return true }
        if parts.count == 3, parts[0] == "Users", parts[2] == "Library" { return true }
        if parts.count == 4, parts[0] == "Users", parts[2] == "Library", parts[3] == "Application Support" {
            return true
        }
        return false
    }

    // MARK: - Curated CLI tables

    private static let setupBoilerplateCommands: Set<String> = [
        "cd", "pushd", "popd", "export", "set", "unset", "umask", "true", "shopt",
    ]

    private static let pipeFilterCommands: Set<String> = [
        "head", "tail", "grep", "egrep", "fgrep", "rg", "wc", "sort", "uniq", "cut", "tr",
        "awk", "sed", "jq", "cat", "tee", "nl", "column", "less", "more", "fold", "fmt", "rev",
    ]

    private static let trivialUtilityCommands: Set<String> = [
        "echo", "printf", "pwd", "ls", "cat", "head", "tail", "wc", "sort", "uniq", "cut", "tr",
        "grep", "rg", "sed", "awk", "jq", "date", "stat", "dirname", "basename", "which", "command",
        "test", "[", "true", "false", "mkdir", "touch", "sleep", "tee",
    ]

    private static let destructiveOrEvalCommands: Set<String> = [
        "rm", "rmdir", "dd", "mkfs", "eval", "exec", "xargs", "kill", "killall", "pkill",
        "chmod", "chown", "chgrp", "shutdown", "reboot", "halt",
    ]

    private static let scriptInterpreters: Set<String> = [
        "bash", "sh", "zsh", "dash", "fish", "ksh",
        "python", "python3", "python3.9", "python3.10", "python3.11", "python3.12", "python3.13", "python3.14",
        "node", "deno", "tsx", "ts-node", "ruby", "perl", "php", "osascript", "Rscript", "pwsh",
    ]

    private static let pythonSubcommandModules: Set<String> = [
        "pip", "venv", "unittest", "pytest", "build", "twine", "mypy", "ruff", "black",
    ]

    private static let jsPackageManagers: Set<String> = [
        "npm", "pnpm", "yarn", "bun", "npx", "bunx",
    ]

    private static let runnerCLIs: Set<String> = [
        "uv", "poetry", "bundle", "xcrun",
    ]

    private static let twoLevelXcrunTools: Set<String> = [
        "simctl", "notarytool", "altool", "devicectl", "xctrace",
    ]

    private static let twoLevelGitSubcommands: Set<String> = [
        "worktree", "remote", "submodule", "stash", "notes", "lfs", "bisect", "sparse-checkout", "reflog",
    ]

    /// Max subcommand depth for well-known CLIs.
    private static let subcommandCLIDepth: [String: Int] = [
        // 3-level cloud CLIs
        "gcloud": 3,
        "az": 3,
        "aws": 2,
        // 2-level CLIs
        "gh": 2,
        "asc": 2,
        "docker": 2,
        "podman": 2,
        "swarm": 2,
        "swift": 2,
        "cargo": 2,
        "rustup": 2,
        "go": 2,
        "kubectl": 2,
        "helm": 2,
        "terraform": 2,
        "tofu": 2,
        "fly": 2,
        "flyctl": 2,
        "wrangler": 2,
        "tailscale": 2,
        "tart": 1,
        "cmux": 2,
        "tmux": 1,
        "brew": 1,
        "launchctl": 1,
        "systemctl": 1,
        "xcodegen": 1,
        "pip": 1,
        "pip3": 1,
        "rails": 1,
        "mix": 1,
        "dotnet": 1,
        "just": 1,
        "task": 1,
        "search-sessions": 1,
        "agent-browser": 1,
        "codex": 1,
        "claude": 1,
        "omp": 1,
        "acpx": 1,
        "bd": 1,
        "wt": 1,
        "bus": 1,
        "poo": 1,
        "mlx-serve": 1,
        "diskutil": 1,
        "defaults": 1,
        "security": 1,
        "codesign": 1,
        "pkgbuild": 1,
        "productbuild": 1,
    ]

    /// For CLIs where only specific first subcommands take a second subcommand.
    private static let twoLevelOnlySubcommands: [String: Set<String>] = [
        "docker": ["compose", "buildx", "image", "container", "network", "volume", "system", "builder", "context", "manifest", "plugin", "scout"],
        "podman": ["compose", "image", "container", "network", "volume", "system", "machine", "pod"],
        "swift": ["package", "sdk", "experimental-sdk"],
        "cargo": ["add", "remove", "nextest", "llvm-cov", "deny", "audit", "udeps", "expand"],
        "rustup": ["toolchain", "target", "component", "override", "default"],
        "go": ["mod", "work", "tool"],
        "swarm": ["panel", "room", "worker", "seat"],
        "tailscale": ["file", "serve", "funnel", "lock", "debug", "drive", "dns"],
        "kubectl": ["rollout", "config", "auth", "top", "cluster-info"],
        "helm": ["repo", "plugin", "registry", "dependency"],
        "terraform": ["state", "workspace", "providers"],
        "tofu": ["state", "workspace", "providers"],
        "cmux": ["hooks", "workspace", "tab", "surface", "pane"],
    ]

    /// For 2-level CLIs where certain first subcommands take a positional argument (not a 2nd subcommand).
    private static let singleLevelOnlySubcommands: [String: Set<String>] = [
        "gh": ["api", "browse", "status", "search"],
    ]

    /// Leading `--flag <value>` options preserved before the subcommand.
    private static let leadingScopingFlags: [String: Set<String>] = [
        "swarm": ["--room", "-r"],
        "kubectl": ["-n", "--namespace", "--context"],
        "tmux": ["-S", "-L"],
        "cmux": ["--socket"],
    ]
}

private extension AgyProjectPermissionRule.Suggestion {
    func asInference() -> AgyProjectPermissionRule.Inference {
        AgyProjectPermissionRule.Inference(primary: self, alternatives: [])
    }
}

// MARK: - Remote ~/.gemini/config/projects/<id>.json store

enum AgyProjectConfigError: LocalizedError, Equatable, Sendable {
    case missingProjectDirectory
    case noValidRules
    case invalidProjectJSON(path: String)
    case hostChangedFileRepeatedly(path: String)

    var errorDescription: String? {
        switch self {
        case .missingProjectDirectory:
            String(localized: "Could not determine the project folder for this Agent.")
        case .noValidRules:
            String(localized: "Enter at least one valid permission rule.")
        case .invalidProjectJSON(let path):
            String(localized: "Could not read Antigravity project config at \(path).")
        case .hostChangedFileRepeatedly(let path):
            String(localized: "The project config at \(path) changed while saving. Try again.")
        }
    }
}

/// Reads and atomically updates `~/.gemini/config/projects/<id>.json` on the Host
/// using the exact lookup rules of `agy-project-flag` (used by `agy` and `agy-sigint`).
enum AgyProjectConfigStore {
    struct ProjectContext: Equatable, Sendable {
        let directory: String
        let repoRoot: String?
        let checkoutPath: String?
        let repoName: String?

        /// Canonical folder representing the project root for creating a new project file.
        var canonicalProjectRoot: String {
            if let repoRoot, !repoRoot.isEmpty { return Self.normalize(repoRoot) }
            if let checkoutPath, !checkoutPath.isEmpty { return Self.normalize(checkoutPath) }
            return Self.normalize(directory)
        }

        var normalizedDirectory: String {
            Self.normalize(directory)
        }

        var normalizedCheckoutPath: String? {
            guard let checkoutPath, !checkoutPath.isEmpty else { return nil }
            return Self.normalize(checkoutPath)
        }

        var displayName: String? {
            if let repoName, !repoName.isEmpty { return repoName }
            let last = (canonicalProjectRoot as NSString).lastPathComponent
            return last.isEmpty || last == "/" ? nil : last
        }

        static func normalize(_ path: String) -> String {
            let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count > 1 else { return trimmed }
            return trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        }
    }

    struct Target: Equatable, Sendable {
        let projectID: String
        let projectName: String
        let filePath: String
        let createdFile: Bool
        let addedRules: [String]
    }

    /// Minimal Host filesystem operations needed for project permission updates.
    protocol FileAccess: Sendable {
        func hostHomeDirectory() async throws -> String
        func listFiles(_ request: RemoteFileListingRequest) async throws -> RemoteFileListing?
        func readHostFileRange(_ range: RemoteFileRange) async throws -> RemoteFileSlice
        func createHostFolder(path: String) async throws
        func replaceHostTextFile(path: String, expected: Data?, contents: Data?) async throws
    }

    static let projectsRelativePath = ".gemini/config/projects"
    private static let maxProjectFileBytes = 512 * 1024

    /// Appends `rules` to the matching named project file under `~/.gemini/config/projects/<id>.json`,
    /// creating one if no named project covers `context`.
    static func addAllowRules(
        _ rules: [String],
        context: ProjectContext,
        over files: any FileAccess
    ) async throws -> Target {
        let cleanRules = deduplicated(rules.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !cleanRules.isEmpty else { throw AgyProjectConfigError.noValidRules }
        guard !context.canonicalProjectRoot.isEmpty, context.canonicalProjectRoot.hasPrefix("/") else {
            throw AgyProjectConfigError.missingProjectDirectory
        }

        let home = ProjectContext.normalize(try await files.hostHomeDirectory())
        let geminiDir = RemoteFilePath.join(home, ".gemini")
        let configDir = RemoteFilePath.join(geminiDir, "config")
        let projectsDir = RemoteFilePath.join(configDir, "projects")

        let listing = try await files.listFiles(
            RemoteFileListingRequest(directory: projectsDir, nameSuffixes: [".json"], maximumEntries: 512))

        let existingEntries = (listing?.entries ?? []).filter { $0.status.kind != .directory }
        let existingFilenames = Set(existingEntries.map(\.name))

        // Match `agy-project-flag`: scan named `<id>.json` files, skipping `default-cli-project` and UUIDs.
        var bestMatch: (id: String, path: String, matchLen: Int, matchedPath: String, data: Data)?
        var bestRepoMatch: (id: String, path: String, matchLen: Int, matchedPath: String, data: Data)?

        let cwd = context.normalizedDirectory
        let repoRoot = context.repoRoot.map(ProjectContext.normalize)

        for entry in existingEntries {
            guard entry.name.hasSuffix(".json") else { continue }
            let id = String(entry.name.dropLast(".json".count))
            guard !isSkippedProjectID(id) else { continue }
            let path = RemoteFilePath.join(projectsDir, entry.name)
            guard let data = try await readWholeFile(at: path, over: files) else { continue }
            let folderPaths = extractFolderPaths(from: data)
            for folder in folderPaths {
                if pathMatches(cwd, inside: folder), folder.count > (bestMatch?.matchLen ?? -1) {
                    bestMatch = (id: id, path: path, matchLen: folder.count, matchedPath: folder, data: data)
                }
                if let repoRoot, pathMatches(repoRoot, inside: folder), folder.count > (bestRepoMatch?.matchLen ?? -1) {
                    bestRepoMatch = (id: id, path: path, matchLen: folder.count, matchedPath: folder, data: data)
                }
            }
        }

        if let matched = bestMatch ?? bestRepoMatch {
            let needsExtraFolder: String? =
                (bestMatch == nil && !pathMatches(cwd, inside: matched.matchedPath))
                ? (context.normalizedCheckoutPath ?? cwd)
                : nil
            return try await updateExistingProject(
                id: matched.id,
                path: matched.path,
                initialData: matched.data,
                rules: cleanRules,
                additionalFolder: needsExtraFolder,
                isGitFolder: context.repoRoot != nil,
                over: files)
        }

        // No existing named project covers this folder -> create `<slug>.json`.
        try await ensureProjectsDirectory(geminiDir: geminiDir, configDir: configDir, projectsDir: projectsDir, over: files)
        let slug = uniqueProjectSlug(for: context, existingFilenames: existingFilenames)
        let path = RemoteFilePath.join(projectsDir, "\(slug).json")
        let extraFolder: String? =
            (context.normalizedCheckoutPath != nil && !pathMatches(cwd, inside: context.canonicalProjectRoot))
            ? context.normalizedCheckoutPath
            : nil
        let contents = try serializeNewProject(
            id: slug,
            name: slug,
            projectRoot: context.canonicalProjectRoot,
            additionalFolder: extraFolder,
            isGitRepo: context.repoRoot != nil,
            allowRules: cleanRules)

        try await files.replaceHostTextFile(path: path, expected: nil, contents: contents)
        return Target(
            projectID: slug,
            projectName: slug,
            filePath: path,
            createdFile: true,
            addedRules: cleanRules)
    }

    // MARK: - Helpers (internal for tests)

    static func isSkippedProjectID(_ id: String) -> Bool {
        if id.isEmpty || id == "default-cli-project" { return true }
        return UUID(uuidString: id) != nil && id.count == 36
    }

    static func sanitizeProjectSlug(_ raw: String) -> String {
        let folded = raw.lowercased()
        var out = ""
        var lastWasDash = false
        for scalar in folded.unicodeScalars {
            if (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") || scalar == "_" {
                out.unicodeScalars.append(scalar)
                lastWasDash = false
            } else if !lastWasDash, !out.isEmpty {
                out.append("-")
                lastWasDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.isEmpty || isSkippedProjectID(out) {
            return "project"
        }
        return out
    }

    static func uniqueProjectSlug(for context: ProjectContext, existingFilenames: Set<String>) -> String {
        let base = sanitizeProjectSlug(context.displayName ?? "project")
        if !existingFilenames.contains("\(base).json") {
            return base
        }
        for n in 2...99 {
            let candidate = "\(base)-\(n)"
            if !existingFilenames.contains("\(candidate).json") {
                return candidate
            }
        }
        return "\(base)-\(Int.random(in: 100...9999))"
    }

    static func folderURI(for path: String) -> String {
        let normalized = ProjectContext.normalize(path)
        let encoded = normalized.replacingOccurrences(of: " ", with: "%20")
        return "file://\(encoded)"
    }

    static func pathMatches(_ candidate: String, inside folder: String) -> Bool {
        let normCandidate = ProjectContext.normalize(candidate)
        let normFolder = ProjectContext.normalize(folder)
        guard !normFolder.isEmpty else { return false }
        if normCandidate == normFolder { return true }
        if normFolder == "/" { return normCandidate.hasPrefix("/") }
        return normCandidate.hasPrefix(normFolder + "/")
    }

    /// Extracts all `folderUri` paths from a project JSON (both `gitFolder.folderUri` and direct `folderUri`),
    /// matching `agy-project-flag`'s decoding of `%20`.
    static func extractFolderPaths(from data: Data) -> [String] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let projectResources = root["projectResources"] as? [String: Any],
            let resources = projectResources["resources"] as? [[String: Any]]
        else { return [] }

        var paths: [String] = []
        for resource in resources {
            let uri: String?
            if let gitFolder = resource["gitFolder"] as? [String: Any],
                let value = gitFolder["folderUri"] as? String
            {
                uri = value
            } else if let value = resource["folderUri"] as? String {
                uri = value
            } else {
                uri = nil
            }
            guard let uri, uri.hasPrefix("file://") else { continue }
            let rawPath = String(uri.dropFirst("file://".count))
                .replacingOccurrences(of: "%20", with: " ")
            if !rawPath.isEmpty {
                paths.append(ProjectContext.normalize(rawPath))
            }
        }
        return paths
    }

    /// Merges `rules` (and optional `additionalFolder`) into existing project JSON bytes,
    /// preserving all unrelated keys and formatting with `"key": value` (no space before `:`,
    /// unescaped `/`) so `agy-project-flag`'s `sed` parser always matches `folderUri`.
    static func mergeRules(
        _ rules: [String],
        additionalFolder: String? = nil,
        isGitFolder: Bool = true,
        into existingData: Data,
        path: String
    ) throws -> (data: Data, projectName: String, addedRules: [String], addedFolder: Bool) {
        guard var root = try? JSONSerialization.jsonObject(with: existingData) as? [String: Any] else {
            throw AgyProjectConfigError.invalidProjectJSON(path: path)
        }

        let projectName = (root["name"] as? String) ?? (root["id"] as? String) ?? (path as NSString).deletingPathExtension

        var outerGrants = (root["permissionGrants"] as? [String: Any]) ?? [:]
        var innerGrants = (outerGrants["permissionGrants"] as? [String: Any]) ?? [:]
        var allow = (innerGrants["allow"] as? [String]) ?? []
        let existingSet = Set(allow)
        var added: [String] = []
        for rule in rules where !existingSet.contains(rule) {
            allow.append(rule)
            added.append(rule)
        }
        innerGrants["allow"] = allow
        if innerGrants["deny"] == nil { innerGrants["deny"] = [String]() }
        if innerGrants["ask"] == nil { innerGrants["ask"] = [String]() }
        outerGrants["permissionGrants"] = innerGrants
        root["permissionGrants"] = outerGrants

        var addedFolder = false
        if let additionalFolder, !additionalFolder.isEmpty {
            var projectResources = (root["projectResources"] as? [String: Any]) ?? [:]
            var resources = (projectResources["resources"] as? [[String: Any]]) ?? []
            let existingFolders = Set(extractFolderPaths(from: existingData))
            let normalizedAdditional = ProjectContext.normalize(additionalFolder)
            if !existingFolders.contains(normalizedAdditional) {
                let uri = folderURI(for: normalizedAdditional)
                if isGitFolder {
                    resources.append(["gitFolder": ["folderUri": uri, "defaultBranch": "main"]])
                } else {
                    resources.append(["folderUri": uri])
                }
                projectResources["resources"] = resources
                root["projectResources"] = projectResources
                addedFolder = true
            }
        }

        let formatted = formatProjectJSON(root)
        return (Data(formatted.utf8), projectName, added, addedFolder)
    }

    static func serializeNewProject(
        id: String,
        name: String,
        projectRoot: String,
        additionalFolder: String? = nil,
        isGitRepo: Bool,
        allowRules: [String]
    ) throws -> Data {
        var resources: [[String: Any]] = []
        let primaryURI = folderURI(for: projectRoot)
        if isGitRepo {
            resources.append(["gitFolder": ["folderUri": primaryURI, "defaultBranch": "main"]])
        } else {
            resources.append(["folderUri": primaryURI])
        }
        if let additionalFolder, !additionalFolder.isEmpty,
            ProjectContext.normalize(additionalFolder) != ProjectContext.normalize(projectRoot)
        {
            let extraURI = folderURI(for: additionalFolder)
            if isGitRepo {
                resources.append(["gitFolder": ["folderUri": extraURI, "defaultBranch": "main"]])
            } else {
                resources.append(["folderUri": extraURI])
            }
        }
        let root: [String: Any] = [
            "id": id,
            "name": name,
            "projectResources": ["resources": resources],
            "permissionGrants": [
                "permissionGrants": [
                    "allow": allowRules,
                    "deny": [String](),
                    "ask": [String](),
                ]
            ],
        ]
        return Data(formatProjectJSON(root).utf8)
    }

    /// Deterministic 2-space pretty JSON with standard `"key": value` (NO space before `:`,
    /// unlike Foundation's `.prettyPrinted`) and unescaped `/`, so `agy-project-flag`'s
    /// `sed -n 's/.*"folderUri": *"file:\/\/\([^"]*\)".*/\1/p'` always matches.
    static func formatProjectJSON(_ value: Any, indent: Int = 0) -> String {
        let rendered = renderJSON(value, indent: indent)
        return indent == 0 ? rendered + "\n" : rendered
    }

    private static let preferredKeyOrder: [String] = [
        "id", "name", "projectResources", "resources", "gitFolder", "folderUri", "defaultBranch",
        "permissionGrants", "allow", "deny", "ask",
    ]

    private static func orderedKeys(of dict: [String: Any]) -> [String] {
        dict.keys.sorted { lhs, rhs in
            let li = preferredKeyOrder.firstIndex(of: lhs)
            let ri = preferredKeyOrder.firstIndex(of: rhs)
            switch (li, ri) {
            case (let l?, let r?): return l < r
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil): return lhs < rhs
            }
        }
    }

    private static func renderJSON(_ value: Any, indent: Int) -> String {
        let pad = String(repeating: " ", count: indent)
        let innerPad = String(repeating: " ", count: indent + 2)

        if let dict = value as? [String: Any] {
            if dict.isEmpty { return "{}" }
            let keys = orderedKeys(of: dict)
            let lines = keys.map { key -> String in
                let encodedKey = encodeJSONString(key)
                let encodedVal = renderJSON(dict[key] ?? NSNull(), indent: indent + 2)
                return "\(innerPad)\(encodedKey): \(encodedVal)"
            }
            return "{\n" + lines.joined(separator: ",\n") + "\n\(pad)}"
        }
        if let array = value as? [Any] {
            if array.isEmpty { return "[]" }
            let lines = array.map { item -> String in
                "\(innerPad)\(renderJSON(item, indent: indent + 2))"
            }
            return "[\n" + lines.joined(separator: ",\n") + "\n\(pad)]"
        }
        if let string = value as? String {
            return encodeJSONString(string)
        }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue ? "true" : "false"
            }
            return number.stringValue
        }
        if value is NSNull {
            return "null"
        }
        return encodeJSONString(String(describing: value))
    }

    private static func encodeJSONString(_ string: String) -> String {
        var out = "\""
        for scalar in string.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        out += "\""
        return out
    }

    private static func updateExistingProject(
        id: String,
        path: String,
        initialData: Data,
        rules: [String],
        additionalFolder: String?,
        isGitFolder: Bool,
        over files: any FileAccess
    ) async throws -> Target {
        var currentData = initialData
        for attempt in 1...2 {
            let merged = try mergeRules(
                rules,
                additionalFolder: additionalFolder,
                isGitFolder: isGitFolder,
                into: currentData,
                path: path)
            if merged.addedRules.isEmpty, !merged.addedFolder {
                return Target(
                    projectID: id,
                    projectName: merged.projectName,
                    filePath: path,
                    createdFile: false,
                    addedRules: [])
            }
            do {
                try await files.replaceHostTextFile(path: path, expected: currentData, contents: merged.data)
                return Target(
                    projectID: id,
                    projectName: merged.projectName,
                    filePath: path,
                    createdFile: false,
                    addedRules: merged.addedRules)
            } catch HostTextFileError.changedSinceRead where attempt == 1 {
                guard let reread = try await readWholeFile(at: path, over: files) else {
                    throw AgyProjectConfigError.hostChangedFileRepeatedly(path: path)
                }
                currentData = reread
            }
        }
        throw AgyProjectConfigError.hostChangedFileRepeatedly(path: path)
    }

    private static func ensureProjectsDirectory(
        geminiDir: String,
        configDir: String,
        projectsDir: String,
        over files: any FileAccess
    ) async throws {
        try await files.createHostFolder(path: geminiDir)
        try await files.createHostFolder(path: configDir)
        try await files.createHostFolder(path: projectsDir)
    }

    private static func readWholeFile(at path: String, over files: any FileAccess) async throws -> Data? {
        let slice = try await files.readHostFileRange(
            RemoteFileRange(path: path, offset: 0, maxBytes: maxProjectFileBytes))
        guard let length = slice.length else { return nil }
        guard length <= UInt64(maxProjectFileBytes), UInt64(slice.data.count) == length else {
            throw AgyProjectConfigError.invalidProjectJSON(path: path)
        }
        return slice.data
    }

    private static func deduplicated(_ items: [String]) -> [String] {
        var seen: Set<String> = []
        var out: [String] = []
        for item in items where seen.insert(item).inserted {
            out.append(item)
        }
        return out
    }
}

/// Bridges any `HostServices` implementation to `AgyProjectConfigStore.FileAccess`.
struct HostServicesAgyProjectFileAccess: AgyProjectConfigStore.FileAccess {
    let services: any HostServices

    func hostHomeDirectory() async throws -> String {
        try await services.hostHomeDirectory()
    }

    func listFiles(_ request: RemoteFileListingRequest) async throws -> RemoteFileListing? {
        try await services.listFiles(request)
    }

    func readHostFileRange(_ range: RemoteFileRange) async throws -> RemoteFileSlice {
        try await services.readHostFileRange(range)
    }

    func createHostFolder(path: String) async throws {
        try await services.createHostFolder(path: path)
    }

    func replaceHostTextFile(path: String, expected: Data?, contents: Data?) async throws {
        try await services.replaceHostTextFile(path: path, expected: expected, contents: contents)
    }
}
