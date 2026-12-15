import Foundation
import Testing

@testable import Heeler

@Suite("Antigravity CLI project permission grants")
struct AgyProjectPermissionGrantTests {

    // MARK: - Smart command inference

    @Test func infersSubcommandsAndStripsVolatileArgs() throws {
        let cases: [(command: String, expectedPrimary: [String])] = [
            // Make targets + variable overrides
            (
                "HEELER_SOURCE_REVISION=e335ab3bf make kevin-testflight BUILD=88 ASC_APP_ID=6841509774",
                ["command(make kevin-testflight)"]
            ),
            (
                "cd /Users/sam/git/oss/kevin && make test-app SIM_DESTINATION='platform=iOS Simulator,id=5ADEC0B4' | tail -n 30",
                ["command(make test-app)"]
            ),
            (
                "make -C subproject build FOO=1",
                ["command(make -C subproject build)"]
            ),
            // Git with -C and multi-level subcommands
            (
                "git -C /Users/sam/git/oss/kevin push kevin HEAD:main",
                ["command(git -C /Users/sam/git/oss/kevin push)"]
            ),
            (
                "git worktree add ../wt feature/x",
                ["command(git worktree add)"]
            ),
            // Two-level CLIs (asc, gh, docker, npm, nix, swarm, xcrun)
            (
                "asc publish testflight --app 6841509774 --ipa build/export/Kevin.ipa --group \"Internal Testers\" --wait",
                ["command(asc publish testflight)"]
            ),
            (
                "/opt/homebrew/bin/asc builds list --app 6841509774",
                ["command(/opt/homebrew/bin/asc builds list)"]
            ),
            (
                "gh pr create --title 'Add feature' --body 'Details'",
                ["command(gh pr create)"]
            ),
            (
                "gh api repos/STRML/kevin/pulls/12",
                ["command(gh api)"]
            ),
            (
                "docker compose up -d --build",
                ["command(docker compose up)"]
            ),
            (
                "docker ps -a --format '{{.Names}}'",
                ["command(docker ps)"]
            ),
            (
                "NODE_ENV=test npm run test -- --watch",
                ["command(npm run test)"]
            ),
            (
                "npx jest Tests/foo.test.ts",
                ["command(npx jest)"]
            ),
            (
                "nix run /Users/sam/git/oss/local-llm/bench/studio-cluster#deploy -- --fast",
                ["command(nix run /Users/sam/git/oss/local-llm/bench/studio-cluster#deploy)"]
            ),
            (
                "xcrun simctl boot 5ADEC0B4-6DF1-44C3-BD1A-DE12F948DAFD",
                ["command(xcrun simctl boot)"]
            ),
            (
                "swarm --room kevin post 'hello world'",
                ["command(swarm --room kevin post)"]
            ),
            // Script interpreters keep interpreter + script path (never bare `bash` / `python3`)
            (
                "bash /Users/sam/git/oss/kevin/scripts/kevin-studio/build.sh --release",
                ["command(bash /Users/sam/git/oss/kevin/scripts/kevin-studio/build.sh)"]
            ),
            (
                "python3 scripts/generate-wire-types.py --schema scripts/herdr-schema.json",
                ["command(python3 scripts/generate-wire-types.py)"]
            ),
            (
                "python3 -m pytest tests/test_auth.py -k login",
                ["command(python3 -m pytest)"]
            ),
            (
                "python3 -m pip install requests",
                ["command(python3 -m pip install)"]
            ),
            // Direct executable path
            (
                "/Users/sam/git/oss/local-llm/bench/studio-cluster/queue-add job.sh",
                ["command(/Users/sam/git/oss/local-llm/bench/studio-cluster/queue-add)"]
            ),
            // SSH preserves flags + host and drops volatile remote script args
            (
                "ssh -n studio1 'bash ~/bench/ds41-tp2x2.sh borrow studio3 --both-down'",
                ["command(ssh -n studio1)"]
            ),
            (
                "ssh -o BatchMode=yes studio3 'echo ok'",
                ["command(ssh -o BatchMode=yes studio3)"]
            ),
            // Sudo preserves sudo + inner smart prefix
            (
                "sudo launchctl kickstart -k system/com.example.daemon",
                ["command(sudo launchctl kickstart)"]
            ),
            // Multi-command chain omits boilerplate & captures both real commands
            (
                "cd /Users/sam/git/oss/kevin && xcodegen generate && make archive BUILD=88 2>&1 | tee build.log",
                ["command(xcodegen generate)", "command(make archive)"]
            ),
            // Generic CLI keeps binary name without volatile positional args
            (
                "xcodebuild -project Heeler.xcodeproj -scheme Heeler test",
                ["command(xcodebuild)"]
            ),
        ]

        for testCase in cases {
            let inference = try #require(
                AgyProjectPermissionRule.inferCommand(testCase.command),
                "Expected inference for: \(testCase.command)")
            #expect(
                inference.primary.rules == testCase.expectedPrimary,
                "Mismatch for command: \(testCase.command)")
        }
    }

    @Test func sshOffersNarrowRemoteScriptAlternative() throws {
        let inference = try #require(
            AgyProjectPermissionRule.inferCommand("ssh -n studio1 'bash ~/bench/queue-status.sh --json'"))
        #expect(inference.primary.rules == ["command(ssh -n studio1)"])
        #expect(
            inference.alternatives.contains { $0.rules == ["command(ssh -n studio1 'bash ~/bench/queue-status.sh)"] })
    }

    @Test func neverReducesInlineCodeOrDestructiveCommandsToBareBinary() throws {
        let bashInline = try #require(AgyProjectPermissionRule.inferCommand("bash -c 'echo hello && rm -rf /tmp/x'"))
        #expect(bashInline.primary.isExactFallback)
        #expect(bashInline.primary.rules == ["command(bash -c 'echo hello && rm -rf /tmp/x')"])

        let rmCmd = try #require(AgyProjectPermissionRule.inferCommand("rm -rf build/derived"))
        #expect(rmCmd.primary.isExactFallback)
        #expect(rmCmd.primary.rules == ["command(rm -rf build/derived)"])
    }

    @Test func handlesTruncatedScreenCommandWhenPrefixIsBeforeEllipsis() throws {
        let inferred = try #require(
            AgyProjectPermissionRule.inferCommand("make kevin-testflight BUILD=88 ASC_APP_ID=68415…"))
        #expect(inferred.primary.rules == ["command(make kevin-testflight)"])
        #expect(!inferred.alternatives.contains { $0.rules.contains { $0.contains("…") } })

        // Cut off mid-script path -> returns nil instead of writing a broken `…` rule.
        let cutScript = AgyProjectPermissionRule.inferCommand("bash /Users/sam/git/oss/kevin/scripts/very-long-scr…")
        #expect(cutScript == nil)
    }

    @Test func infersMCPAndFileWriteRules() throws {
        let dialog = try Self.makeCommandDialog(
            command: "sleep 40; echo probe-done",
            options: [
                DialogOption(ordinal: 1, number: 1, label: "Yes, run command", role: .approve, isFocused: true),
                DialogOption(
                    ordinal: 2, number: 2,
                    label: "Yes, and always allow in this conversation for commands that start with 'sleep'",
                    role: .approvePersistent),
                DialogOption(ordinal: 3, number: 3, label: "No, cancel", role: .decline),
            ])
        let cmdInference = try #require(AgyProjectPermissionRule.infer(for: dialog))
        #expect(cmdInference.primary.rules == ["command(sleep)"])
        #expect(AgyProjectPermissionRule.safeInConversationOptionOrdinal(in: dialog, for: ["command(sleep)"]) == 2)
        // If our saved rule is narrower (`make kevin-testflight`) than agy's in-conversation (`make`), refuse option 2.
        let makeDialog = try Self.makeCommandDialog(
            command: "make kevin-testflight BUILD=88",
            options: [
                DialogOption(ordinal: 1, number: 1, label: "Yes, run command", role: .approve, isFocused: true),
                DialogOption(
                    ordinal: 2, number: 2,
                    label: "Yes, and always allow in this conversation for commands that start with 'make'",
                    role: .approvePersistent),
                DialogOption(ordinal: 3, number: 3, label: "No, cancel", role: .decline),
            ])
        #expect(
            AgyProjectPermissionRule.safeInConversationOptionOrdinal(
                in: makeDialog, for: ["command(make kevin-testflight)"]) == nil)

        // When agy offers a project-scoped `(Persist to <project>)` option with a matching
        // prefix, prefer it over in-conversation so agy reloads permissions in-process;
        // never select `(Persist to settings.json)` or a broader prefix.
        let projectPersistDialog = try Self.makeCommandDialog(
            command: "python3 .tmp/pr-triage/publish-batch.py --force",
            options: [
                DialogOption(ordinal: 1, number: 1, label: "Yes, run command", role: .approve, isFocused: true),
                DialogOption(
                    ordinal: 2, number: 2,
                    label: "Always allow 'python3 .tmp/pr-triage/publish-batch.py' in this conversation",
                    role: .approvePersistent),
                DialogOption(
                    ordinal: 3, number: 3,
                    label: "Always allow 'python3 .tmp/pr-triage/publish-batch.py' (Persist to mlx-serve)",
                    role: .approvePersistent),
                DialogOption(ordinal: 4, number: 4, label: "No, cancel", role: .decline),
            ])
        #expect(
            AgyProjectPermissionRule.safeProjectPersistOptionOrdinal(
                in: projectPersistDialog,
                for: ["command(python3 .tmp/pr-triage/publish-batch.py)"]) == 3)
        #expect(
            BlockedCardStore.agyProjectApprovalOrdinal(
                in: projectPersistDialog,
                for: ["command(python3 .tmp/pr-triage/publish-batch.py)"]) == 3)

        let globalSettingsDialog = try Self.makeCommandDialog(
            command: "python3 .tmp/pr-triage/publish-batch.py --force",
            options: [
                DialogOption(ordinal: 1, number: 1, label: "Yes, run command", role: .approve, isFocused: true),
                DialogOption(
                    ordinal: 2, number: 2,
                    label: "Always allow 'python3 .tmp/pr-triage/publish-batch.py' in this conversation",
                    role: .approvePersistent),
                DialogOption(
                    ordinal: 3, number: 3,
                    label: "Always allow 'python3 .tmp/pr-triage/publish-batch.py' (Persist to settings.json)",
                    role: .approvePersistent),
            ])
        #expect(
            AgyProjectPermissionRule.safeProjectPersistOptionOrdinal(
                in: globalSettingsDialog,
                for: ["command(python3 .tmp/pr-triage/publish-batch.py)"]) == nil)
        #expect(
            BlockedCardStore.agyProjectApprovalOrdinal(
                in: globalSettingsDialog,
                for: ["command(python3 .tmp/pr-triage/publish-batch.py)"]) == 2)

        // MCP tool dialog
        var mcpSubject = DialogSubject()
        mcpSubject.toolName = "call_mcp_tool"
        mcpSubject.command = "juice/create_generation"
        let mcpDialog = BlockedDialog(
            kind: .agyCommand, title: "Allow MCP tool?", sourceSuffix: nil, positionLabel: nil,
            body: ["juice/create_generation"], progress: nil,
            options: [
                DialogOption(ordinal: 1, number: 1, label: "Yes", role: .approve, isFocused: true),
                DialogOption(ordinal: 2, number: 2, label: "No", role: .decline),
            ],
            rows: 0..<5,
            fingerprint: DialogFingerprint(
                program: .agy, kind: .agyCommand, title: "Allow MCP tool?", sourceSuffix: nil,
                body: ["juice/create_generation"], progress: nil, options: []),
            focus: DialogFocusState(focusedOrdinal: 1), subject: mcpSubject)
        let mcpInference = try #require(AgyProjectPermissionRule.infer(for: mcpDialog))
        #expect(mcpInference.primary.rules == ["mcp(juice/create_generation)"])
        #expect(mcpInference.alternatives.contains { $0.rules == ["mcp(juice/*)"] })

        // File edit inside project root vs Application Support vs /tmp
        var editSubject = DialogSubject()
        editSubject.filePath = "/Users/sam/Library/Application Support/kevin/host-helper/config.json"
        let editDialog = BlockedDialog(
            kind: .agyFileEdit, title: "Accept this file edit?", sourceSuffix: nil, positionLabel: nil,
            body: [editSubject.filePath ?? ""], progress: nil,
            options: [
                DialogOption(ordinal: 1, number: 1, label: "Yes, accept this change", role: .approve, isFocused: true),
                DialogOption(ordinal: 2, number: 2, label: "No, reject this change", role: .decline),
            ],
            rows: 0..<5,
            fingerprint: DialogFingerprint(
                program: .agy, kind: .agyFileEdit, title: "Accept this file edit?", sourceSuffix: nil,
                body: [editSubject.filePath ?? ""], progress: nil, options: []),
            focus: DialogFocusState(focusedOrdinal: 1), subject: editSubject)
        let appSupportInference = try #require(
            AgyProjectPermissionRule.infer(
                for: editDialog,
                agentDirectory: "/Users/sam/git/oss/kevin",
                projectRoot: "/Users/sam/git/oss/kevin"))
        #expect(appSupportInference.primary.rules == ["write_file(/Users/sam/Library/Application Support/kevin)"])

        // File directly in /tmp should never whitelist all of /tmp
        editSubject.filePath = "/tmp/scratch.txt"
        let tmpDialog = BlockedDialog(
            kind: .agyFileCreate, title: "Allow creation of this file?", sourceSuffix: nil, positionLabel: nil,
            body: ["/tmp/scratch.txt"], progress: nil,
            options: editDialog.options, rows: 0..<5,
            fingerprint: editDialog.fingerprint, focus: editDialog.focus, subject: editSubject)
        let tmpInference = try #require(
            AgyProjectPermissionRule.infer(for: tmpDialog, agentDirectory: "/Users/sam/git/oss/kevin", projectRoot: "/Users/sam/git/oss/kevin"))
        #expect(tmpInference.primary.rules == ["write_file(/tmp/scratch.txt)"])

        // MCP tool dialog with project persist & in-conversation options
        let mcpWithPersist = BlockedDialog(
            kind: .agyCommand, title: "Allow MCP tool?", sourceSuffix: nil, positionLabel: nil,
            body: ["juice/create_generation"], progress: nil,
            options: [
                DialogOption(ordinal: 1, number: 1, label: "Yes, run tool", role: .approve, isFocused: true),
                DialogOption(
                    ordinal: 2, number: 2,
                    label: "Yes, and always allow tool 'juice/create_generation' in this conversation",
                    role: .approvePersistent),
                DialogOption(
                    ordinal: 3, number: 3,
                    label: "Yes, and always allow tool 'juice/create_generation' (Persist to kevin)",
                    role: .approvePersistent),
                DialogOption(ordinal: 4, number: 4, label: "No, cancel", role: .decline),
            ],
            rows: 0..<5,
            fingerprint: mcpDialog.fingerprint,
            focus: DialogFocusState(focusedOrdinal: 1),
            subject: mcpSubject)
        #expect(
            AgyProjectPermissionRule.safeProjectPersistOptionOrdinal(
                in: mcpWithPersist, for: ["mcp(juice/create_generation)"]) == 3)
        #expect(
            AgyProjectPermissionRule.safeProjectPersistOptionOrdinal(
                in: mcpWithPersist, for: ["mcp(juice/*)"]) == 3)
        #expect(
            AgyProjectPermissionRule.safeInConversationOptionOrdinal(
                in: mcpWithPersist, for: ["mcp(juice/create_generation)"]) == 2)
        #expect(
            !AgyProjectPermissionRule.needsPostPersistMerge(
                ordinal: 3, in: mcpWithPersist, for: ["mcp(juice/create_generation)"]))
        #expect(
            AgyProjectPermissionRule.needsPostPersistMerge(
                ordinal: 3, in: mcpWithPersist, for: ["mcp(juice/*)"]))

        // File edit dialog with project persist option & apostrophe in project name
        var editPersistSubject = DialogSubject()
        editPersistSubject.filePath = "/Users/sam/Library/Application Support/kevin/host-helper/config.json"
        let editWithPersist = BlockedDialog(
            kind: .agyFileEdit, title: "Accept this file edit?", sourceSuffix: nil, positionLabel: nil,
            body: [editPersistSubject.filePath ?? ""], progress: nil,
            options: [
                DialogOption(ordinal: 1, number: 1, label: "Yes, accept this change", role: .approve, isFocused: true),
                DialogOption(
                    ordinal: 2, number: 2,
                    label: "Yes, and always allow access to '/Users/sam/Library/Application Support/kevin/host-helper/config.json' (Persist to Sam's Repo)",
                    role: .approvePersistent),
                DialogOption(ordinal: 3, number: 3, label: "No, reject this change", role: .decline),
            ],
            rows: 0..<5,
            fingerprint: editDialog.fingerprint,
            focus: DialogFocusState(focusedOrdinal: 1),
            subject: editPersistSubject)
        #expect(
            AgyProjectPermissionRule.safeProjectPersistOptionOrdinal(
                in: editWithPersist,
                for: ["write_file(/Users/sam/Library/Application Support/kevin)"]) == 2)
        #expect(
            AgyProjectPermissionRule.needsPostPersistMerge(
                ordinal: 2,
                in: editWithPersist,
                for: ["write_file(/Users/sam/Library/Application Support/kevin)"]))

        // File access Read inside a protected subpath (.git) scopes to its directory instead of the whole repo root
        var readGitSubject = DialogSubject()
        readGitSubject.toolName = "Read"
        readGitSubject.filePath =
            "/work/demo-repo/.git/review-gate/feat_747-phase7-estimate-sync/preflight-run.log"
        let readGitDialog = BlockedDialog(
            kind: .agyFileAccess, title: "Allow access to this file?", sourceSuffix: nil, positionLabel: nil,
            body: ["Read: \(readGitSubject.filePath ?? "")"], progress: nil,
            options: [
                DialogOption(ordinal: 1, number: 1, label: "Yes, allow access", role: .approve, isFocused: true),
                DialogOption(ordinal: 2, number: 2, label: "No, deny access", role: .decline),
            ],
            rows: 0..<5,
            fingerprint: DialogFingerprint(
                program: .agy, kind: .agyFileAccess, title: "Allow access to this file?", sourceSuffix: nil,
                body: ["Read: \(readGitSubject.filePath ?? "")"], progress: nil, options: []),
            focus: DialogFocusState(focusedOrdinal: 1),
            subject: readGitSubject)
        let readGitInference = try #require(
            AgyProjectPermissionRule.infer(
                for: readGitDialog,
                agentDirectory: "/work/demo-repo",
                projectRoot: "/work/demo-repo"))
        #expect(
            readGitInference.primary.rules
                == ["read_file(/work/demo-repo/.git/review-gate/feat_747-phase7-estimate-sync)"])
        #expect(
            readGitInference.alternatives.contains {
                $0.rules == ["read_file(/work/demo-repo/.git/review-gate/feat_747-phase7-estimate-sync/preflight-run.log)"]
            })

        // File access Read for a protected dotfile directly in project root scopes to that exact file
        var readEnvSubject = DialogSubject()
        readEnvSubject.toolName = "Read"
        readEnvSubject.filePath = "/work/demo-repo/.env"
        let readEnvDialog = BlockedDialog(
            kind: .agyFileAccess, title: "Allow access to this file?", sourceSuffix: nil, positionLabel: nil,
            body: ["Read: /work/demo-repo/.env"], progress: nil,
            options: readGitDialog.options, rows: 0..<5,
            fingerprint: readGitDialog.fingerprint, focus: readGitDialog.focus, subject: readEnvSubject)
        let readEnvInference = try #require(
            AgyProjectPermissionRule.infer(
                for: readEnvDialog,
                agentDirectory: "/work/demo-repo",
                projectRoot: "/work/demo-repo"))
        #expect(readEnvInference.primary.rules == ["read_file(/work/demo-repo/.env)"])

        // Compound command rules still match agy's narrower project persist option and trigger post-merge
        let compoundDialog = try Self.makeCommandDialog(
            command: "xcodegen generate && make archive BUILD=114",
            options: [
                DialogOption(ordinal: 1, number: 1, label: "Yes, run command", role: .approve, isFocused: true),
                DialogOption(
                    ordinal: 2, number: 2,
                    label: "Yes, and always grant permission for 'xcodegen generate' (Persist to kevin)",
                    role: .approvePersistent),
                DialogOption(ordinal: 3, number: 3, label: "No, cancel", role: .decline),
            ])
        #expect(
            AgyProjectPermissionRule.safeProjectPersistOptionOrdinal(
                in: compoundDialog,
                for: ["command(xcodegen generate)", "command(make archive)"]) == 2)
        #expect(
            AgyProjectPermissionRule.needsPostPersistMerge(
                ordinal: 2,
                in: compoundDialog,
                for: ["command(xcodegen generate)", "command(make archive)"]))
    }

    // MARK: - AgyProjectConfigStore

    @Test func updatesExistingNamedProjectAndSkipsUUIDAndDefaultFiles() async throws {
        let fs = MockProjectFileAccess(home: "/Users/sam")
        let projectsDir = "/Users/sam/.gemini/config/projects"
        await fs.seed(
            path: "\(projectsDir)/default-cli-project.json",
            text: #"{"id":"default-cli-project","name":"CLI Project","projectResources":{}}"#)
        await fs.seed(
            path: "\(projectsDir)/06207e38-bf02-4acc-b310-adfc741f03ab.json",
            text: """
            {
              "id": "06207e38-bf02-4acc-b310-adfc741f03ab",
              "name": "uuid-match",
              "projectResources": {
                "resources": [{"folderUri": "file:///Users/sam/git/oss/kevin/Sources"}]
              }
            }
            """)
        await fs.seed(
            path: "\(projectsDir)/kevin.json",
            text: """
            {
              "id": "kevin",
              "name": "kevin",
              "extraField": true,
              "projectResources": {
                "resources": [
                  {
                    "gitFolder": {
                      "folderUri": "file:///Users/sam/git/oss/kevin",
                      "defaultBranch": "main"
                    }
                  }
                ]
              },
              "permissionGrants": {
                "permissionGrants": {
                  "allow": [
                    "command(asc builds list)"
                  ],
                  "deny": ["command(rm -rf /)"],
                  "ask": []
                }
              }
            }
            """)

        let context = AgyProjectConfigStore.ProjectContext(
            directory: "/Users/sam/git/oss/kevin/Sources/Heeler",
            repoRoot: "/Users/sam/git/oss/kevin",
            checkoutPath: "/Users/sam/git/oss/kevin",
            repoName: "kevin")

        let target = try await AgyProjectConfigStore.addAllowRules(
            ["command(asc builds list)", "command(make kevin-testflight)"],
            context: context,
            over: fs)

        #expect(target.projectID == "kevin")
        #expect(!target.createdFile)
        #expect(target.addedRules == ["command(make kevin-testflight)"])

        let savedText = try #require(await fs.text(at: "\(projectsDir)/kevin.json"))
        // Must match `agy-project-flag`'s exact sed pattern: `"folderUri": "file://..."` (no space before `:`, no `\/`).
        #expect(savedText.contains(#""folderUri": "file:///Users/sam/git/oss/kevin""#))
        #expect(!savedText.contains(#""folderUri" :"#))
        #expect(!savedText.contains(#"\/"#))
        #expect(savedText.contains(#""extraField": true"#))
        #expect(savedText.contains(#""command(rm -rf /)""#))
        #expect(savedText.contains(#""command(make kevin-testflight)""#))

        // Verify valid JSON & no duplicate rules.
        let parsed = try #require(try JSONSerialization.jsonObject(with: Data(savedText.utf8)) as? [String: Any])
        let outer = try #require(parsed["permissionGrants"] as? [String: Any])
        let inner = try #require(outer["permissionGrants"] as? [String: Any])
        let allow = try #require(inner["allow"] as? [String])
        #expect(allow == ["command(asc builds list)", "command(make kevin-testflight)"])
    }

    @Test func createsNewNamedProjectWhenNoneMatchesAndDisambiguatesCollisions() async throws {
        let fs = MockProjectFileAccess(home: "/Users/sam")
        let projectsDir = "/Users/sam/.gemini/config/projects"
        // Seed an unrelated project already named `demo.json` for a different directory.
        await fs.seed(
            path: "\(projectsDir)/demo.json",
            text: """
            {
              "id": "demo",
              "name": "demo",
              "projectResources": {
                "resources": [{"folderUri": "file:///Users/sam/other/demo"}]
              }
            }
            """)

        let context = AgyProjectConfigStore.ProjectContext(
            directory: "/Users/sam/My Projects/demo/sub",
            repoRoot: "/Users/sam/My Projects/demo",
            checkoutPath: "/Users/sam/My Projects/demo",
            repoName: "demo")

        let target = try await AgyProjectConfigStore.addAllowRules(
            ["command(make test)"],
            context: context,
            over: fs)

        #expect(target.projectID == "demo-2")
        #expect(target.createdFile)
        #expect(target.filePath == "\(projectsDir)/demo-2.json")

        let savedText = try #require(await fs.text(at: target.filePath))
        // Spaces encoded as %20 just like `agy-project-flag` expects.
        #expect(savedText.contains(#""folderUri": "file:///Users/sam/My%20Projects/demo""#))
        #expect(savedText.contains(#""command(make test)""#))
    }

    @Test func retriesOnceOnCompareAndSwapConflict() async throws {
        let fs = MockProjectFileAccess(home: "/Users/sam")
        let path = "/Users/sam/.gemini/config/projects/kevin.json"
        await fs.seed(
            path: path,
            text: """
            {
              "id": "kevin",
              "name": "kevin",
              "projectResources": {
                "resources": [{"gitFolder": {"folderUri": "file:///Users/sam/git/oss/kevin", "defaultBranch": "main"}}]
              },
              "permissionGrants": {
                "permissionGrants": {"allow": ["command(git status)"], "deny": [], "ask": []}
              }
            }
            """)
        await fs.injectSingleConflict(
            at: path,
            concurrentText: """
            {
              "id": "kevin",
              "name": "kevin",
              "projectResources": {
                "resources": [{"gitFolder": {"folderUri": "file:///Users/sam/git/oss/kevin", "defaultBranch": "main"}}]
              },
              "permissionGrants": {
                "permissionGrants": {"allow": ["command(git status)", "command(asc builds list)"], "deny": [], "ask": []}
              }
            }
            """)

        let context = AgyProjectConfigStore.ProjectContext(
            directory: "/Users/sam/git/oss/kevin",
            repoRoot: "/Users/sam/git/oss/kevin",
            checkoutPath: "/Users/sam/git/oss/kevin",
            repoName: "kevin")

        let target = try await AgyProjectConfigStore.addAllowRules(
            ["command(make test-app)"],
            context: context,
            over: fs)

        #expect(target.addedRules == ["command(make test-app)"])
        let finalText = try #require(await fs.text(at: path))
        #expect(finalText.contains(#""command(asc builds list)""#))
        #expect(finalText.contains(#""command(make test-app)""#))
    }

    // MARK: - BlockedCardStore integration

    @Test @MainActor func blockedCardStoreSavesProjectRuleThenSendsSafeApprovalKey() async throws {
        let dialogScreen = try ScreenFixture.screen("agy-30-perm-run-command-default-120x40")
        let emptyScreen = ANSIScreen(rows: [], reportedColumns: 120)
        let state = MockBlockedScreenState(screens: [dialogScreen, dialogScreen, dialogScreen, emptyScreen])
        let savedRecorder = SavedRulesRecorder()

        let context = AgyProjectConfigStore.ProjectContext(
            directory: "/Users/sam/git/oss/kevin",
            repoRoot: "/Users/sam/git/oss/kevin",
            checkoutPath: "/Users/sam/git/oss/kevin",
            repoName: "kevin")

        var io = BlockedScreenIO(
            readScreen: { await state.nextScreen() },
            sendKeys: { keys in await state.recordKeys(keys) },
            paste: { _ in })
        io.agyProjectAllowContext = { context }
        io.saveAgyProjectPermissionRules = { (rules: [String], ctx: AgyProjectConfigStore.ProjectContext) in
            await savedRecorder.record(rules: rules, context: ctx)
            return AgyProjectConfigStore.Target(
                projectID: "kevin",
                projectName: "kevin",
                filePath: "/Users/sam/.gemini/config/projects/kevin.json",
                createdFile: false,
                addedRules: rules)
        }

        let store = BlockedCardStore(
            program: .agy,
            io: io,
            timing: BlockedCardStore.Timing(
                watchInterval: .milliseconds(10),
                deliveryPollInterval: .milliseconds(5),
                pollInterval: .milliseconds(5),
                expectationWindow: .milliseconds(100),
                confirmationWindow: .milliseconds(200),
                grace: .zero,
                approvalArm: .zero,
                unreadableAfter: .milliseconds(50),
                firstUnknownRead: .milliseconds(100)))

        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let shown) = store.content else {
            Issue.record("Expected parsed agy command card")
            return
        }

        // `agy-30` is `sleep 40; echo probe-done` where agy's option 2 is in-conversation `'sleep'`.
        // Saving `command(sleep)` safely picks option 2 (digit "2").
        await store.allowForAgyProject(rules: ["command(sleep)"], shownCard: shown)

        let saved = await savedRecorder.entries
        #expect(saved.count == 1)
        #expect(saved.first?.rules == ["command(sleep)"])
        let sentKeys = await state.sentKeys
        #expect(sentKeys == [["2"]])
    }

    @Test @MainActor func blockedCardStoreDoesNotSendKeysWhenProjectSaveFails() async throws {
        let dialogScreen = try ScreenFixture.screen("agy-30-perm-run-command-default-120x40")
        let state = MockBlockedScreenState(screens: [dialogScreen, dialogScreen])

        let context = AgyProjectConfigStore.ProjectContext(
            directory: "/Users/sam/git/oss/kevin",
            repoRoot: "/Users/sam/git/oss/kevin",
            checkoutPath: "/Users/sam/git/oss/kevin",
            repoName: "kevin")

        var io = BlockedScreenIO(
            readScreen: { await state.nextScreen() },
            sendKeys: { keys in await state.recordKeys(keys) },
            paste: { _ in })
        io.agyProjectAllowContext = { context }
        io.saveAgyProjectPermissionRules = { _, _ in
            throw AgyProjectConfigError.invalidProjectJSON(path: "/Users/sam/.gemini/config/projects/kevin.json")
        }

        let store = BlockedCardStore(
            program: .agy,
            io: io,
            timing: BlockedCardStore.Timing(grace: .zero, approvalArm: .zero))

        store.update(activity: .blocked)
        await store.refresh()
        guard case .card(let shown) = store.content else {
            Issue.record("Expected parsed agy command card")
            return
        }

        await store.allowForAgyProject(rules: ["command(sleep)"], shownCard: shown)

        let sentKeys = await state.sentKeys
        #expect(sentKeys.isEmpty)
        #expect(store.progress == .ready)
        #expect(store.notice?.contains("kevin.json") == true)
    }

    @Test @MainActor func actionQueueOffersAndExecutesAgyProjectAllow() async throws {
        let dialogScreen = try ScreenFixture.screen("agy-30-perm-run-command-default-120x40")
        let state = MockBlockedScreenState(screens: [dialogScreen, dialogScreen])
        let savedRecorder = SavedRulesRecorder()

        let hostID = Host.ID()
        let agent = ConsoleAgent(
            hostID: hostID,
            hostName: "mac",
            agent: Agent(
                terminalID: "t1",
                kind: ChatProgram.agy.rawValue,
                title: "Build",
                status: .blocked,
                workspaceID: "w1",
                tabID: "tab1",
                paneID: "pane1",
                cwd: "/Users/sam/git/oss/kevin",
                revision: 1),
            workspaceLabel: "kevin",
            repositoryCheckout: RepositoryCheckout(
                repoKey: "kevin",
                repoName: "kevin",
                repoRoot: "/Users/sam/git/oss/kevin",
                checkoutPath: "/Users/sam/git/oss/kevin",
                isLinkedWorktree: false))

        let context = AgyProjectConfigStore.ProjectContext(
            directory: "/Users/sam/git/oss/kevin",
            repoRoot: "/Users/sam/git/oss/kevin",
            checkoutPath: "/Users/sam/git/oss/kevin",
            repoName: "kevin")

        var io = ActionQueueIO(
            readScreen: { _ in await state.nextScreen() },
            sendKeys: { keys, _ in await state.recordKeys(keys) },
            paste: { _, _ in },
            existingBlockedCard: { _ in nil },
            existingGenericExcerpt: { _ in nil },
            recordAnswer: { _, _ in },
            isHostReadyForInput: { _ in true },
            canWriteInline: { _ in true },
            playSuccessHaptic: {})
        io.agyProjectContext = { _ in context }
        io.saveAgyProjectPermissionRules = { (rules: [String], ctx: AgyProjectConfigStore.ProjectContext, _: ConsoleAgent) in
            await savedRecorder.record(rules: rules, context: ctx)
            return AgyProjectConfigStore.Target(
                projectID: "kevin",
                projectName: "kevin",
                filePath: "/Users/sam/.gemini/config/projects/kevin.json",
                createdFile: false,
                addedRules: rules)
        }

        let queue = ActionQueueStore(
            io: io,
            timing: ActionQueueStore.Timing(
                promptRefreshThrottle: .zero,
                screenReadTimeout: .seconds(2),
                stepPollInterval: .milliseconds(5),
                stepExpectationWindow: .milliseconds(100),
                postSendCheckDelay: .zero))

        queue.sync(agents: [agent])
        await queue.enrich(agentID: agent.id, force: true)

        let item = try #require(queue.item(for: agent.id))
        let projectChoice = try #require(item.inlineChoices.first { $0.id == "agy-project-allow" })
        #expect(projectChoice.label == "Always allow for kevin")
        #expect(projectChoice.projectAllowRules == ["command(sleep)"])

        let succeeded = await queue.performChoice(projectChoice, for: agent.id)
        #expect(succeeded)
        let saved = await savedRecorder.entries
        #expect(saved.count == 1)
        #expect(saved.first?.rules == ["command(sleep)"])
        let sentKeys = await state.sentKeys
        #expect(sentKeys == [["2"]])
    }

    // MARK: - Test helpers

    private static func makeCommandDialog(command: String, options: [DialogOption]) throws -> BlockedDialog {
        var subject = DialogSubject()
        subject.command = command
        return BlockedDialog(
            kind: .agyCommand, title: "Run this command?", sourceSuffix: nil, positionLabel: nil,
            body: [command], progress: nil, options: options, rows: 0..<6,
            fingerprint: DialogFingerprint(
                program: .agy, kind: .agyCommand, title: "Run this command?", sourceSuffix: nil,
                body: [command], progress: nil, options: options),
            focus: DialogFocusState(focusedOrdinal: 1), subject: subject)
    }
}

private actor MockProjectFileAccess: AgyProjectConfigStore.FileAccess {
    let home: String
    private var files: [String: Data] = [:]
    private var folders: Set<String> = []
    private var pendingConflict: (path: String, replacement: Data)?

    init(home: String) {
        self.home = home
    }

    func seed(path: String, text: String) {
        files[path] = Data(text.utf8)
        let dir = (path as NSString).deletingLastPathComponent
        folders.insert(dir)
    }

    func injectSingleConflict(at path: String, concurrentText: String) {
        pendingConflict = (path, Data(concurrentText.utf8))
    }

    func text(at path: String) -> String? {
        files[path].map { String(decoding: $0, as: UTF8.self) }
    }

    func hostHomeDirectory() async throws -> String {
        home
    }

    func listFiles(_ request: RemoteFileListingRequest) async throws -> RemoteFileListing? {
        let dir = request.directory.hasSuffix("/") ? String(request.directory.dropLast()) : request.directory
        var entries: [RemoteFileEntry] = []
        for path in files.keys.sorted() {
            let parent = (path as NSString).deletingLastPathComponent
            guard parent == dir else { continue }
            let name = (path as NSString).lastPathComponent
            if !request.nameSuffixes.isEmpty, !request.nameSuffixes.contains(where: { name.hasSuffix($0) }) { continue }
            let status = RemoteFileStatus(kind: .regular, size: UInt64(files[path]?.count ?? 0))
            entries.append(RemoteFileEntry(name: name, status: status))
        }
        return RemoteFileListing(entries: entries, truncated: false)
    }

    func readHostFileRange(_ range: RemoteFileRange) async throws -> RemoteFileSlice {
        guard let data = files[range.path] else {
            return RemoteFileSlice(data: Data(), length: nil)
        }
        return RemoteFileSlice(data: data, length: UInt64(data.count))
    }

    func createHostFolder(path: String) async throws {
        folders.insert(path)
    }

    func replaceHostTextFile(path: String, expected: Data?, contents: Data?) async throws {
        if let conflict = pendingConflict, conflict.path == path {
            pendingConflict = nil
            files[path] = conflict.replacement
            throw HostTextFileError.changedSinceRead
        }
        let current = files[path]
        guard current == expected else {
            throw HostTextFileError.changedSinceRead
        }
        if let contents {
            files[path] = contents
        } else {
            files.removeValue(forKey: path)
        }
    }
}

private actor MockBlockedScreenState {
    private var screens: [ANSIScreen]
    private(set) var sentKeys: [[String]] = []

    init(screens: [ANSIScreen]) {
        self.screens = screens
    }

    func nextScreen() -> ANSIScreen {
        if screens.count > 1 {
            return screens.removeFirst()
        }
        return screens[0]
    }

    func recordKeys(_ keys: [String]) {
        sentKeys.append(keys)
    }
}

private actor SavedRulesRecorder {
    private(set) var entries: [(rules: [String], context: AgyProjectConfigStore.ProjectContext)] = []

    func record(rules: [String], context: AgyProjectConfigStore.ProjectContext) {
        entries.append((rules, context))
    }
}
