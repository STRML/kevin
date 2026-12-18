import Foundation

/// A harness account alias discovered on a Host or configured in Host Accounts:
/// either a real wrapper executable on `PATH` (such as `claude-rush`,
/// `claude-sigint`, `agy-sigint`) or a config-directory profile set via the
/// harness's environment variable (such as `CLAUDE_CONFIG_DIR` or `CODEX_HOME`).
struct AgentAccountAlias: Identifiable, Hashable, Codable, Sendable {
    enum Mechanism: Hashable, Codable, Sendable {
        /// Wrapper command on PATH (e.g. `claude-rush`, `claude-sigint`, `agy-sigint`).
        case executable(String)
        /// Config directory passed through an environment variable (`variable` or
        /// the harness's default `configDirectoryVariable`).
        case configDirectory(path: String, variable: String?)
    }

    let id: String
    let kind: SupportedAgentKind
    let name: String
    let mechanism: Mechanism

    init(kind: SupportedAgentKind, name: String, mechanism: Mechanism) {
        self.kind = kind
        self.name = name
        self.mechanism = mechanism
        switch mechanism {
        case .executable(let exec):
            self.id = "\(kind.rawValue):exec:\(exec)"
        case .configDirectory(let path, _):
            self.id = "\(kind.rawValue):env:\(path)"
        }
    }

    /// Short subtitle showing whether this alias runs a wrapper binary or a config directory.
    var detailLabel: String {
        switch mechanism {
        case .executable(let exec):
            return exec == name ? String(localized: "Wrapper command") : exec
        case .configDirectory(let path, _):
            return path
        }
    }

    /// Validates that an executable alias name is a bare command on PATH with no
    /// path separators, whitespace, or shell metacharacters.
    static func isSafeExecutableName(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 64, trimmed == raw, !trimmed.contains("..") else {
            return false
        }
        guard let first = trimmed.unicodeScalars.first,
            (first.value >= 65 && first.value <= 90)
                || (first.value >= 97 && first.value <= 122)
                || (first.value >= 48 && first.value <= 57)
        else { return false }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || (scalar.value >= 48 && scalar.value <= 57)
                || scalar == "_" || scalar == "-" || scalar == "."
        }
    }

    /// Combines Host-discovered aliases (wrappers and `~/.<harness>-<label>` profiles)
    /// with configured `HostAccountsStore` rows for `kind`. Executable wrappers win
    /// over config-directory entries with the same normalized label.
    static func merged(
        discovered: [AgentAccountAlias],
        hostAccounts: [HostAccountsStore.Row],
        for kind: SupportedAgentKind,
        hostVariable: String?
    ) -> [AgentAccountAlias] {
        var result: [AgentAccountAlias] = []
        var seenNames: Set<String> = []
        var seenDirectories: Set<String> = []

        func normalizedName(_ value: String) -> String {
            value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }

        func normalizedPath(_ value: String) -> String {
            var copy = value.trimmingCharacters(in: .whitespacesAndNewlines)
            while copy.count > 1, copy.hasSuffix("/") { copy.removeLast() }
            return copy
        }

        // 1. Discovered executable wrappers first (preserve wrapper flags like --settings).
        let forKind = discovered.filter { $0.kind == kind }
        for alias in forKind {
            if case .executable = alias.mechanism {
                let key = normalizedName(alias.name)
                if seenNames.insert(key).inserted {
                    result.append(alias)
                }
            }
        }

        // 2. Discovered config-directory profiles not already covered by an executable wrapper.
        for alias in forKind {
            if case .configDirectory(let path, _) = alias.mechanism {
                let key = normalizedName(alias.name)
                let normPath = normalizedPath(path)
                if seenNames.insert(key).inserted {
                    seenDirectories.insert(normPath)
                    result.append(alias)
                }
            }
        }

        // 3. Configured HostAccounts rows (skip Default Account; that is "None / Default").
        let prefix = "\(kind.executable)-"
        for row in hostAccounts where !row.isDefault {
            guard let dir = row.directory, !dir.isEmpty else { continue }
            let normPath = normalizedPath(dir)
            let label = row.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            let candidateKey = normalizedName(label)
            let prefixedKey = normalizedName(prefix + label)
            guard !seenDirectories.contains(normPath),
                !seenNames.contains(candidateKey),
                !seenNames.contains(prefixedKey)
            else { continue }
            seenDirectories.insert(normPath)
            seenNames.insert(candidateKey)
            result.append(
                AgentAccountAlias(
                    kind: kind,
                    name: label,
                    mechanism: .configDirectory(path: dir, variable: hostVariable ?? kind.configDirectoryVariable)))
        }

        return result.sorted { lhs, rhs in
            lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }
}

/// Unified specification for launching a coding Agent on any Host, shared by both
/// `StartAgentStore` (New Agent sheet) and `HarnessCoordinatorBackend` (Kev Host Session).
struct AgentHarnessLaunchSpec: Equatable, Sendable {
    var kind: SupportedAgentKind
    var name: String
    var accountAlias: AgentAccountAlias?
    var customExecutableOverride: String?
    var preset: LaunchPreset?
    var model: String?
    var ompConfigOverlayPath: String?
    var extraArguments: [String]
    var environment: [String: String]
    var workspaceID: String?
    var cwd: String?
    var tabLabel: String?

    init(
        kind: SupportedAgentKind,
        name: String,
        accountAlias: AgentAccountAlias? = nil,
        customExecutableOverride: String? = nil,
        preset: LaunchPreset? = nil,
        model: String? = nil,
        ompConfigOverlayPath: String? = nil,
        extraArguments: [String] = [],
        environment: [String: String] = [:],
        workspaceID: String? = nil,
        cwd: String? = nil,
        tabLabel: String? = nil
    ) {
        self.kind = kind
        self.name = name
        self.accountAlias = accountAlias
        self.customExecutableOverride = customExecutableOverride
        self.preset = preset
        self.model = model
        self.ompConfigOverlayPath = ompConfigOverlayPath
        self.extraArguments = extraArguments
        self.environment = environment
        self.workspaceID = workspaceID
        self.cwd = cwd
        self.tabLabel = tabLabel
    }

    /// Whether resolving this spec needs the Host's home directory for tilde / `$HOME` expansion.
    var needsHome: Bool {
        if preset?.needsHome == true { return true }
        if case .configDirectory(let path, _) = accountAlias?.mechanism,
            path == "~" || path.hasPrefix("~/") || path.contains("$HOME") || path.contains("${HOME}")
        {
            return true
        }
        return false
    }

    /// Whether resolving this spec needs the Host's configured account folder variable.
    var needsAccountVariable: Bool {
        if preset?.accountDirectory != nil { return true }
        if case .configDirectory(_, let variable) = accountAlias?.mechanism, variable == nil {
            return true
        }
        return false
    }
}

/// Single unified builder that turns an `AgentHarnessLaunchSpec` into an
/// `AgentLaunchRequest` for `StartAgentStore` and `HarnessCoordinatorBackend`.
enum AgentLaunchBuilder {
    enum Problem: Error, Equatable, Sendable {
        case preset(LaunchPreset.Problem)
        case invalidExecutableAlias(String)

        var message: String {
            switch self {
            case .preset(let problem):
                problem.message
            case .invalidExecutableAlias(let alias):
                String(localized: "\(alias) is not a valid command alias.")
            }
        }
    }

    /// Host-side relative path for the OMP advisor-off overlay YAML file.
    static let ompNoAdvisorOverlayRelativePath = ".cache/kevin/omp-coordinator-no-advisor.yml"

    /// Minimal YAML overlay that disables OMP's passive advisor runtime for a coordinator session.
    static let ompNoAdvisorOverlayYAML = "advisor:\n  enabled: false\n"

    /// Bounded POSIX script that ensures `~/.cache/kevin/omp-coordinator-no-advisor.yml`
    /// exists on the Host and prints its resolved absolute path.
    static func ompNoAdvisorOverlaySetupScript() -> Data {
        let script = """
            set -e
            dir="$HOME/.cache/kevin"
            file="$dir/omp-coordinator-no-advisor.yml"
            mkdir -p "$dir"
            printf 'advisor:\\n  enabled: false\\n' > "$file"
            printf '%s\\n' "$file"
            """
        return Data(script.utf8)
    }

    /// Harness-specific CLI flag pair for selecting a model.
    static func modelFlags(for kind: SupportedAgentKind, model: String) -> [String] {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        switch kind {
        case .codex:
            return ["-m", trimmed]
        default:
            return ["--model", trimmed]
        }
    }

    /// Whether `arguments` already pass a model flag before `--`.
    static func hasModelFlag(in arguments: [String]) -> Bool {
        arguments.prefix { $0 != "--" }.contains { arg in
            arg == "--model" || arg == "-m" || arg.hasPrefix("--model=") || arg.hasPrefix("-m=")
        }
    }

    /// Whether `arguments` already pass `--config` before `--`.
    static func hasConfigFlag(in arguments: [String]) -> Bool {
        arguments.prefix { $0 != "--" }.contains { arg in
            arg == "--config" || arg.hasPrefix("--config=")
        }
    }

    /// Builds an `AgentLaunchRequest` combining preset, account alias (executable
    /// wrapper or config-directory env), model flag, OMP advisor-off overlay, and
    /// explicit extra arguments/environment in deterministic precedence order.
    static func buildRequest(
        _ spec: AgentHarnessLaunchSpec,
        home: String?,
        accountVariable: String?
    ) throws(Problem) -> AgentLaunchRequest {
        var arguments: [String] = []
        var environment: [String: String] = [:]
        var executableOverride: String?

        // 1. Account alias (executable wrapper or config directory env).
        if let alias = spec.accountAlias {
            switch alias.mechanism {
            case .executable(let exec):
                guard AgentAccountAlias.isSafeExecutableName(exec) else {
                    throw .invalidExecutableAlias(exec)
                }
                executableOverride = exec
            case .configDirectory(let path, let explicitVariable):
                let variable = explicitVariable ?? accountVariable ?? spec.kind.configDirectoryVariable
                guard let variable, UsageAccountFile.isVariable(variable) else {
                    throw .preset(.noFolderVariable(spec.kind))
                }
                do {
                    environment[variable] = try LaunchPreset.expandingHome(path, home: home)
                } catch {
                    throw .preset(error)
                }
            }
        }

        // 2. Explicit custom executable override (e.g. typed alias name).
        if let custom = spec.customExecutableOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
            !custom.isEmpty
        {
            guard AgentAccountAlias.isSafeExecutableName(custom) else {
                throw .invalidExecutableAlias(custom)
            }
            executableOverride = custom
        }

        // 3. Launch Preset arguments & environment (preset env wins over alias env if overlapping).
        if let preset = spec.preset {
            let presetLaunch: LaunchPreset.Launch
            do {
                presetLaunch = try preset.launch(
                    formArguments: [],
                    home: home,
                    accountVariable: accountVariable)
            } catch {
                throw .preset(error)
            }
            arguments.append(contentsOf: presetLaunch.arguments)
            for (key, value) in presetLaunch.environment {
                environment[key] = value
            }
        }

        // 4. Model selection flag (skip if preset or extra args already specify one).
        let combinedUserArgs = arguments + spec.extraArguments
        if let model = spec.model?.trimmingCharacters(in: .whitespacesAndNewlines),
            !model.isEmpty,
            !hasModelFlag(in: combinedUserArgs)
        {
            arguments.append(contentsOf: modelFlags(for: spec.kind, model: model))
        }

        // 5. OMP advisor-off overlay config (skip if user already passed --config).
        if spec.kind == .omp,
            let overlay = spec.ompConfigOverlayPath?.trimmingCharacters(in: .whitespacesAndNewlines),
            !overlay.isEmpty,
            !hasConfigFlag(in: combinedUserArgs)
        {
            arguments.append(contentsOf: ["--config", overlay])
        }

        // 6. Extra arguments and explicit environment overrides.
        arguments.append(contentsOf: spec.extraArguments)
        for (key, value) in spec.environment {
            environment[key] = value
        }

        return AgentLaunchRequest(
            kind: spec.kind.rawValue,
            name: spec.name,
            arguments: arguments,
            workspaceID: spec.workspaceID,
            cwd: spec.cwd,
            tabLabel: spec.tabLabel,
            environment: environment,
            executableOverride: executableOverride)
    }
}
