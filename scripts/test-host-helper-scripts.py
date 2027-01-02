#!/usr/bin/env python3
"""Run the Host Helper's scripts against a fake Host.

Compiles Sources/Heeler/Transport/HostHelperScript.swift with
NodeToolchainProbe.swift and a small driver, then feeds each script to every
POSIX shell found here (/bin/sh, dash, bash, ksh, busybox), as the bounded exec
does. The Host is a temporary HOME with a shell function for `uname` and PATH
stand-ins for `systemctl`, `loginctl`, `launchctl` and `node`; the stand-ins log
how they were called, so a test can see XDG_RUNTIME_DIR arrive. Needs swiftc
(agent-tools CI uses the Ubuntu image's, whose /bin/sh is dash); uses only
Python's standard library.
"""

import functools
import hashlib
import itertools
import json
import os
import plistlib
import re
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LAUNCHCTL_FIXTURES = ROOT / "plugin/test/fixtures/launchctl"
SOURCES = [
    ROOT / "Sources/Heeler/Transport/HostHelperScript.swift",
    ROOT / "Sources/Heeler/Transport/NodeToolchainProbe.swift",
    ROOT / "Sources/HeelerNotificationCore/AppIdentity.swift",
    ROOT / "scripts/fixtures/string-localized-shim.swift",
]

STUB = """
enum HerdrHostPath {
    static let pathExport = "export PATH=\\"$PATH\\""
    static func isBareHerdrCommand(_ command: String) -> Bool { command.hasPrefix("herdr ") }
}

enum RemoteShellPath {
    static func isQuotableAbsolute(_ path: String) -> Bool {
        path.hasPrefix("/") && path.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value != 0x7F }
    }
}

struct RexSocket {
    let path: String
    var isWindowsPipe: Bool { Self.isWindowsPipeAddress(path) }
    static func isWindowsPipeAddress(_ path: String) -> Bool { path.hasPrefix("npipe:////./pipe/rex-") }
}
"""

MAIN = """
import Foundation

struct Input: Decodable {
    var step: String
    var folders: [String]?
    var privateFolder: String?
    var directory: String?
    var staging: String?
    var path: String?
    var app: String?
    var arguments: [String]?
    var user: String?
    var files: [String]?
    var keeping: [String]?
    var timeZone: String?
    var claudeLimits: Bool?
    var codexLimits: Bool?
    var agyLimits: Bool?
    var session: String?
    var tmuxSocket: String?
    var storedPaths: String?
    var node: String?
    var lister: String?
    var service: String?
    var servicePath: String?
    var serviceFile: String?
    var uid: String?
    var nonce: String?
    var home: String?
    var recordFiles: [String]?
    var recordFolders: [String]?
    var quietMinutes: Int?
    var forInstall: Bool?
    var staged: [Staged]?
}

struct Staged: Decodable {
    var path: String
    var sha256: String
    var text: String?
    var uploaded: Bool?
}

let arguments = CommandLine.arguments
guard let input = try? JSONDecoder().decode(Input.self, from: Data(arguments[2].utf8)) else { exit(64) }
let nonce = input.nonce ?? "0123456789abcdef"
let service: HostHelperScript.Service =
    input.uid.map { .launchd(uid: $0, propertyList: input.servicePath ?? "") }
    ?? .systemd(unit: input.servicePath ?? "")
let step: HostHelperScript.Step
switch input.step {
case "probe": step = .probe
case "locate": step = .locate
case "listExtensionFolders":
    step = .listExtensionFolders(node: input.node ?? "", lister: input.lister ?? "", home: input.home ?? "")
case "makeFolders": step = .makeFolders(input.folders ?? [], privateFolder: input.privateFolder ?? "")
case "prepareStaging":
    step = .prepareStaging(
        directory: input.directory ?? "", staging: input.staging ?? "", folders: input.folders ?? [],
        service: service)
case "hashTree": step = .hashTree(root: input.path ?? "", forInstall: input.forInstall ?? false)
case "stageFiles":
    step = .stageFiles(
        staging: input.staging ?? "", app: input.app ?? "",
        files: (input.staged ?? []).map {
            HostHelperScript.StagedFile(
                path: $0.path, sha256: $0.sha256,
                source: $0.uploaded == true ? .uploaded : ($0.text.map { .inline(Data($0.utf8)) } ?? .installed))
        })
case "removeStaging": step = .removeStaging(directory: input.directory ?? "")
case "promote":
    step = .promote(
        staging: input.staging ?? "", app: input.app ?? "", service: service, serviceFile: input.serviceFile ?? "")
case "systemctl": step = .systemctl(input.arguments ?? [])
case "launchctl": step = .launchctl(input.arguments ?? [])
case "launchdHealth": step = .launchdHealth(service: input.service ?? "")
case "bootOutAndRemove":
    step = .bootOutAndRemove(service: input.service ?? "", propertyList: input.path ?? "")
case "enableLinger": step = .enableLinger(user: input.user ?? "")
case "removeFiles": step = .removeFiles(input.files ?? [])
case "removeEmptyFolders": step = .removeEmptyFolders(input.folders ?? [])
case "removeTree": step = .removeTree(input.path ?? "", keeping: input.keeping ?? [])
case "tidyInterruptedInstall":
    step = .tidyInterruptedInstall(
        directory: input.directory ?? "",
        record: input.recordFiles.map { HostHelperScript.RecordedPaths(files: $0, folders: input.recordFolders ?? []) },
        quietMinutes: input.quietMinutes, service: service)
case "usageQuery":
    if let tmuxSocket = input.tmuxSocket {
        step = .tmuxUsageQuery(
            timeZone: input.timeZone ?? "", claudeLimits: input.claudeLimits ?? false,
            codexLimits: input.codexLimits ?? true, agyLimits: input.agyLimits ?? true,
            socket: tmuxSocket, storedPaths: input.storedPaths)
    } else {
        step = .usageQuery(
            timeZone: input.timeZone ?? "", claudeLimits: input.claudeLimits ?? false,
            codexLimits: input.codexLimits ?? true, agyLimits: input.agyLimits ?? true,
            session: input.session ?? "")
    }
case "refreshTmuxPaths":
    step = .refreshTmuxPaths(socket: input.tmuxSocket ?? "", storedPaths: input.storedPaths ?? "")
default: exit(64)
}
let script = HostHelperScript(step, nonce: nonce)
switch arguments[1] {
case "script":
    print(script.text, terminator: "")
case "parse-probe":
    let probe = try HostHelperProbe(stdout: FileHandle.standardInput.readDataToEndOfFile(), nonce: nonce)
    let summary: [String: Any] = [
        "kernel": probe.kernel,
        "user": probe.user,
        "home": probe.locations.home,
        "data": probe.locations.dataHome,
        "config": probe.locations.configHome,
        "node": {
            switch probe.node {
            case .found(let path): return "found \\(path)"
            case .tooOld(let version): return "old \\(version)"
            case .missing: return "missing"
            }
        }() as String,
        "linger": probe.lingerOn,
        "hasSystemd": probe.hasSystemd,
        "health": probe.health.map { [$0.loadState, $0.activeState, $0.result, String($0.restarts)] } ?? [],
        "uid": probe.uid,
        "launchAgentFile": probe.launchAgentFilePresent,
        "launchdPid": probe.health?.launchd?.pid ?? 0,
        "appPresent": probe.appPresent,
        "manifest": probe.manifest.map { String(decoding: $0, as: UTF8.self) } ?? "",
        "record": probe.record.map { String(decoding: $0, as: UTF8.self) } ?? "",
        "hashes": probe.hashes,
        "hashToolMissing": probe.hashToolMissing,
        "serviceNodeGone": probe.serviceNodeGone,
        "leftovers": probe.leftovers,
        "updateFinishing": probe.updateFinishing,
    ]
    let data = try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
case "parse-extension-folders":
    let folders = try HostHelperProbe.parseExtensionFolders(
        stdout: FileHandle.standardInput.readDataToEndOfFile(), nonce: nonce)
    let summary = folders.map { [$0.path, $0.installed ? "installed" : "absent"] }
    let data = try JSONSerialization.data(withJSONObject: summary, options: [.sortedKeys])
    print(String(decoding: data, as: UTF8.self))
case "unit":
    print(HostHelperUnit.text(nodePath: arguments[3], mainPath: arguments[4]), terminator: "")
case "property-list":
    let list = try HostHelperLaunchAgent.propertyList(
        nodePath: arguments[3], mainPath: arguments[4], logPath: arguments[5])
    FileHandle.standardOutput.write(list)
default:
    exit(64)
}
"""

# The probe's fixed system locations. Tests move them under the fake root,
# so what this machine has installed cannot answer for a layout.
SYSTEM_PREFIXES = (
    "/opt/homebrew/",
    "/usr/local/",
    "/home/linuxbrew/",
    "/etc/profiles/",
    "/run/current-system/",
    "/nix/var/",
    "/snap/bin",
    "/opt/local/bin",
    "/var/lib/systemd/linger/",
)
# The system's own bin among them, moved only where the probe names it whole,
# not in the /usr/bin/env it runs.
SYSTEM_BIN = re.compile(r"(?<![\w/.-])/usr/bin(?![\w/.-])")

SYSTEMCTL = """#!/bin/sh
printf 'XDG_RUNTIME_DIR=%s args=%s\\n' "$XDG_RUNTIME_DIR" "$*" >> "$FAKE_LOG"
[ "${FAKE_SYSTEMCTL_FAILS:-}" = 1 ] && { echo 'Failed to connect to bus' >&2; exit 1; }
if [ "$2" = show ]; then
    printf 'LoadState=loaded\\nActiveState=failed\\nResult=start-limit-hit\\nNRestarts=5\\n'
fi
"""

LOGINCTL = """#!/bin/sh
printf 'loginctl %s\\n' "$*" >> "$FAKE_LOG"
if [ "$1" = show-user ]; then
    [ "${FAKE_LINGER:-}" = missing ] && exit 1
    echo "Linger=${FAKE_LINGER:-no}"
fi
if [ "$2" = enable-linger ] && [ "${FAKE_LINGER_REFUSES:-}" = 1 ]; then
    echo 'Could not enable linger: Interactive authentication required.' >&2
    exit 1
fi
"""

# launchd's own wording and exit codes, from plugin/test/fixtures/launchctl/.
LAUNCHCTL = """#!/bin/sh
printf 'launchctl %s\\n' "$*" >> "$FAKE_LOG"
if [ "$1" = print ]; then
    if [ -z "${FAKE_LAUNCHCTL_PRINT:-}" ]; then
        echo 'Bad request.' >&2
        echo 'Could not find service' >&2
        exit 113
    fi
    cat "$FAKE_LAUNCHCTL_PRINT"
    exit 0
fi
if [ -n "${FAKE_LAUNCHCTL_EXIT:-}" ]; then
    exit "$FAKE_LAUNCHCTL_EXIT"
fi
if [ -n "${FAKE_LAUNCHCTL_REFUSES:-}" ]; then
    echo 'Bootstrap failed: 5: Input/output error' >&2
    exit 5
fi
"""

NODE = """#!/bin/sh
case "$2" in
process.versions.node) echo "${FAKE_NODE_VERSION:-22.1.0}" ;;
process.execPath) echo /real/node/bin/node ;;
esac
"""

NONCE = "0123456789abcdef"

def node_stub(exec_path: str, version: str = "22.1.0") -> str:
    """A `node` that says it is the binary at exec_path, as a link or shim to it would."""
    return f"""#!/bin/sh
case "$2" in
process.versions.node) echo {version} ;;
process.execPath) echo '{exec_path}' ;;
esac
"""



def shells() -> list[str]:
    found = ["/bin/sh"]
    for name in ("dash", "bash", "ksh"):
        path = shutil.which(name)
        if path:
            found.append(path)
    busybox = shutil.which("busybox")
    if busybox:
        found.append(f"{busybox} sh")
    return found


# Logs each file a hash is asked of, then hashes it with whichever tool the Host has.
HASH_SPY = '''#!/bin/sh
for file in "$@"; do printf '%s\\n' "$file" >> "$FAKE_LOG"; done
if [ -x /usr/bin/sha256sum ]; then exec /usr/bin/sha256sum "$@"; fi
exec /usr/bin/shasum -a 256 "$@"
'''


class HelperScriptCase(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.build = Path(tempfile.mkdtemp(prefix="heeler-helper-build-"))
        (cls.build / "stub.swift").write_text(STUB)
        (cls.build / "main.swift").write_text(MAIN)
        cls.binary = cls.build / "helper"
        subprocess.run(
            ["swiftc", *map(str, SOURCES), str(cls.build / "stub.swift"),
             str(cls.build / "main.swift"), "-o", str(cls.binary)],
            check=True,
        )

    @classmethod
    def tearDownClass(cls) -> None:
        shutil.rmtree(cls.build, ignore_errors=True)

    def setUp(self) -> None:
        self.root = Path(tempfile.mkdtemp(prefix="hh-")).resolve()
        self.addCleanup(shutil.rmtree, self.root, True)
        self.home = self.root / "my home"
        self.home.mkdir()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.log = self.root / "calls.log"
        self.log.write_text("")
        self.tool("systemctl", SYSTEMCTL)
        self.tool("loginctl", LOGINCTL)
        self.tool("launchctl", LAUNCHCTL)
        self.env = {
            "HOME": str(self.home),
            "USER": "me",
            "SHELL": "/bin/sh",
            "PATH": f"{self.bin}:/usr/bin:/bin",
            "FAKE_LOG": str(self.log),
        }
        self.helper_dir = self.home / ".local/share/kevin/host-helper"

    def tool(self, name: str, body: str) -> None:
        path = self.bin / name
        path.write_text(body)
        path.chmod(0o755)

    def node_in(self, directory: Path, exec_path: str, version: str = "22.1.0") -> Path:
        directory.mkdir(parents=True, exist_ok=True)
        node = directory / "node"
        node.write_text(node_stub(exec_path, version))
        node.chmod(0o755)
        return node

    def script(self, **step) -> str:
        return self.script_text(str(self.binary), json.dumps(step))

    @staticmethod
    @functools.lru_cache(maxsize=64)
    def script_text(binary: str, step: str) -> str:
        # Bytes, decoded without universal newlines, which would turn a file's
        # CR LF into LF before the shell ever saw it.
        return subprocess.run([binary, "script", step], check=True, capture_output=True).stdout.decode()

    def run_script(self, shell: str = "/bin/sh", **step) -> subprocess.CompletedProcess:
        # A shell function overrides BusyBox's built-in uname; a PATH shim does not.
        text = 'uname() { printf "%s\\n" "${FAKE_KERNEL:-Linux}"; }\n' + self.script(**step)
        # Only the probe discovers system paths; other steps receive real paths.
        if step["step"] == "probe":
            for prefix in SYSTEM_PREFIXES:
                text = text.replace(prefix, f"{self.root}/abs{prefix}")
            text = SYSTEM_BIN.sub(f"{self.root}/abs/usr/bin", text)
        return subprocess.run(
            shell.split(), input=text, env=self.env, capture_output=True, text=True, timeout=60,
        )

    def probe(self, shell: str = "/bin/sh") -> dict:
        result = self.run_script(shell, step="probe")
        self.assertEqual(result.returncode, 0, result.stderr)
        parsed = subprocess.run(
            [str(self.binary), "parse-probe", json.dumps({"step": "probe"})],
            input="a line from .bashrc\n" + result.stdout,
            capture_output=True, text=True, check=True,
        )
        return json.loads(parsed.stdout)

    def install_tree(self, files: dict[str, str]) -> dict[str, str]:
        hashes = {}
        app = self.helper_dir / "app"
        for name, body in files.items():
            path = app / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(body)
            hashes[name] = hashlib.sha256(body.encode()).hexdigest()
        return hashes


class ProbeTests(HelperScriptCase):
    def test_reads_a_host_with_nothing_installed_under_every_shell(self) -> None:
        self.tool("node", NODE)
        for shell in shells():
            with self.subTest(shell=shell):
                probe = self.probe(shell)
                self.assertEqual(probe["user"], subprocess.run(
                    ["id", "-un"], capture_output=True, text=True, check=True).stdout.strip())
                self.assertEqual(probe["home"], str(self.home))
                self.assertEqual(probe["data"], f"{self.home}/.local/share")
                self.assertEqual(probe["config"], f"{self.home}/.config")
                self.assertEqual(probe["node"], "found /real/node/bin/node")
                self.assertFalse(probe["appPresent"])
                self.assertEqual(probe["hashes"], {})

    def test_changes_nothing_on_the_host(self) -> None:
        self.probe()
        self.assertEqual(list(self.home.iterdir()), [])

    def test_follows_the_xdg_directories_and_ignores_relative_ones(self) -> None:
        self.env["XDG_DATA_HOME"] = f"{self.root}/data"
        self.env["XDG_CONFIG_HOME"] = "relative/config"
        probe = self.probe()
        self.assertEqual(probe["data"], f"{self.root}/data")
        self.assertEqual(probe["config"], f"{self.home}/.config")

    def test_every_systemctl_call_carries_the_runtime_directory(self) -> None:
        self.probe()
        calls = [line for line in self.log.read_text().splitlines() if "args=" in line]
        self.assertEqual(len(calls), 1)
        self.assertIn(f"XDG_RUNTIME_DIR=/run/user/{os.getuid()} args=--user show kevin-host-helper.service", calls[0])
        self.env["XDG_RUNTIME_DIR"] = "/run/custom"
        self.log.write_text("")
        self.probe()
        self.assertIn("XDG_RUNTIME_DIR=/run/custom ", self.log.read_text())

    def test_reads_the_units_state_result_and_restart_count(self) -> None:
        self.assertEqual(self.probe()["health"], ["loaded", "failed", "start-limit-hit", "5"])

    def test_a_user_manager_nobody_can_reach_reads_as_unreachable(self) -> None:
        self.env["FAKE_SYSTEMCTL_FAILS"] = "1"
        probe = self.probe()
        self.assertEqual(probe["health"], [])
        self.assertTrue(probe["hasSystemd"])

    def test_a_host_without_systemd_says_so(self) -> None:
        (self.bin / "systemctl").unlink()
        self.env["PATH"] = str(self.bin) + ":" + str(self.root / "tools")
        tools = self.root / "tools"
        tools.mkdir()
        for name in ("id", "od", "tr", "find", "sed", "tail", "mktemp", "rm", "sleep", "cat"):
            found = shutil.which(name)
            if found:
                (tools / name).symlink_to(found)
        self.assertFalse(self.probe()["hasSystemd"])

    def test_linger_from_loginctl_and_from_loginds_file(self) -> None:
        self.env["FAKE_LINGER"] = "yes"
        self.assertTrue(self.probe()["linger"])
        self.env["FAKE_LINGER"] = "no"
        self.assertFalse(self.probe()["linger"])
        self.env["FAKE_LINGER"] = "missing"
        self.assertFalse(self.probe()["linger"])
        user = subprocess.run(["id", "-un"], capture_output=True, text=True, check=True).stdout.strip()
        linger = self.root / "abs/var/lib/systemd/linger" / user
        linger.parent.mkdir(parents=True)
        linger.touch()
        self.assertTrue(self.probe()["linger"])
        self.env["FAKE_LINGER"] = "no"
        self.assertFalse(self.probe()["linger"])

    def test_node_missing_and_too_old(self) -> None:
        self.assertEqual(self.probe()["node"], "missing")
        self.tool("node", NODE)
        self.env["FAKE_NODE_VERSION"] = "18.19.0"
        self.assertEqual(self.probe()["node"], "old 18.19.0")

    def test_a_node_another_program_bundles_is_passed_over(self) -> None:
        # mise's shim runs whatever active tool exposes `node`: here cursor-agent's own.
        shims = self.home / ".local/share/mise/shims"
        self.node_in(shims, f"{self.root}/mise/installs/cursor-agent/1/dist-package/node", "26.12.1")
        volta = f"{self.root}/volta/tools/image/node/22.1.0/bin/node"
        self.node_in(self.home / ".volta/bin", volta)
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.probe(shell)["node"], f"found {volta}")

    def test_only_a_bundled_node_reads_as_missing_not_too_old(self) -> None:
        self.node_in(
            self.home / ".local/share/mise/shims",
            f"{self.root}/mise/installs/cursor-agent/1/dist-package/node", "18.20.0")
        self.node_in(self.bin, f"{self.root}/.vscode-server/bin/0123abcd/node", "18.20.0")
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.probe(shell)["node"], "missing")

    def test_a_bundled_node_first_on_the_path_gives_way_to_a_later_one(self) -> None:
        # A fish config.fish that activates mise puts cursor-agent's runtime
        # ahead of the system's Node.js on the exec's PATH.
        bundled = self.root / "mise/installs/cursor-agent/latest/dist-package"
        self.node_in(bundled, f"{bundled}/node")
        system = self.root / "system/bin"
        self.node_in(system, "/usr/bin/node")
        self.env["PATH"] = f"{bundled}:{system}:{self.env['PATH']}"
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.probe(shell)["node"], "found /usr/bin/node")

    def test_a_bundled_node_first_on_the_login_shells_path_gives_way_to_a_later_one(self) -> None:
        bundled = self.root / "mise/installs/cursor-agent/latest/dist-package"
        self.node_in(bundled, f"{bundled}/node")
        system = self.root / "system/bin"
        self.node_in(system, "/usr/bin/node")
        self.tool("fish", f'#!/bin/sh\necho "PATH=/wrong"\nPATH="{bundled}:{system}:/usr/bin:/bin" exec /usr/bin/env\n')
        self.env["SHELL"] = str(self.bin / "fish")
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.probe(shell)["node"], "found /usr/bin/node")

    def test_a_distributions_versioned_binary_is_found(self) -> None:
        # Fedora's /usr/bin/node links to node-22; openSUSE's to node22.
        for binary in ("/usr/bin/node-22", "/usr/bin/node22", "/usr/bin/nodejs22"):
            self.node_in(self.bin, binary)
            for shell in shells():
                with self.subTest(binary=binary, shell=shell):
                    self.assertEqual(self.probe(shell)["node"], f"found {binary}")
        for binary in ("/opt/tool/libexec/node-22", "/usr/bin/node-gyp", "/usr/bin/node22/lib/node"):
            self.node_in(self.bin, binary)
            with self.subTest(binary=binary):
                self.assertEqual(self.probe()["node"], "missing")

    def test_a_managers_default_link_is_named_as_found(self) -> None:
        alias = self.home / ".local/share/fnm/aliases/default/bin"
        self.node_in(alias, f"{self.root}/fnm/node-versions/v22.1.0/installation/bin/node")
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.probe(shell)["node"], f"found {alias}/node")

    def test_homebrews_bin_is_named_rather_than_its_cellar(self) -> None:
        brew = self.root / "abs/opt/homebrew/bin"
        self.node_in(brew, f"{self.root}/abs/opt/homebrew/Cellar/node/24.1.0/bin/node", "24.1.0")
        self.assertEqual(self.probe()["node"], f"found {brew}/node")

    def test_the_systems_bin_is_named_rather_than_the_binary_it_leads_to(self) -> None:
        # Fedora's /usr/bin/node is the alternatives link dnf keeps on its current Node.js.
        usr_bin = self.root / "abs/usr/bin"
        self.node_in(usr_bin, "/usr/bin/node-22")
        self.assertEqual(self.probe()["node"], f"found {usr_bin}/node")
        self.env["PATH"] = f"{usr_bin}:{self.env['PATH']}"
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.probe(shell)["node"], f"found {usr_bin}/node")

    def test_homebrews_bin_on_the_path_is_named_rather_than_its_cellar(self) -> None:
        # A fish config.fish that runs `brew shellenv` puts it on the exec's PATH.
        brew = self.root / "abs/opt/homebrew/bin"
        self.node_in(brew, f"{self.root}/abs/opt/homebrew/Cellar/node/24.1.0/bin/node", "24.1.0")
        self.env["PATH"] = f"{brew}:{self.env['PATH']}"
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.probe(shell)["node"], f"found {brew}/node")

    def test_another_directory_on_the_path_is_named_by_the_binary_it_runs(self) -> None:
        # fnm's per-shell link, which goes when that shell does.
        shell_link = self.root / "fnm_multishells/123_456/bin"
        binary = f"{self.root}/fnm/node-versions/v22.1.0/installation/bin/node"
        self.node_in(shell_link, binary)
        self.env["PATH"] = f"{shell_link}:{self.env['PATH']}"
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.probe(shell)["node"], f"found {binary}")

    def test_a_shim_is_named_by_the_binary_it_runs(self) -> None:
        binary = f"{self.root}/mise/installs/node/24.13.1/bin/node"
        self.node_in(self.home / ".local/share/mise/shims", binary, "24.13.1")
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.probe(shell)["node"], f"found {binary}")

    def test_reads_the_installed_manifest_record_and_hashes(self) -> None:
        hashes = self.install_tree({"main.js": "one\n", "shared/a b.js": "two\n", "manifest.json": "{\"v\":1}\n"})
        hashes.pop("manifest.json")
        (self.helper_dir / "installed.json").write_text('{"files":["é"]}')
        for shell in shells():
            with self.subTest(shell=shell):
                probe = self.probe(shell)
                self.assertTrue(probe["appPresent"])
                self.assertEqual(probe["manifest"], '{"v":1}\n')
                self.assertEqual(probe["record"], '{"files":["é"]}')
                self.assertEqual(probe["hashes"], hashes)


class ServiceNodeTests(HelperScriptCase):
    """Whether the Node.js the service names can still run, which a live process never shows."""

    LABEL = "com.samuelreed.kevin.host-helper"

    def node_path(self, name: str = "node", exists: bool = True) -> Path:
        node = self.root / "keg 24%" / "bin" / name
        if exists:
            node.parent.mkdir(parents=True, exist_ok=True)
            node.write_text("#!/bin/sh\n")
            node.chmod(0o755)
        return node

    def write_unit(self, node: Path | str) -> None:
        unit = subprocess.run(
            [str(self.binary), "unit", '{"step":"locate"}', str(node), f"{self.helper_dir}/app/main.js"],
            capture_output=True, text=True, check=True,
        ).stdout
        path = self.home / ".config/systemd/user/kevin-host-helper.service"
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(unit)

    def use_print_naming(self, node: Path) -> None:
        text = (LAUNCHCTL_FIXTURES / "running.txt").read_text()
        printed = self.root / "print.txt"
        printed.write_text(text.replace("\tprogram = /opt/homebrew/bin/node", f"\tprogram = {node}"))
        self.env["FAKE_LAUNCHCTL_PRINT"] = str(printed)
        self.env["FAKE_KERNEL"] = "Darwin"

    def test_a_unit_whose_node_has_gone_says_so_under_every_shell(self) -> None:
        self.write_unit(self.node_path(exists=False))
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertTrue(self.probe(shell)["serviceNodeGone"])

    def test_a_unit_whose_node_runs_says_nothing(self) -> None:
        self.write_unit(self.node_path())
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertFalse(self.probe(shell)["serviceNodeGone"])

    def test_a_node_that_is_not_executable_counts_as_gone(self) -> None:
        node = self.node_path()
        node.chmod(0o644)
        self.write_unit(node)
        self.assertTrue(self.probe()["serviceNodeGone"])

    def test_a_host_with_no_unit_says_nothing(self) -> None:
        self.assertFalse(self.probe()["serviceNodeGone"])

    def test_a_path_the_check_cannot_read_back_says_nothing(self) -> None:
        self.write_unit(self.root / "a\\b" / "node")
        self.assertFalse(self.probe()["serviceNodeGone"])

    def test_a_launchagent_whose_node_has_gone_says_so_under_every_shell(self) -> None:
        self.use_print_naming(self.node_path(exists=False))
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertTrue(self.probe(shell)["serviceNodeGone"])

    def test_a_launchagent_whose_node_runs_says_nothing(self) -> None:
        self.use_print_naming(self.node_path())
        self.assertFalse(self.probe()["serviceNodeGone"])

    def test_an_agent_launchd_does_not_hold_says_nothing(self) -> None:
        self.env["FAKE_KERNEL"] = "Darwin"
        self.assertFalse(self.probe()["serviceNodeGone"])


class InstallStepTests(HelperScriptCase):
    def test_make_folders_says_which_it_created_and_makes_them_private(self) -> None:
        (self.home / ".config").mkdir()
        folders = [str(self.home / ".config"), str(self.home / ".config/a"), str(self.home / ".config/a/b")]
        result = self.run_script(step="makeFolders", folders=folders, privateFolder=folders[-1])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            [line for line in result.stdout.splitlines() if line.startswith("created")],
            [f"created {folders[1]}", f"created {folders[2]}"],
        )
        self.assertEqual(stat.S_IMODE(Path(folders[2]).stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(Path(folders[1]).stat().st_mode), 0o700)

    def test_make_folders_that_fails_partway_says_which_it_created_and_ends_its_frame(self) -> None:
        (self.home / "taken").write_text("a file")
        made = self.home / "made"
        folders = [str(made), str(self.home / "taken"), str(self.home / "never")]
        result = self.run_script(step="makeFolders", folders=folders, privateFolder=folders[0])
        self.assertEqual(result.returncode, 1)
        self.assertEqual(
            [line for line in result.stdout.splitlines() if line.startswith("created")],
            [f"created {made}"],
        )
        self.assertTrue(result.stdout.rstrip().endswith(" end"), result.stdout)
        self.assertFalse((self.home / "never").exists())

    def test_make_folders_tightens_an_existing_private_folder(self) -> None:
        folder = self.home / "open"
        folder.mkdir(mode=0o755)
        self.run_script(step="makeFolders", folders=[str(folder)], privateFolder=str(folder))
        self.assertEqual(stat.S_IMODE(folder.stat().st_mode), 0o700)

    def test_prepare_staging_clears_a_previous_app_and_keeps_every_staging_folder(self) -> None:
        self.helper_dir.mkdir(parents=True)
        (self.helper_dir / "staging-old").mkdir()
        (self.helper_dir / "app.old-1").mkdir()
        (self.helper_dir / "notifications.json").write_text("{}")
        staging = self.helper_dir / "staging-new"
        result = self.run_script(
            step="prepareStaging", directory=str(self.helper_dir), staging=str(staging),
            folders=[str(staging / "shared/delivery")])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(
            sorted(path.name for path in self.helper_dir.iterdir()),
            ["notifications.json", "staging-new", "staging-old"])
        self.assertEqual(stat.S_IMODE((staging / "shared/delivery").stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(staging.stat().st_mode), 0o700)

    def test_prepare_staging_resumes_a_staging_folder_with_its_files(self) -> None:
        staging = self.helper_dir / "staging-same"
        (staging / "shared").mkdir(parents=True)
        (staging / "main.js").write_text("one\n")
        result = self.run_script(
            step="prepareStaging", directory=str(self.helper_dir), staging=str(staging),
            folders=[str(staging / "shared")])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual((staging / "main.js").read_text(), "one\n")

    def test_prepare_staging_refuses_a_staging_name_that_is_a_link(self) -> None:
        self.helper_dir.mkdir(parents=True)
        elsewhere = self.home / "elsewhere"
        elsewhere.mkdir()
        staging = self.helper_dir / "staging-same"
        os.symlink(elsewhere, staging)
        result = self.run_script(
            step="prepareStaging", directory=str(self.helper_dir), staging=str(staging), folders=[])
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list(elsewhere.iterdir()), [])

    def test_hash_tree_lists_files_but_the_manifest(self) -> None:
        hashes = self.install_tree({"main.js": "one\n", "manifest.json": "{}\n"})
        result = self.run_script(step="hashTree", path=str(self.helper_dir / "app"))
        self.assertIn(f"hash {hashes['main.js']} main.js", result.stdout)
        self.assertNotIn("manifest.json", result.stdout)

    def test_hash_tree_for_an_install_lists_the_manifest_and_flags_what_is_no_plain_file(self) -> None:
        staging = self.helper_dir / "staging-1"
        (staging / "sub").mkdir(parents=True)
        (staging / "main.js").write_text("one\n")
        (staging / "manifest.json").write_text("{}\n")
        os.symlink("/etc/hostname", staging / "sub/link.js")
        result = self.run_script(step="hashTree", path=str(staging), forInstall=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"hash {hashlib.sha256(b'one\n').hexdigest()} main.js", result.stdout)
        self.assertIn(f"hash {hashlib.sha256(b'{}\n').hexdigest()} manifest.json", result.stdout)
        self.assertIn("foreign sub/link.js", result.stdout)
        self.assertNotIn("hash " + hashlib.sha256(b"x").hexdigest(), result.stdout)
        self.assertEqual(result.stdout.count("scan-end 0"), 4)

    def test_hash_tree_for_an_install_flags_a_file_too_big_to_be_the_helpers(self) -> None:
        staging = self.helper_dir / "staging-1"
        staging.mkdir(parents=True)
        with open(staging / "big.bin", "wb") as big:
            big.truncate(5 * 1024 * 1024)
        (staging / "main.js").write_text("one\n")
        self.tool("sha256sum", HASH_SPY)
        result = self.run_script(step="hashTree", path=str(staging), forInstall=True)
        self.assertIn("foreign big.bin", result.stdout)
        self.assertIn(f"hash {hashlib.sha256(b'one\n').hexdigest()} main.js", result.stdout)
        opened = self.log.read_text()
        self.assertIn("main.js", opened)
        self.assertNotIn("big.bin", opened)

    def test_hash_tree_for_an_install_fails_closed_on_a_file_it_cannot_read(self) -> None:
        if os.geteuid() == 0:
            self.skipTest("root reads everything")
        staging = self.helper_dir / "staging-1"
        staging.mkdir(parents=True)
        (staging / "main.js").write_text("one\n")
        (staging / "main.js").chmod(0)
        self.addCleanup((staging / "main.js").chmod, 0o600)
        result = self.run_script(step="hashTree", path=str(staging), forInstall=True)
        self.assertNotEqual(result.stdout.count("scan-end 0"), 4)
        self.assertRegex(result.stdout, r"scan-end [1-9]")

    def test_hash_tree_for_an_install_cuts_a_flood_so_it_cannot_read_as_complete(self) -> None:
        staging = self.helper_dir / "staging-1"
        staging.mkdir(parents=True)
        for number in range(2100):
            (staging / f"f{number}.js").write_text("x")
        result = self.run_script(step="hashTree", path=str(staging), forInstall=True)
        self.assertLessEqual(result.stdout.count("hash "), 2001)
        self.assertNotEqual(result.stdout.count("scan-end 0"), 4)

    def test_hash_tree_for_an_install_flags_a_staging_root_that_is_a_link(self) -> None:
        elsewhere = self.home / "elsewhere"
        elsewhere.mkdir()
        (elsewhere / "main.js").write_text("one\n")
        staging = self.helper_dir / "staging-1"
        self.helper_dir.mkdir(parents=True)
        os.symlink(elsewhere, staging)
        result = self.run_script(step="hashTree", path=str(staging), forInstall=True)
        self.assertIn("foreign", result.stdout)
        self.assertNotIn("main.js", result.stdout)

    def test_stage_files_copies_only_a_file_that_is_the_users_own(self) -> None:
        text = self.script(
            step="stageFiles", staging=str(self.helper_dir / "staging-1"), app=str(self.helper_dir / "app"),
            staged=[{"path": "main.js", "sha256": self.sha("one\n")}])
        self.assertIn(f"[ -O '{self.helper_dir / 'app/main.js'}' ]", text)

    def stage(self, staging: Path, files: list[dict]) -> subprocess.CompletedProcess:
        return self.run_script(
            step="stageFiles", staging=str(staging), app=str(self.helper_dir / "app"), staged=files)

    @staticmethod
    def sha(text: str) -> str:
        return hashlib.sha256(text.encode()).hexdigest()

    def test_stage_files_lands_each_file_only_once_its_hash_matches(self) -> None:
        staging = self.helper_dir / "staging-1"
        (staging / "sub").mkdir(parents=True)
        result = self.stage(staging, [
            {"path": "main.js", "sha256": self.sha("one\n"), "text": "one\n"},
            {"path": "sub/tail.js", "sha256": self.sha("tail"), "text": "tail"},
            {"path": "empty.js", "sha256": self.sha(""), "text": ""},
            {"path": "bad.js", "sha256": self.sha("expected"), "text": "other"},
        ])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("staged main.js", result.stdout)
        self.assertIn("staged sub/tail.js", result.stdout)
        self.assertIn("staged empty.js", result.stdout)
        self.assertIn("mismatch bad.js", result.stdout)
        self.assertEqual((staging / "sub/tail.js").read_bytes(), b"tail")
        self.assertEqual((staging / "empty.js").read_bytes(), b"")
        self.assertFalse((staging / "bad.js").exists())
        self.assertEqual(sorted(path.name for path in staging.iterdir()), ["empty.js", "main.js", "sub"])
        self.assertEqual(stat.S_IMODE((staging / "main.js").stat().st_mode), 0o600)

    def test_stage_files_keeps_text_a_shell_would_change(self) -> None:
        staging = self.helper_dir / "staging-1"
        staging.mkdir(parents=True)
        body = "const a = `$HOME \\n ${x}`;\n  indented\\\n\u00e9\r\n"
        result = self.stage(staging, [{"path": "odd.js", "sha256": self.sha(body), "text": body}])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("staged odd.js", result.stdout, result.stdout + result.stderr)
        self.assertEqual((staging / "odd.js").read_bytes(), body.encode())

    def test_stage_files_copies_from_the_helper_in_place_and_never_through_a_link(self) -> None:
        self.install_tree({"main.js": "one\n", "sub/two.js": "two\n"})
        os.symlink(self.helper_dir / "app/main.js", self.helper_dir / "app/via-link.js")
        staging = self.helper_dir / "staging-1"
        (staging / "sub").mkdir(parents=True)
        result = self.stage(staging, [
            {"path": "main.js", "sha256": self.sha("one\n")},
            {"path": "sub/two.js", "sha256": self.sha("two\n")},
            {"path": "via-link.js", "sha256": self.sha("one\n")},
            {"path": "gone.js", "sha256": self.sha("x")},
            {"path": "main.js", "sha256": self.sha("not it")},
        ])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("staged main.js", result.stdout)
        self.assertIn("staged sub/two.js", result.stdout)
        self.assertIn("mismatch via-link.js", result.stdout)
        self.assertIn("mismatch gone.js", result.stdout)
        self.assertIn("mismatch main.js", result.stdout)
        self.assertEqual((staging / "sub/two.js").read_text(), "two\n")
        self.assertFalse((staging / "via-link.js").exists())
        self.assertEqual(sorted(path.name for path in staging.iterdir()), ["main.js", "sub"])

    def test_stage_files_refuses_a_copy_through_a_linked_folder(self) -> None:
        self.install_tree({"real/two.js": "two\n"})
        os.symlink(self.helper_dir / "app/real", self.helper_dir / "app/via")
        staging = self.helper_dir / "staging-1"
        (staging / "via").mkdir(parents=True)
        result = self.stage(staging, [{"path": "via/two.js", "sha256": self.sha("two\n")}])
        self.assertIn("mismatch via/two.js", result.stdout)
        self.assertEqual(list((staging / "via").iterdir()), [])

    def test_stage_files_takes_in_an_sftp_file_only_when_its_hash_matches(self) -> None:
        staging = self.helper_dir / "staging-1"
        staging.mkdir(parents=True)
        (staging / "good.bin.upload").write_bytes(b"good")
        (staging / "bad.bin.upload").write_bytes(b"bad")
        result = self.stage(staging, [
            {"path": "good.bin", "sha256": hashlib.sha256(b"good").hexdigest(), "uploaded": True},
            {"path": "bad.bin", "sha256": hashlib.sha256(b"expected").hexdigest(), "uploaded": True},
            {"path": "absent.bin", "sha256": hashlib.sha256(b"x").hexdigest(), "uploaded": True},
        ])
        self.assertIn("staged good.bin", result.stdout)
        self.assertIn("mismatch bad.bin", result.stdout)
        self.assertIn("mismatch absent.bin", result.stdout)
        self.assertEqual(sorted(path.name for path in staging.iterdir()), ["good.bin"])

    def test_a_stage_script_cut_short_stages_nothing(self) -> None:
        staging = self.helper_dir / "staging-1"
        staging.mkdir(parents=True)
        files = [
            {"path": "one.js", "sha256": self.sha("one\n"), "text": "one\n"},
            {"path": "two.js", "sha256": self.sha("two\n"), "text": "two\n"},
        ]
        text = self.script(
            step="stageFiles", staging=str(staging), app=str(self.helper_dir / "app"), staged=files)
        whole = subprocess.run(["/bin/sh"], input=text, env=self.env, capture_output=True, text=True)
        self.assertEqual(sorted(path.name for path in staging.iterdir()), ["one.js", "two.js"], whole.stderr)
        for path in staging.iterdir():
            path.unlink()
        # Cut after the first file's complete record, as a link lost between files would.
        cut = text[: text.index("__h_land 'two.js'")]
        cut = cut[: cut.rindex("cat <<")]
        result = subprocess.run(["/bin/sh"], input=cut, env=self.env, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(list(staging.iterdir()), [])

    def test_remove_staging_clears_every_staging_folder_and_nothing_else(self) -> None:
        for name in ("staging-a", "staging-b"):
            (self.helper_dir / name / "sub").mkdir(parents=True)
            (self.helper_dir / name / "sub/main.js").write_text("x")
        (self.helper_dir / "notifications.json").write_text("{}")
        self.install_tree({"main.js": "one\n"})
        result = self.run_script(step="removeStaging", directory=str(self.helper_dir))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(sorted(path.name for path in self.helper_dir.iterdir()), ["app", "notifications.json"])

    def test_systemctl_carries_the_runtime_directory_and_reports_failure(self) -> None:
        result = self.run_script(step="systemctl", arguments=["enable", "kevin-host-helper.service"])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            f"XDG_RUNTIME_DIR=/run/user/{os.getuid()} args=--user enable kevin-host-helper.service",
            self.log.read_text())
        self.env["FAKE_SYSTEMCTL_FAILS"] = "1"
        result = self.run_script(step="systemctl", arguments=["daemon-reload"])
        self.assertEqual(result.returncode, 1)
        self.assertIn("Failed to connect to bus", result.stderr)
        self.assertIn(f"{NONCE} end", result.stdout)

    def test_a_linger_refusal_comes_back_without_asking(self) -> None:
        self.env["FAKE_LINGER_REFUSES"] = "1"
        result = self.run_script(step="enableLinger", user="me")
        self.assertEqual(result.returncode, 1)
        self.assertIn("Interactive authentication required", result.stderr)
        self.assertIn("loginctl --no-ask-password enable-linger me", self.log.read_text())

    def test_the_unit_runs_under_systemd_quoting(self) -> None:
        text = subprocess.run(
            [str(self.binary), "unit", '{"step":"locate"}', "/opt/no de/bin/node", "/home/100%/app/main.js"],
            capture_output=True, text=True, check=True,
        ).stdout
        self.assertIn('ExecStart="/opt/no de/bin/node" "/home/100%%/app/main.js"\n', text)
        self.assertIn("Restart=always\n", text)
        self.assertIn("WantedBy=default.target\n", text)


# A service manager that runs whatever `app/main.js` was there when it was started:
# `refuses` does not start, `dies` has no process, `flaps` is another each time.
RUNNER = """#!/bin/sh
state=$FAKE_STATE
app=$FAKE_APP
start() {
    if grep -q refuses "$app/main.js"; then echo 'Bootstrap failed: 5: Input/output error' >&2; exit 5; fi
    cp "$app/main.js" "$state/running"
}
pid() {
    running=
    [ ! -e "$state/running" ] || running=$(cat "$state/running")
    case "$running" in
    '' | *dies*) ;;
    *flaps*) cat "$state/count" ;;
    *) echo 41 ;;
    esac
}
"""

SYSTEMD_RUNNER = RUNNER + """
case "$2" in
stop)
    [ -z "${FAKE_STOP_REFUSES:-}" ] || { echo 'Job canceled.' >&2; exit 1; }
    [ -z "${FAKE_UNIT_STATE:-}" ] || { echo "Failed to stop $3: Unit $3 not loaded." >&2; exit 5; }
    rm -f "$state/running" ;;
restart) start ;;
show)
    case "$*" in
    *LoadState*) printf '%s\\n' ${FAKE_UNIT_STATE:-LoadState=loaded ActiveState=active} ;;
    *) echo "MainPID=$(pid | sed 's/^$/0/')" ;;
    esac ;;
esac
"""

LAUNCHD_RUNNER = RUNNER + """
case "$1" in
bootout)
    [ -z "${FAKE_STOP_REFUSES:-}" ] || { echo 'Boot-out failed: 9: Bad file descriptor' >&2; exit 9; }
    [ -e "$state/running" ] || { echo 'Boot-out failed: 3: No such process' >&2; exit 3; }
    rm -f "$state/running" ;;
bootstrap)
    [ ! -e "$state/running" ] || { echo 'Bootstrap failed: 5: Input/output error' >&2; exit 5; }
    start ;;
print)
    [ -e "$state/running" ] || { echo 'Could not find service' >&2; exit 113; }
    printf 'service = {\\n\\tenvironment = {\\n\\t\\tpid = 7\\n\\t}\\n'
    found=$(pid)
    [ -z "$found" ] || printf '\\tpid = %s\\n' "$found"
    echo '}' ;;
esac
"""

# Counts every command a script runs, and ends the whole exec at the one asked for,
# as its watchdog does with `kill -KILL 0`, or holds it there until told to go on.
COUNTED = """#!/bin/sh
counter=$FAKE_STATE/${{FAKE_COUNTER:-count}}
read -r count < "$counter"
count=$((count + 1))
echo "$count" > "$counter"
echo "{name} $*" >> "$FAKE_LOG"
if [ "$count" = "${{FAKE_HOLD_BEFORE:-}}" ]; then
    : > "$FAKE_STATE/held"
    while [ ! -e "$FAKE_STATE/go" ]; do /bin/sleep 0.01; done
fi
[ "$count" != "${{FAKE_DIE_BEFORE:-}}" ] || kill -KILL 0
'{real}' "$@"
code=$?
[ "$count" != "${{FAKE_DIE_AFTER:-}}" ] || kill -KILL 0
exit "$code"
"""


class PromoteCase:
    """Replacing the Helper in one exec: it settles on the new one, running, or on
    the old one, running, whatever stops it where."""

    NEW_SERVICE = "new service's file\\n$HOME `id`\n"

    def setUp(self) -> None:
        super().setUp()
        self.state = self.root / "state"
        self.state.mkdir()
        self.app = self.helper_dir / "app"
        self.service = self.home / "services/it's kevin"
        self.service.parent.mkdir()
        self.env |= {"FAKE_STATE": str(self.state), "FAKE_APP": str(self.app)}
        (self.root / "real").mkdir()
        runner = self.root / "real" / self.MANAGER
        runner.write_text(self.RUNNER)
        runner.chmod(0o755)
        for name in ("mv", "cp", "rm", "mkdir", "rmdir", "find"):
            self.tool(name, COUNTED.format(name=name, real=shutil.which(name, path="/bin:/usr/bin")))
        self.tool(self.MANAGER, COUNTED.format(name=self.MANAGER, real=runner))
        self.tool("sleep", COUNTED.format(name="sleep", real=shutil.which("true", path="/bin:/usr/bin")))

    def host(self, old: str | None = "old", new: str = "new") -> None:
        """A Host with `old` running and `new` staged."""
        for path in (self.helper_dir, self.state, self.service):
            shutil.rmtree(path, True) if path.is_dir() else path.unlink(missing_ok=True)
        self.state.mkdir()
        (self.state / "count").write_text("0\n")
        self.log.write_text("")
        self.helper_dir.mkdir(parents=True)
        (self.helper_dir / "installed.json").write_text("the merged record")
        (self.helper_dir / "notifications.json").write_text("{}")
        if old is not None:
            self.install_tree({"main.js": old, "shared/a.js": old})
            self.service.write_text("old service")
            (self.state / "running").write_text(old)
        self.staging = self.helper_dir / ("staging-" + "a" * 64)
        (self.staging / "shared").mkdir(parents=True)
        (self.staging / "main.js").write_text(new)
        (self.staging / "shared/a.js").write_text(new)

    def step(self, step: str, **fields) -> dict:
        uid = {"uid": "501"} if self.MANAGER == "launchctl" else {}
        return {"step": step, "servicePath": str(self.service), "directory": str(self.helper_dir), **uid, **fields}

    def spawn(self, step: dict, shell: str = "/bin/sh", **env) -> subprocess.Popen:
        (self.state / env.get("FAKE_COUNTER", "count")).write_text("0\n")
        process = subprocess.Popen(
            shell.split(), env=self.env | env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.PIPE, text=True, start_new_session=True)
        process.stdin.write(self.script(**step))
        process.stdin.close()
        process.stdin = None
        return process

    def promote(self, shell: str = "/bin/sh", **env) -> subprocess.CompletedProcess:
        process = self.spawn(self.promotion(), shell, **env)
        stdout, stderr = process.communicate(timeout=60)
        return subprocess.CompletedProcess([], process.returncode, stdout, stderr)

    def promotion(self) -> dict:
        return self.step("promote", staging=str(self.staging), app=str(self.app), serviceFile=self.NEW_SERVICE)

    def tidy(self, **env) -> str:
        process = self.spawn(self.step("tidyInterruptedInstall", quietMinutes=5), **env)
        return process.communicate(timeout=60)[0]

    def age(self) -> None:
        for path in (self.helper_dir, *self.helper_dir.rglob("*")):
            os.utime(path, (1, 1), follow_symlinks=False)

    def running(self) -> str | None:
        path = self.state / "running"
        return path.read_text() if path.exists() else None

    def settled(self) -> str:
        """Which Helper the Host has, whole and running with its own service file."""
        version = (self.app / "main.js").read_text()
        self.assertEqual((self.app / "shared/a.js").read_text(), version)
        self.assertEqual(self.running(), version)
        self.assertEqual(self.service.read_text(), "old service" if version == "old" else self.NEW_SERVICE)
        self.assertEqual((self.helper_dir / "installed.json").read_text(), "the merged record")
        self.assertEqual((self.helper_dir / "notifications.json").read_text(), "{}")
        self.assertEqual(list(self.service.parent.iterdir()), [self.service])
        return version

    def names(self) -> list[str]:
        return sorted(path.name for path in self.helper_dir.iterdir())

    def test_a_new_helper_that_stays_up_replaces_the_old_under_every_shell(self) -> None:
        for shell in shells():
            with self.subTest(shell=shell):
                self.host()
                result = self.promote(shell)
                self.assertEqual((result.returncode, result.stderr), (0, ""))
                self.assertEqual(result.stdout.splitlines(), [
                    f"{NONCE} begin", "at health", f"{NONCE} end"])
                self.assertEqual(self.settled(), "new")
                self.assertEqual(self.names(), ["app", "installed.json", "notifications.json"])
                self.assertEqual(stat.S_IMODE(self.service.stat().st_mode), 0o600)

    def test_a_new_helper_that_does_not_stay_up_gives_way_to_the_old_under_every_shell(self) -> None:
        for shell in shells():
            for fate, phase in (("dies", "health"), ("flaps", "health"), ("refuses", "start")):
                with self.subTest(shell=shell, fate=fate):
                    self.host(new=f"new {fate}")
                    result = self.promote(shell)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(
                        result.stdout.splitlines()[-3:], [f"at {phase}", "rolled-back", f"{NONCE} end"])
                    self.assertEqual(self.settled(), "old")
                    self.assertEqual(self.names(), ["app", "installed.json", "notifications.json"])

    def test_a_first_install_keeps_what_it_put_in_place_and_waits_for_nothing(self) -> None:
        self.host(old=None, new="new dies")
        result = self.promote()
        self.assertEqual((result.returncode, result.stderr), (0, ""))
        self.assertNotIn("at health", result.stdout)
        self.assertEqual(self.names(), ["app", "installed.json", "notifications.json"])

    def test_a_service_manager_that_refuses_to_stop_what_is_not_there_holds_nothing_up(self) -> None:
        self.host(old=None)
        self.assertEqual(self.promote(FAKE_STOP_REFUSES="1").returncode, 0)
        self.assertEqual(self.settled(), "new")

    def test_a_running_copy_that_will_not_stop_is_left_as_it_is(self) -> None:
        self.host()
        result = self.promote(FAKE_STOP_REFUSES="1")
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout.splitlines()[1:-1], ["at stop"])
        self.assertEqual(len(result.stderr.splitlines()), 1)
        self.assertEqual(self.settled(), "old")
        self.assertNotIn("rollback", self.names())

    def test_without_a_staging_folder_nothing_stops(self) -> None:
        self.host()
        shutil.rmtree(self.staging)
        self.assertNotEqual(self.promote().returncode, 0)
        self.assertEqual(self.settled(), "old")

    def test_a_connection_that_drops_changes_nothing_of_how_it_ends(self) -> None:
        ends = (("new", "new"), ("new dies", "old"), ("new refuses", "old"))
        for shell, (new, end) in itertools.product(shells(), ends):
            with self.subTest(shell=shell, new=new):
                self.host(new=new)
                # Held at its first command until the link is gone.
                gate = self.state / "gate"
                os.mkfifo(gate)
                self.tool("mkdir", f"#!/bin/sh\ncat '{gate}'\n/bin/mkdir \"$@\"\n")
                process = self.spawn(self.promotion(), shell)
                with open(gate, "w"):
                    process.stdout.close()
                    process.stderr.close()
                    os.killpg(process.pid, signal.SIGHUP)
                process.wait(timeout=60)
                self.assertEqual(self.settled(), end)
                self.assertNotIn("rollback", self.names())

    def points(self) -> list[int]:
        """Each command the last exec ran, the waits for the new Helper, which change
        nothing, counted once."""
        commands = self.log.read_text().splitlines()
        waits = ("sleep", "launchctl print", "systemctl --user show")
        points = [
            at for at, line in enumerate(commands, 1)
            if not line.startswith(waits) or commands.index(line) == at - 1]
        self.assertGreater(len(points), 5)
        return points

    def deaths(self) -> list[dict[str, str]]:
        return [{f"FAKE_DIE_{when}": str(at)} for at in self.points() for when in ("BEFORE", "AFTER")]

    def ends_when_killed(self, new: str) -> set[str]:
        """What the next read leaves running, for a promotion killed at each command."""
        self.host(new=new)
        self.promote()
        ends = set()
        for death in self.deaths():
            with self.subTest(**death):
                self.host(new=new)
                self.assertEqual(self.promote(**death).returncode, -signal.SIGKILL)
                self.age()
                self.tidy()
                ends.add(self.settled())
                self.assertEqual(set(self.names()) - {self.staging.name}, {"app", "installed.json", "notifications.json"})
        return ends

    def test_killed_at_any_command_the_next_read_settles_it(self) -> None:
        self.assertEqual(self.ends_when_killed("new"), {"old", "new"})

    def test_killed_at_any_command_of_a_rollback_the_next_read_settles_it(self) -> None:
        self.assertEqual(self.ends_when_killed("new dies"), {"old"})

    def test_a_first_install_killed_at_any_command_can_be_made_again(self) -> None:
        self.host(old=None)
        self.promote()
        for death in self.deaths():
            with self.subTest(**death):
                self.host(old=None)
                self.assertEqual(self.promote(**death).returncode, -signal.SIGKILL)
                self.age()
                self.tidy()
                self.assertNotIn("rollback", self.names())
                self.assertTrue(self.app.exists() or self.staging.exists())
                if not self.staging.exists():
                    shutil.copytree(self.app, self.staging)
                self.assertEqual(self.promote().returncode, 0)
                self.assertEqual(self.settled(), "new")
                self.assertEqual(self.names(), ["app", "installed.json", "notifications.json"])

    def test_of_two_installs_at_once_one_wins_wherever_the_other_is(self) -> None:
        for old in ("old", None):
            self.host(old=old)
            self.promote()
            for at in self.points():
                with self.subTest(old=old, held_before=at):
                    self.host(old=old)
                    first = self.spawn(self.promotion(), FAKE_HOLD_BEFORE=str(at))
                    try:
                        while not (self.state / "held").exists():
                            self.assertIsNone(first.poll())
                            time.sleep(0.01)
                        second = self.spawn(dict(self.promotion(), nonce="second"), FAKE_COUNTER="second")
                        second.communicate(timeout=60)
                    finally:
                        (self.state / "go").touch()
                        first.communicate(timeout=60)
                    self.assertEqual(sorted([first.returncode == 0, second.returncode == 0]), [False, True])
                    self.assertEqual(self.settled(), "new")
                    self.assertEqual(self.names(), ["app", "installed.json", "notifications.json"])

    def test_the_probe_tells_an_update_that_may_still_run_from_what_one_left(self) -> None:
        self.host(new="new dies")
        self.promote(FAKE_DIE_AFTER="9")
        self.assertIn("rollback", self.names())
        self.assertTrue(self.probe()["updateFinishing"])
        held = self.names()
        self.assertEqual(self.tidy().splitlines()[1:-1], ["busy"])
        self.assertEqual(self.names(), held)
        self.age()
        left = self.probe()
        self.assertEqual((left["updateFinishing"], left["leftovers"]), (False, True))
        self.tidy()
        settled = self.probe()
        self.assertEqual((settled["updateFinishing"], settled["leftovers"]), (False, False))

    def test_an_undo_killed_at_any_command_is_taken_up_by_the_next(self) -> None:
        def interrupted() -> None:
            self.host(new="new dies")
            self.promote(FAKE_DIE_BEFORE=str(health))
            self.age()

        self.host(new="new dies")
        self.promote()
        health = next(
            at for at, line in enumerate(self.log.read_text().splitlines(), 1) if line.startswith("sleep"))
        interrupted()
        self.log.write_text("")
        self.tidy()
        for death in self.deaths():
            with self.subTest(**death):
                interrupted()
                self.tidy(**death)
                self.age()
                self.tidy()
                self.assertEqual(self.settled(), "old")
                self.assertNotIn("rollback", self.names())

    def test_two_reads_that_find_the_same_remains_settle_them_once(self) -> None:
        self.host(new="new dies")
        self.promote(FAKE_DIE_AFTER="9")
        self.assertIn("rollback", self.names())
        self.age()
        self.log.write_text("")
        reads = [
            self.spawn(self.step("tidyInterruptedInstall", quietMinutes=5, nonce=f"reader{index}")) for index in range(4)]
        said = [read.communicate(timeout=60)[0] for read in reads]
        self.assertEqual(self.settled(), "old")
        self.assertNotIn("rollback", self.names())
        self.assertGreaterEqual(sum("rolled-back" in text for text in said), 1)
        self.assertEqual(self.log.read_text().count(f"{self.STARTED}"), 1, said)

    def test_an_install_waits_for_one_that_may_still_run_and_takes_back_one_that_cannot(self) -> None:
        self.host(new="new dies")
        self.promote(FAKE_DIE_AFTER="9")
        prepare = self.step("prepareStaging", staging=str(self.staging), folders=[])
        held = self.names()
        self.assertEqual(self.spawn(prepare).communicate(timeout=60)[0].splitlines(), [
            f"{NONCE} begin", "busy", f"{NONCE} end"])
        self.assertEqual(self.names(), held)
        self.assertNotEqual(self.promote().returncode, 0)
        self.assertEqual(self.names(), held)
        self.age()
        self.assertNotIn("busy", self.spawn(prepare).communicate(timeout=60)[0])
        self.assertEqual(self.settled(), "old")

    def test_an_old_helper_that_cannot_start_either_is_back_in_place(self) -> None:
        self.host(old="old refuses", new="new dies")
        result = self.promote()
        self.assertIn("rollback-failed", result.stdout)
        self.assertEqual((self.app / "main.js").read_text(), "old refuses")
        self.assertEqual(self.service.read_text(), "old service")
        self.assertNotIn("rollback", self.names())


class SystemdPromoteTests(PromoteCase, HelperScriptCase):
    MANAGER = "systemctl"
    RUNNER = SYSTEMD_RUNNER
    STARTED = "systemctl --user restart"

    def test_a_unit_systemd_has_not_loaded_holds_nothing_up_unless_it_still_runs(self) -> None:
        for shell in shells():
            for state, end in (
                ("LoadState=not-found ActiveState=inactive", "new"),
                ("LoadState=bad-setting ActiveState=inactive", "new"),
                ("LoadState=error ActiveState=failed", "new"),
                ("LoadState=not-found ActiveState=active", "old"),
                ("LoadState=loaded ActiveState=inactive", "old"),
            ):
                with self.subTest(shell=shell, state=state):
                    self.host()
                    result = self.promote(shell, FAKE_UNIT_STATE=state)
                    self.assertEqual(result.returncode, 0 if end == "new" else 5)
                    self.assertEqual(self.settled(), end)
                    self.assertNotIn("rollback", self.names())


class LaunchdPromoteTests(PromoteCase, HelperScriptCase):
    MANAGER = "launchctl"
    RUNNER = LAUNCHD_RUNNER
    STARTED = "launchctl bootstrap"


class MacOSTests(HelperScriptCase):
    """A Darwin Host: launchd instead of systemd, Application Support for the directory."""

    LABEL = "com.samuelreed.kevin.host-helper"

    def setUp(self) -> None:
        super().setUp()
        self.env["FAKE_KERNEL"] = "Darwin"
        self.support = self.home / "Library/Application Support"
        self.helper_dir = self.support / "kevin/host-helper"
        self.agent = self.home / f"Library/LaunchAgents/{self.LABEL}.plist"

    def use_fixture(self, name: str) -> None:
        self.env["FAKE_LAUNCHCTL_PRINT"] = str(LAUNCHCTL_FIXTURES / name)

    def test_the_directory_is_under_application_support_whatever_xdg_says(self) -> None:
        self.env["XDG_DATA_HOME"] = f"{self.root}/data"
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.probe(shell)["data"], str(self.support))

    def test_asks_launchd_in_the_users_domain_and_touches_no_systemd(self) -> None:
        self.use_fixture("running.txt")
        probe = self.probe()
        self.assertEqual(probe["uid"], str(os.getuid()))
        self.assertEqual(
            self.log.read_text().splitlines(), [f"launchctl print user/{os.getuid()}/{self.LABEL}"])

    def test_reads_a_running_agent_under_every_shell(self) -> None:
        self.use_fixture("running.txt")
        for shell in shells():
            with self.subTest(shell=shell):
                probe = self.probe(shell)
                self.assertEqual(probe["health"], ["loaded", "running", "", "0"])
                self.assertEqual(probe["launchdPid"], 1116)

    def test_leaves_the_services_environment_on_the_host(self) -> None:
        self.use_fixture("running.txt")
        for shell in shells():
            with self.subTest(shell=shell):
                stdout = self.run_script(shell, step="probe").stdout
                self.assertIn("launchd \tstate = running", stdout)
                self.assertIn("launchd \tenvironment = {", stdout)
                self.assertNotIn("OSLogRateLimit", stdout)
                self.assertNotIn("PATH =>", stdout)

    def test_a_second_health_read_leaves_the_environment_on_the_host_too(self) -> None:
        self.use_fixture("running.txt")
        service = f"user/501/{self.LABEL}"
        for shell in shells():
            with self.subTest(shell=shell):
                result = self.run_script(shell, step="launchdHealth", service=service)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn("\tstate = running\n", result.stdout)
                self.assertIn("\tpid = 1116\n", result.stdout)
                self.assertIn("\tenvironment = {\n", result.stdout)
                self.assertNotIn("OSLogRateLimit", result.stdout)
                self.assertNotIn("PATH =>", result.stdout)
                self.assertIn(f"{NONCE} end", result.stdout)

    def test_a_second_health_read_keeps_launchctls_answer(self) -> None:
        service = f"user/501/{self.LABEL}"
        for shell in shells():
            with self.subTest(shell=shell):
                result = self.run_script(shell, step="launchdHealth", service=service)
                self.assertEqual(result.returncode, 113, result.stderr)
                self.assertIn("Could not find service", result.stderr)
                self.assertIn(f"{NONCE} end", result.stdout)
        self.assertIn(f"launchctl print {service}", self.log.read_text())

    def test_an_agent_launchd_does_not_hold_reads_as_not_loaded(self) -> None:
        probe = self.probe()
        self.assertEqual(probe["health"], ["not-found", "inactive", "", "0"])
        self.assertFalse(probe["launchAgentFile"])

    def test_says_when_the_property_list_is_there(self) -> None:
        self.agent.parent.mkdir(parents=True)
        self.agent.write_text("<plist/>")
        self.assertTrue(self.probe()["launchAgentFile"])

    def test_changes_nothing_on_the_host(self) -> None:
        self.use_fixture("running.txt")
        self.probe()
        self.assertEqual(list(self.home.iterdir()), [])

    def test_reads_the_manifest_and_hashes_through_a_path_with_a_space(self) -> None:
        hashes = self.install_tree({"main.js": "one\n", "shared/a b.js": "two\n", "manifest.json": "{\"v\":1}\n"})
        hashes.pop("manifest.json")
        (self.helper_dir / "installed.json").write_text("{}\n")
        probe = self.probe()
        self.assertTrue(probe["appPresent"])
        self.assertEqual(probe["hashes"], hashes)
        self.assertEqual(probe["record"], "{}\n")

    def test_launchctl_gets_its_words_whole_and_reports_refusal(self) -> None:
        plist = f"{self.home}/Library/LaunchAgents/{self.LABEL}.plist"
        result = self.run_script(step="launchctl", arguments=["bootstrap", "user/501", plist])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"launchctl bootstrap user/501 {plist}", self.log.read_text())
        self.env["FAKE_LAUNCHCTL_REFUSES"] = "1"
        refused = self.run_script(step="launchctl", arguments=["bootstrap", "user/501", plist])
        self.assertEqual(refused.returncode, 5)
        self.assertIn("Bootstrap failed: 5", refused.stderr)
        self.assertIn(f"{NONCE} end", refused.stdout)

    def test_a_bootout_that_stopped_or_found_nothing_takes_the_property_list_with_it(self) -> None:
        for answer in ("", "3", "113"):
            with self.subTest(answer=answer):
                self.env["FAKE_LAUNCHCTL_EXIT"] = answer
                self.agent.parent.mkdir(parents=True, exist_ok=True)
                self.agent.write_text("<plist/>")
                result = self.run_script(
                    step="bootOutAndRemove", service=f"user/501/{self.LABEL}", path=str(self.agent))
                self.assertEqual(result.returncode, int(answer or 0), result.stderr)
                self.assertIn(f"{NONCE} end", result.stdout)
                self.assertFalse(self.agent.exists())

    def test_a_refused_bootout_keeps_the_property_list_and_says_so(self) -> None:
        self.agent.parent.mkdir(parents=True)
        self.agent.write_text("<plist/>")
        self.env["FAKE_LAUNCHCTL_EXIT"] = "1"
        result = self.run_script(
            step="bootOutAndRemove", service=f"user/501/{self.LABEL}", path=str(self.agent))
        self.assertEqual(result.returncode, 1)
        self.assertIn(f"{NONCE} end", result.stdout)
        self.assertTrue(self.agent.exists())
        self.assertIn(f"launchctl bootout user/501/{self.LABEL}", self.log.read_text())

    def test_the_property_list_is_what_the_recorded_domain_accepts(self) -> None:
        node, main, log = "/opt/no de/<bin>/node", "/Users/a&b/app/main.js", "/Users/a&b/helper.log"
        data = subprocess.run(
            [str(self.binary), "property-list", '{"step":"locate"}', node, main, log],
            capture_output=True, check=True,
        ).stdout
        self.assertEqual(plistlib.loads(data), {
            "Label": self.LABEL,
            "ProgramArguments": [node, main],
            "KeepAlive": True,
            "RunAtLoad": True,
            "LimitLoadToSessionType": "Background",
            "StandardOutPath": log,
            "StandardErrorPath": log,
        })


class ExtensionFolderStepTests(HelperScriptCase):
    """The real script text through a real Node.js, which only this step runs."""

    LISTER = ROOT / "plugin/helper/extensions/extension-folders.js"

    def list_folders(self, shell: str = "/bin/sh") -> list:
        node = shutil.which("node")
        self.assertIsNotNone(node, "this test needs Node.js")
        result = self.run_script(
            shell, step="listExtensionFolders", node=node,
            lister=self.LISTER.read_text(), home=str(self.home),
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        parsed = subprocess.run(
            [str(self.binary), "parse-extension-folders", json.dumps({"step": "probe"})],
            input="a line from .bashrc\n" + result.stdout,
            capture_output=True, text=True, check=True,
        )
        return json.loads(parsed.stdout)

    def test_finds_every_profile_under_every_shell_in_a_home_with_a_space(self) -> None:
        (self.home / ".omp/profiles/work").mkdir(parents=True)
        (self.home / ".omp/profiles/it's").mkdir()
        (self.home / ".omp/profiles/side").mkdir()
        installed = self.home / ".pi/agent/extensions"
        installed.mkdir(parents=True)
        (installed / "kevin-session.js").write_text("")
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.list_folders(shell), [
                    [f"{self.home}/.pi/agent/extensions", "installed"],
                    [f"{self.home}/.omp/agent/extensions", "absent"],
                    [f"{self.home}/.omp/profiles/side/agent/extensions", "absent"],
                    [f"{self.home}/.omp/profiles/work/agent/extensions", "absent"],
                ])

    def test_changes_nothing_on_the_host(self) -> None:
        self.list_folders()
        self.assertEqual(list(self.home.iterdir()), [])


class RemovalStepTests(HelperScriptCase):
    def test_removes_only_the_files_named(self) -> None:
        keep = self.home / "keep"
        gone = self.home / "go ne"
        keep.write_text("")
        gone.write_text("")
        result = self.run_script(step="removeFiles", files=[str(gone), str(self.home / "absent")])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(gone.exists())
        self.assertTrue(keep.exists())

    def test_removes_only_folders_that_are_empty(self) -> None:
        full = self.home / "full"
        full.mkdir()
        (full / "file").write_text("")
        outer = self.home / "outer"
        inner = outer / "inner"
        inner.mkdir(parents=True)
        result = self.run_script(
            step="removeEmptyFolders", folders=[str(full), str(inner), str(outer), str(self.home / "absent")])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((full / "file").exists())
        self.assertFalse(outer.exists())

    def test_remove_tree_takes_the_helper_directory(self) -> None:
        self.install_tree({"main.js": "one\n"})
        (self.helper_dir / "notifications.json").write_text("{}")
        result = self.run_script(step="removeTree", path=str(self.helper_dir))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.helper_dir.exists())
        self.assertTrue(self.helper_dir.parent.exists())

    def test_remove_tree_keeping_tmux_leaves_stored_paths_and_removes_when_none(self) -> None:
        for shell in shells():
            with self.subTest(shell=shell):
                shutil.rmtree(self.helper_dir, ignore_errors=True)
                self.install_tree({"main.js": "one\n"})
                (self.helper_dir / "installed.json").write_text("{}")
                (self.helper_dir / "notifications.json").write_text("{}")
                (self.helper_dir / "usage-accounts.json").write_text("{}")
                tmux_paths = self.helper_dir / "tmux/work/paths.json"
                tmux_paths.parent.mkdir(parents=True)
                tmux_paths.write_text('{"executable":"/usr/bin/tmux","socket":"/tmp/s/work"}\n')
                result = self.run_script(shell, step="removeTree", path=str(self.helper_dir), keeping=["tmux"])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(sorted(path.name for path in self.helper_dir.iterdir()), ["tmux"])
                self.assertTrue(tmux_paths.is_file())

                shutil.rmtree(self.helper_dir / "tmux")
                (self.helper_dir / "notifications.json").write_text("{}")
                result = self.run_script(shell, step="removeTree", path=str(self.helper_dir), keeping=["tmux"])
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse(self.helper_dir.exists())


class TidyStepTests(HelperScriptCase):
    """What a dropped SSH forward left mid-upload on hc-lab (2026-11-03): a staging
    folder holding a half-written file, the record, and empty extension folders."""

    def setUp(self) -> None:
        super().setUp()
        self.config = self.home / ".config"
        self.config.mkdir()
        self.extensions = [self.home / ".pi/agent/extensions", self.home / ".omp/agent/extensions"]
        for folder in self.extensions:
            folder.mkdir(parents=True)
        (self.config / "systemd/user/default.target.wants").mkdir(parents=True)
        staging = self.helper_dir / "staging-8D99F76C/core"
        staging.mkdir(parents=True)
        (staging / "follower.js.tmp-4c1d").write_text("half")
        self.unit = self.config / "systemd/user/kevin-host-helper.service"
        self.files = [
            str(self.unit), str(self.config / "systemd/user/default.target.wants/kevin-host-helper.service"),
            *(str(folder / "kevin-session.js") for folder in self.extensions),
        ]
        created = [
            self.config / "systemd", self.config / "systemd/user", self.config / "systemd/user/default.target.wants",
            self.home / ".local", self.home / ".local/share", self.home / ".local/share/kevin",
            self.home / ".pi", self.home / ".pi/agent", *self.extensions,
            self.home / ".omp", self.home / ".omp/agent",
        ]
        (self.helper_dir / "installed.json").write_text(json.dumps({"version": 1, "files": self.files, "folders": []}))
        self.folders = sorted(
            (str(path) for path in [*created, self.helper_dir]),
            key=lambda path: (-path.count("/"), path))

    def age(self) -> None:
        old = os.path.getmtime(self.home) - 3600
        for root, folders, files in os.walk(self.home):
            for name in folders + files:
                os.utime(os.path.join(root, name), (old, old), follow_symlinks=False)

    def tidy(self, shell: str = "/bin/sh", record: bool = True) -> subprocess.CompletedProcess:
        step = {"step": "tidyInterruptedInstall", "directory": str(self.helper_dir), "quietMinutes": 5}
        if record:
            step |= {"recordFiles": self.files, "recordFolders": self.folders}
        result = self.run_script(shell, **step)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def test_clears_everything_a_first_install_left_under_every_shell(self) -> None:
        for shell in shells():
            with self.subTest(shell=shell):
                self.setUp()
                self.age()
                result = self.tidy(shell)
                self.assertIn("record-removed", result.stdout)
                self.assertEqual(sorted(path.name for path in self.home.iterdir()), [".config"])
                self.assertEqual(list(self.config.iterdir()), [])

    def test_the_probe_says_leftovers_are_there_and_then_gone(self) -> None:
        self.assertTrue(self.probe()["leftovers"])
        self.age()
        self.tidy()
        self.assertFalse(self.probe()["leftovers"])

    def test_leaves_everything_while_an_install_may_still_be_writing(self) -> None:
        self.age()
        (self.helper_dir / "staging-8D99F76C/core/follower.js.tmp-4c1d").write_text("still coming")
        result = self.tidy()
        self.assertIn("busy", result.stdout)
        # The app reads `busy` only inside the frame.
        self.assertIn(f"{NONCE} end", result.stdout)
        self.assertTrue((self.helper_dir / "staging-8D99F76C/core/follower.js.tmp-4c1d").exists())
        self.assertTrue((self.helper_dir / "installed.json").exists())

    def test_a_fresh_temporary_beside_a_recorded_file_counts_as_writing(self) -> None:
        self.age()
        (self.extensions[0] / "kevin-session.js.tmp-77").write_text("still coming")
        self.assertIn("busy", self.tidy().stdout)
        self.assertTrue((self.helper_dir / "installed.json").exists())

    def test_a_recorded_file_on_the_host_keeps_the_record(self) -> None:
        (self.extensions[0] / "kevin-session.js").write_text("export default 1;\n")
        (self.extensions[1] / "kevin-session.js.tmp-77").write_text("half")
        self.age()
        result = self.tidy()
        self.assertNotIn("record-removed", result.stdout)
        self.assertEqual(sorted(path.name for path in self.helper_dir.iterdir()), ["installed.json"])
        self.assertEqual(list(self.extensions[1].iterdir()), [])
        self.assertTrue(self.extensions[1].exists())

    def test_a_dangling_link_the_record_names_keeps_it_too(self) -> None:
        os.symlink(self.unit, self.files[1])
        self.age()
        self.assertNotIn("record-removed", self.tidy().stdout)
        self.assertTrue((self.helper_dir / "installed.json").exists())

    def test_anything_else_in_the_directory_keeps_the_record(self) -> None:
        (self.helper_dir / "notifications.json").write_text("{}")
        self.age()
        self.tidy()
        self.assertEqual(
            sorted(path.name for path in self.helper_dir.iterdir()), ["installed.json", "notifications.json"])

    def test_stored_tmux_paths_still_let_an_orphaned_record_be_removed(self) -> None:
        paths = self.helper_dir / "tmux/work/paths.json"
        paths.parent.mkdir(parents=True)
        paths.write_text('{"executable":"/usr/bin/tmux","socket":"/tmp/s/work"}\n')
        self.age()
        result = self.tidy()
        self.assertIn("record-removed", result.stdout)
        self.assertEqual(sorted(path.name for path in self.helper_dir.iterdir()), ["tmux"])
        self.assertTrue(paths.is_file())

    def test_a_helper_in_place_keeps_its_record_and_loses_its_staging(self) -> None:
        self.install_tree({"main.js": "one\n"})
        (self.helper_dir / "app.old-1").mkdir()
        self.age()
        self.tidy()
        self.assertEqual(sorted(path.name for path in self.helper_dir.iterdir()), ["app", "installed.json"])

    RESUMABLE = "staging-" + hashlib.sha256(b"manifest").hexdigest()

    def test_a_staging_folder_named_by_a_manifest_stays_for_the_next_install(self) -> None:
        resumable = self.helper_dir / self.RESUMABLE
        (resumable / "shared").mkdir(parents=True)
        (resumable / "shared/main.js").write_text("staged")
        self.age()
        result = self.tidy()
        self.assertEqual((resumable / "shared/main.js").read_text(), "staged")
        # The record goes: only a folder the next install resumes is left beside it.
        self.assertIn("record-removed", result.stdout)
        self.assertFalse((self.helper_dir / "installed.json").exists())
        self.assertFalse((self.helper_dir / "staging-8D99F76C").exists())

    def test_the_probe_does_not_call_a_manifest_named_staging_folder_a_leftover(self) -> None:
        shutil.rmtree(self.helper_dir / "staging-8D99F76C")
        (self.helper_dir / self.RESUMABLE).mkdir()
        self.assertFalse(self.probe()["leftovers"])
        (self.helper_dir / (self.RESUMABLE + "x")).mkdir()
        self.assertTrue(self.probe()["leftovers"])
        self.age()
        self.tidy()
        self.assertTrue((self.helper_dir / self.RESUMABLE).is_dir())
        self.assertFalse((self.helper_dir / (self.RESUMABLE + "x")).exists())

    def test_without_a_record_only_the_leftovers_go(self) -> None:
        (self.helper_dir / "installed.json.tmp-9").write_text("half")
        self.age()
        self.tidy(record=False)
        self.assertEqual(sorted(path.name for path in self.helper_dir.iterdir()), ["installed.json"])

    def test_a_host_without_the_directory_changes_nothing(self) -> None:
        shutil.rmtree(self.home / ".local")
        result = self.tidy()
        self.assertNotIn("record-removed", result.stdout)
        self.assertIn(f"{NONCE} end", result.stdout)
        self.assertTrue(self.extensions[0].exists())


class UsageQueryTests(HelperScriptCase):
    MISSING = '{"version":1,"runtime":"missing"}'
    BEGIN = f"__HEELER_USAGE_BEGIN_{NONCE}\n"
    END = f"\n__HEELER_USAGE_END_{NONCE}:"

    def query(
        self, shell: str = "/bin/sh", session: str = "work", limits: bool = False,
        codex_limits: bool = True, agy_limits: bool = True,
        tmux_socket: str | None = None, stored_paths: str | None = None,
    ) -> tuple[str, str]:
        kwargs = {
            "timeZone": "Asia/Kolkata", "claudeLimits": limits,
            "codexLimits": codex_limits, "agyLimits": agy_limits,
        }
        if tmux_socket is not None:
            kwargs["tmuxSocket"] = tmux_socket
            if stored_paths is not None:
                kwargs["storedPaths"] = stored_paths
        else:
            kwargs["session"] = session
        result = self.run_script(shell, step="usageQuery", **kwargs)
        self.assertEqual(result.returncode, 0, result.stderr)
        start = result.stdout.find(self.BEGIN)
        self.assertGreaterEqual(start, 0, result.stdout)
        body_start = start + len(self.BEGIN)
        end = result.stdout.find(self.END, body_start)
        if end < 0:
            return result.stdout[body_start:], "unfinished"
        status = result.stdout[end + len(self.END):].split("\n", 1)[0]
        return result.stdout[body_start:end].strip(), status

    def installed(self, query: str | None = "x\n") -> None:
        app = self.helper_dir / "app"
        app.mkdir(parents=True)
        (app / "main.js").write_text("")
        if query is not None:
            (app / "usage-query.js").write_text(query)

    def record(self, node_body: str, session: str = "work") -> Path:
        node = self.bin / "recorded-node"
        node.write_text(node_body)
        node.chmod(0o755)
        folder = self.helper_dir / "sessions" / session
        folder.mkdir(parents=True)
        (folder / "runtime-node").write_text(f"{node}\n")
        return node

    def test_a_host_without_the_helper_says_so_and_makes_nothing(self) -> None:
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.query(shell), ("helper-absent", "0"))
                self.assertFalse(self.helper_dir.exists())

    def test_a_helper_from_before_usage_says_so(self) -> None:
        self.installed(query=None)
        self.assertEqual(self.query(), ("helper-outdated", "0"))
        self.assertFalse((self.helper_dir / "sessions").exists())

    def test_no_record_reads_as_missing_and_makes_the_sessions_private_folder(self) -> None:
        self.installed()
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.query(shell, session="my 'work'"), (self.MISSING, "0"))
                folder = self.helper_dir / "sessions" / "my 'work'"
                self.assertEqual(stat.S_IMODE(folder.stat().st_mode), 0o700)
                self.assertEqual(stat.S_IMODE(folder.parent.stat().st_mode), 0o700)

    def test_runs_the_helpers_query_with_the_recorded_node(self) -> None:
        self.installed()
        self.record(f"""#!/bin/sh
printf '%s\\n' "$@" >> "{self.log}"
printf '{{"version":1,"runtime":"recorded"}}\\n'
""")
        for shell in shells():
            with self.subTest(shell=shell):
                self.log.write_text("")
                self.assertEqual(self.query(shell), ('{"version":1,"runtime":"recorded"}', "0"))
                self.assertEqual(
                    self.log.read_text().splitlines(),
                    [str(self.helper_dir / "app/usage-query.js"), "--tz", "Asia/Kolkata", "--session", "work"],
                )

    def test_asks_for_claude_codes_limits_only_when_told(self) -> None:
        self.installed()
        self.record(f"""#!/bin/sh
printf '%s\\n' "$*" >> "{self.log}"
printf '{{}}\\n'
""")
        self.query(limits=False)
        self.query(limits=True)
        calls = self.log.read_text().splitlines()
        self.assertNotIn("--claude-limits", calls[0])
        self.assertTrue(calls[1].endswith("--claude-limits"))

    def test_omits_antigravity_limits_only_when_turned_off_and_supported(self) -> None:
        self.installed(query="x\n")
        self.record(f"""#!/bin/sh
printf '%s\\n' "$*" >> "{self.log}"
printf '{{}}\\n'
""")
        self.query(agy_limits=False)
        (self.helper_dir / "app/usage-query.js").write_text('case "--no-agy-limits":\n')
        for shell in shells():
            with self.subTest(shell=shell):
                self.log.write_text("")
                self.query(shell, agy_limits=True)
                self.query(shell, agy_limits=False)
                calls = self.log.read_text().splitlines()
                self.assertNotIn("--no-agy-limits", calls[0])
                self.assertTrue(calls[1].endswith("--no-agy-limits"))

    def test_omits_codex_limits_only_when_turned_off_and_supported(self) -> None:
        self.installed(query="x\n")
        self.record(f"""#!/bin/sh
printf '%s\\n' "$*" >> "{self.log}"
printf '{{}}\\n'
""")
        self.query(codex_limits=False)
        (self.helper_dir / "app/usage-query.js").write_text('case "--no-codex-limits":\n')
        for shell in shells():
            with self.subTest(shell=shell):
                self.log.write_text("")
                self.query(shell, codex_limits=True)
                self.query(shell, codex_limits=False)
                calls = self.log.read_text().splitlines()
                self.assertNotIn("--no-codex-limits", calls[0])
                self.assertTrue(calls[1].endswith("--no-codex-limits"))

    def test_follows_xdg_data_home_and_ignores_a_relative_one(self) -> None:
        data = self.root / "data"
        self.env["XDG_DATA_HOME"] = str(data)
        app = data / "kevin/host-helper/app"
        app.mkdir(parents=True)
        (app / "main.js").write_text("")
        (app / "usage-query.js").write_text("")
        self.assertEqual(self.query(), (self.MISSING, "0"))
        self.assertTrue((data / "kevin/host-helper/sessions/work").is_dir())

        self.env["XDG_DATA_HOME"] = "relative"
        self.assertEqual(self.query(), ("helper-absent", "0"))

    def test_a_query_that_fails_reports_its_status(self) -> None:
        self.installed()
        self.record("#!/bin/sh\nexit 1\n")
        self.assertEqual(self.query(), ("", "1"))

    def test_a_node_that_cannot_run_reads_as_missing(self) -> None:
        self.installed()
        node = self.record("#!/bin/sh\nexit 127\n")
        self.assertEqual(self.query(), (self.MISSING, "0"))
        node.unlink()
        self.assertEqual(self.query(), (self.MISSING, "0"))

    def unit_names(self, node: Path) -> None:
        unit = self.home / ".config/systemd/user/kevin-host-helper.service"
        unit.parent.mkdir(parents=True, exist_ok=True)
        unit.write_text(f'[Service]\nExecStart="{node}" "{self.helper_dir}/app/main.js"\n')

    def test_a_record_and_a_service_on_a_node_that_has_gone_ask_for_repair(self) -> None:
        self.installed()
        node = self.record("#!/bin/sh\n")
        node.unlink()
        self.unit_names(node)
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.query(shell), ("helper-node-gone", "0"))

    def test_a_mac_whose_record_and_agent_name_a_node_that_has_gone_asks_for_repair(self) -> None:
        self.env["FAKE_KERNEL"] = "Darwin"
        self.helper_dir = self.home / "Library/Application Support/kevin/host-helper"
        self.installed()
        node = self.record("#!/bin/sh\n")
        node.unlink()
        printed = self.root / "print.txt"
        printed.write_text(
            (LAUNCHCTL_FIXTURES / "running.txt").read_text().replace(
                "\tprogram = /opt/homebrew/bin/node", f"\tprogram = {node}"))
        self.env["FAKE_LAUNCHCTL_PRINT"] = str(printed)
        self.assertEqual(self.query(), ("helper-node-gone", "0"))

    def service_node(self, body: str) -> Path:
        node = self.root / "service node" / "node"
        node.parent.mkdir(parents=True, exist_ok=True)
        node.write_text(body)
        node.chmod(0o755)
        return node

    def test_a_recorded_node_that_has_gone_runs_the_query_with_the_services_node(self) -> None:
        # The service names a manager's link, the record the binary it led to then.
        self.installed()
        self.record("#!/bin/sh\n").unlink()
        self.unit_names(self.service_node(f"""#!/bin/sh
printf '%s\\n' "$@" >> "{self.log}"
printf '{{"version":1,"runtime":"service"}}\\n'
"""))
        for shell in shells():
            with self.subTest(shell=shell):
                self.log.write_text("")
                self.assertEqual(self.query(shell), ('{"version":1,"runtime":"service"}', "0"))
                self.assertEqual(
                    self.log.read_text().splitlines(),
                    [str(self.helper_dir / "app/usage-query.js"), "--tz", "Asia/Kolkata", "--session", "work"],
                )

    def test_a_mac_whose_record_has_gone_runs_the_query_with_the_agents_node(self) -> None:
        self.env["FAKE_KERNEL"] = "Darwin"
        self.helper_dir = self.home / "Library/Application Support/kevin/host-helper"
        self.installed()
        self.record("#!/bin/sh\n").unlink()
        node = self.service_node("#!/bin/sh\nprintf '{\"version\":1,\"runtime\":\"agent\"}\\n'\n")
        printed = self.root / "print.txt"
        printed.write_text(
            (LAUNCHCTL_FIXTURES / "running.txt").read_text().replace(
                "\tprogram = /opt/homebrew/bin/node", f"\tprogram = {node}"))
        self.env["FAKE_LAUNCHCTL_PRINT"] = str(printed)
        self.assertEqual(self.query(), ('{"version":1,"runtime":"agent"}', "0"))

    def test_the_services_node_reports_a_failed_query_like_the_records(self) -> None:
        self.installed()
        self.record("#!/bin/sh\n").unlink()
        self.unit_names(self.service_node("#!/bin/sh\nexit 1\n"))
        self.assertEqual(self.query(), ("", "1"))

    def test_a_service_whose_node_cannot_run_the_query_waits_for_its_next_record(self) -> None:
        self.installed()
        self.record("#!/bin/sh\n").unlink()
        self.unit_names(self.service_node("#!/bin/sh\nexit 127\n"))
        self.assertEqual(self.query(), (self.MISSING, "0"))

    def test_the_services_node_runs_only_when_it_is_another_one_that_runs(self) -> None:
        self.installed()
        # The record's own Node.js, which the query already tried.
        same = self.record("#!/bin/sh\nprintf ran >> \"$FAKE_LOG\"\nexit 127\n")
        self.unit_names(same)
        self.assertEqual(self.query(), (self.MISSING, "0"))
        self.assertEqual(self.log.read_text(), "ran")
        # One the unit names that cannot be read back, or that is not executable.
        self.unit_names(self.root / "a\\b" / "node")
        self.assertEqual(self.query(), (self.MISSING, "0"))
        unrunnable = self.service_node("#!/bin/sh\nprintf '{}\\n'\n")
        unrunnable.chmod(0o644)
        self.unit_names(unrunnable)
        self.assertEqual(self.query(), ("helper-node-gone", "0"))

    def test_a_relative_node_is_never_run(self) -> None:
        self.installed()
        folder = self.helper_dir / "sessions/work"
        folder.mkdir(parents=True)
        (folder / "runtime-node").write_text("relative-node\n")
        self.assertEqual(self.query(), (self.MISSING, "0"))

    def test_an_answer_past_the_cap_never_reads_as_finished(self) -> None:
        self.installed()
        self.record("#!/bin/sh\nhead -c 1100000 /dev/zero | tr '\\0' x\n")
        _, status = self.query()
        self.assertEqual(status, "unfinished")

    def test_finds_the_helper_under_application_support_on_a_mac(self) -> None:
        self.env["FAKE_KERNEL"] = "Darwin"
        self.env["XDG_DATA_HOME"] = f"{self.root}/data"
        self.helper_dir = self.home / "Library/Application Support/kevin/host-helper"
        self.assertEqual(self.query(), ("helper-absent", "0"))
        self.installed()
        self.assertEqual(self.query(), (self.MISSING, "0"))
        self.assertTrue((self.helper_dir / "sessions/work").is_dir())

    def test_runs_the_helpers_query_for_a_tmux_socket_without_making_sessions(self) -> None:
        self.installed()
        for shell in shells():
            with self.subTest(shell=shell):
                self.assertEqual(self.query(shell, tmux_socket="work"), (self.MISSING, "0"))
                self.assertFalse((self.helper_dir / "sessions").exists())
                self.assertFalse((self.helper_dir / "tmux").exists())

        node = self.bin / "recorded-node"
        node.write_text(f"""#!/bin/sh
printf '%s\\n' "$@" >> "{self.log}"
printf '{{"version":1,"runtime":"recorded"}}\\n'
""")
        node.chmod(0o755)
        folder = self.helper_dir / "tmux/work"
        folder.mkdir(parents=True)
        (folder / "runtime-node").write_text(f"{node}\n")
        for shell in shells():
            with self.subTest(shell=shell):
                self.log.write_text("")
                self.assertEqual(self.query(shell, tmux_socket="work"), ('{"version":1,"runtime":"recorded"}', "0"))
                self.assertEqual(
                    self.log.read_text().splitlines(),
                    [str(self.helper_dir / "app/usage-query.js"), "--tz", "Asia/Kolkata", "--tmux", "work"],
                )

    def test_tmux_usage_query_writes_stored_paths_only_when_helper_is_installed(self) -> None:
        stored = '{"executable":"/opt/homebrew/bin/tmux","socket":"/tmp/tmux-501/work"}\n'
        updated = '{"executable":"/usr/local/bin/tmux","socket":"/tmp/tmux-501/work"}\n'
        self.assertEqual(self.query(tmux_socket="work", stored_paths=stored), ("helper-absent", "0"))
        self.assertFalse(self.helper_dir.exists())

        self.installed(query=None)
        self.assertEqual(self.query(tmux_socket="work", stored_paths=stored), ("helper-outdated", "0"))
        self.assertFalse((self.helper_dir / "tmux").exists())

        shutil.rmtree(self.helper_dir, ignore_errors=True)
        self.installed()
        for shell in shells():
            with self.subTest(shell=shell):
                shutil.rmtree(self.helper_dir / "tmux", ignore_errors=True)
                self.assertEqual(self.query(shell, tmux_socket="work", stored_paths=stored), (self.MISSING, "0"))
                paths_file = self.helper_dir / "tmux/work/paths.json"
                self.assertEqual(paths_file.read_text(), stored)
                self.assertEqual(stat.S_IMODE(paths_file.stat().st_mode), 0o600)
                self.assertEqual(stat.S_IMODE(paths_file.parent.stat().st_mode), 0o700)

                self.assertEqual(self.query(shell, tmux_socket="work", stored_paths=updated), (self.MISSING, "0"))
                self.assertEqual(paths_file.read_text(), updated)

    def test_tmux_usage_query_continues_when_stored_paths_cannot_be_written(self) -> None:
        stored = '{"executable":"/opt/homebrew/bin/tmux","socket":"/tmp/tmux-501/work"}\n'
        node = self.bin / "recorded-node"
        node.write_text(f"""#!/bin/sh
printf '%s\\n' "$@" >> "{self.log}"
printf '{{"version":1,"runtime":"recorded"}}\\n'
""")
        node.chmod(0o755)

        for shell in shells():
            with self.subTest(shell=shell):
                shutil.rmtree(self.helper_dir, ignore_errors=True)
                self.installed()
                # Parent directory is read-only, so `mkdir -p` for `tmux/work` fails.
                self.helper_dir.chmod(0o500)
                try:
                    self.assertEqual(self.query(shell, tmux_socket="work", stored_paths=stored), (self.MISSING, "0"))
                    strict = self.run_script(shell, step="refreshTmuxPaths", tmuxSocket="work", storedPaths=stored)
                    self.assertNotEqual(strict.returncode, 0)
                finally:
                    self.helper_dir.chmod(0o700)

                # Target directory has a runtime record and is read-only, so temp file creation fails.
                folder = self.helper_dir / "tmux/work"
                folder.mkdir(parents=True, exist_ok=True)
                (folder / "runtime-node").write_text(f"{node}\n")
                folder.chmod(0o500)
                try:
                    self.log.write_text("")
                    self.assertEqual(
                        self.query(shell, tmux_socket="work", stored_paths=stored),
                        ('{"version":1,"runtime":"recorded"}', "0"),
                    )
                    self.assertEqual(
                        self.log.read_text().splitlines(),
                        [str(self.helper_dir / "app/usage-query.js"), "--tz", "Asia/Kolkata", "--tmux", "work"],
                    )
                finally:
                    folder.chmod(0o700)

                # `mv` fails after writing the temp file (target is a non-empty directory): temp file is cleaned up.
                blocking = folder / "paths.json"
                (blocking / "keep").mkdir(parents=True)
                self.log.write_text("")
                self.assertEqual(
                    self.query(shell, tmux_socket="work", stored_paths=stored),
                    ('{"version":1,"runtime":"recorded"}', "0"),
                )
                self.assertEqual(list(folder.glob("paths.json.tmp-*")), [])
                strict_mv = self.run_script(shell, step="refreshTmuxPaths", tmuxSocket="work", storedPaths=stored)
                self.assertNotEqual(strict_mv.returncode, 0)
                self.assertEqual(list(folder.glob("paths.json.tmp-*")), [])

    def test_refresh_tmux_paths_updates_only_when_helper_or_stored_paths_already_exist(self) -> None:
        initial = '{"executable":"/usr/local/bin/tmux","socket":"/tmp/tmux-501/work"}\n'
        moved = '{"executable":"/opt/homebrew/bin/tmux","socket":"/tmp/tmux-501/work"}\n'
        for shell in shells():
            with self.subTest(shell=shell):
                shutil.rmtree(self.helper_dir, ignore_errors=True)
                result = self.run_script(shell, step="refreshTmuxPaths", tmuxSocket="work", storedPaths=moved)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertFalse(self.helper_dir.exists())

                paths_file = self.helper_dir / "tmux/work/paths.json"
                paths_file.parent.mkdir(parents=True)
                paths_file.write_text(initial)
                result = self.run_script(shell, step="refreshTmuxPaths", tmuxSocket="work", storedPaths=moved)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(paths_file.read_text(), moved)

                shutil.rmtree(self.helper_dir, ignore_errors=True)
                self.installed()
                result = self.run_script(shell, step="refreshTmuxPaths", tmuxSocket="work", storedPaths=moved)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(paths_file.read_text(), moved)
                self.assertEqual(stat.S_IMODE(paths_file.stat().st_mode), 0o600)

    def test_the_real_helper_answers_from_a_bare_copy(self) -> None:
        node = shutil.which("node")
        if node is None:
            self.skipTest("node not found")
        shutil.copytree(ROOT / "plugin/helper", self.helper_dir / "app")
        folder = self.helper_dir / "sessions/work"
        folder.mkdir(parents=True)
        (folder / "runtime-node").write_text(f"{node}\n")
        self.assertEqual(self.query(), (self.MISSING, "0"))


if __name__ == "__main__":
    if shutil.which("swiftc") is None:
        print("skipping: swiftc not found", file=sys.stderr)
        sys.exit(0)
    unittest.main()
