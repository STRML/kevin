#!/usr/bin/env python3
"""A disposable sshd on 127.0.0.1 for CmuxLiveTests, pointed at a cmux DEV app.

Reuses the isolated backend's sshd, keys and cleanup. Nothing under ~/.ssh is
read or written.

    python3 scripts/fixtures/cmux-ssh.py start --root /tmp/hc-live \\
        --socket /tmp/cmux-debug-<tag>.sock
    xcrun simctl spawn <UDID> launchctl setenv HEELER_CMUX_LIVE_SOCKET /tmp/cmux-debug-<tag>.sock
    xcrun simctl spawn <UDID> launchctl setenv HEELER_CMUX_LIVE_SSH "$(cat /tmp/hc-live/cmux-live-config)"
    make test-app SCHEME=HeelerLiveTests \\
        SIM_DESTINATION='platform=iOS Simulator,id=<UDID>' \\
        TEST_SELECTOR='HeelerLiveTests/CmuxLiveTests'
    xcrun simctl spawn <UDID> launchctl unsetenv HEELER_CMUX_LIVE_SOCKET
    xcrun simctl spawn <UDID> launchctl unsetenv HEELER_CMUX_LIVE_SSH
    python3 scripts/fixtures/cmux-ssh.py stop --root /tmp/hc-live

Every session's CMUX_SOCKET_PATH names that socket and its home is under the
root, so the host loop it runs follows the DEV app and keeps its state there.
Only a socket named cmux-debug*.sock is accepted: the everyday cmux's never is.
"""

import argparse
import base64
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import stat
import subprocess
import sys
import time

DEV_SOCKET = re.compile(r"cmux-debug[A-Za-z0-9._-]*\.sock\Z")
FIXTURE_MARKER = ".heeler-cmux-fixture"
CHECK_MARKER = "heeler-cmux-fixture-check"


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    spec.loader.exec_module(module)
    return module


HERE = Path(__file__).resolve().parent
backend = load("isolated_backend", HERE.parent / "isolated-herdr-backend.py")
keys = load("fixture_keys", HERE / "openssh-ed25519-seed.py")


def everyday_sockets():
    home = Path.home()
    return {os.path.realpath(path) for path in (
        home / ".local/state/cmux/cmux.sock", home / "Library/Application Support/cmux/cmux.sock",
        "/tmp/cmux.sock")}


def socket_refusal(path):
    """Why the fixture will not point at `path`, None when it will."""
    resolved = os.path.realpath(path)
    if not os.path.isabs(path) or any(c.isspace() for c in path):
        return "the socket path must be absolute and hold no space"
    if resolved in everyday_sockets():
        return f"{path} is the everyday cmux's socket"
    if not DEV_SOCKET.match(os.path.basename(path)) or not DEV_SOCKET.match(os.path.basename(resolved)):
        return f"{path} is not named like a cmux DEV app's socket (cmux-debug*.sock)"
    try:
        found = os.stat(resolved)
    except OSError as error:
        return f"cannot read {path}: {error.strerror}"
    if not stat.S_ISSOCK(found.st_mode) or found.st_uid != os.getuid():
        return f"{path} is not a socket of this user's"
    return None


def force_command_script(root, socket):
    return "\n".join([
        "#!/bin/sh",
        "# ForceCommand for the cmux fixture's sshd: only the named DEV socket.",
        "unset CMUX_SURFACE_ID CMUX_WORKSPACE_ID CMUX_TAB_ID CMUX_PANEL_ID",
        "unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_DATA_HOME XDG_RUNTIME_DIR",
        f"HOME={shlex.quote(str(root / 'home'))}; export HOME",
        f"PATH={shlex.quote(backend.isolated_path(root))}; export PATH",
        f"CMUX_SOCKET_PATH={shlex.quote(socket)}; export CMUX_SOCKET_PATH",
        'if [ -n "$SSH_ORIGINAL_COMMAND" ]; then exec /bin/sh -c "$SSH_ORIGINAL_COMMAND"; fi',
        "exec /bin/sh",
        "",
    ])


def session_socket(root, state):
    """The socket a session resolves, asked through the fixture's own sshd."""
    ssh = root / "ssh"
    result = subprocess.run(
        ["ssh", "-F", "/dev/null", "-i", str(ssh / "client_ed25519"), "-p", str(state.ssh_port),
         "-o", "BatchMode=yes", "-o", "IdentitiesOnly=yes", "-o", "IdentityAgent=none",
         "-o", "StrictHostKeyChecking=yes", "-o", f"UserKnownHostsFile={ssh / 'known_hosts'}",
         "-o", "ConnectTimeout=20", f"{state.user}@127.0.0.1",
         f"printf '{CHECK_MARKER} %s %s\\n' \"$CMUX_SOCKET_PATH\" \"$HOME\""],
        stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=90, check=False)
    for line in result.stdout.splitlines():
        fields = line.split(" ")
        if fields[0] == CHECK_MARKER and len(fields) == 3:
            return fields[1], fields[2]
    raise backend.BackendError(
        f"could not read what a session resolves (exit {result.returncode}): {result.stderr.strip()}")


def start_fixture(args, root):
    if not args.socket:
        raise backend.BackendError("--socket names the cmux DEV app's socket")
    refusal = socket_refusal(args.socket)
    if refusal:
        raise backend.BackendError(f"refusing to run: {refusal}")
    if any(c.isspace() for c in str(root)):
        raise backend.BackendError("choose a root without spaces")
    if (root / FIXTURE_MARKER).exists():
        raise backend.BackendError("a cmux fixture is already there; run stop before reusing this root")
    port = backend.choose_port(args.port, backend.SSH_PORT_RANGE, "SSH")
    backend.prepare_root(root)
    (root / FIXTURE_MARKER).write_text("Created by scripts/fixtures/cmux-ssh.py\n")
    state = backend.State(root=str(root), user=backend.current_user(), herdr="", sessions=[], started_at=time.time())
    backend.save_state(state)
    try:
        backend.start_sshd(state, port, [], use_pam=False, log_level="DEBUG1")
        # sshd reads the ForceCommand's file for each session, and none has begun.
        replacement = root / "force-command.sh.new"
        replacement.write_text(force_command_script(root, args.socket))
        replacement.chmod(0o755)
        replacement.replace(root / "force-command.sh")
        found = session_socket(root, state)
        if found != (args.socket, str(root / "home")):
            raise backend.BackendError(f"refusing to run: a session resolves {found}")
    except BaseException:
        print(f"start failed; stopping what was started (logs kept in {root}/logs; run stop to remove it)",
              file=sys.stderr)
        backend.stop_processes(state)
        raise
    config = {"host": "127.0.0.1", "port": port, "username": state.user, "socketPath": args.socket,
              "deviceKeySeed": base64.b64encode(keys.seed(str(root / "ssh/client_ed25519"))).decode()}
    path = root / "cmux-live-config"
    path.touch(mode=0o600)
    path.write_text(base64.b64encode(json.dumps(config).encode()).decode() + "\n")
    print(f"Fixture ready on 127.0.0.1:{port}; configuration: {path}")
    return 0


def stop_fixture(root):
    backend.load_state(root)  # Refuse arbitrary directories.
    if not (root / FIXTURE_MARKER).exists():
        raise backend.BackendError(f"{root} is not a cmux fixture root")
    return backend.command_stop(argparse.Namespace(root=root, keep=False))


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["start", "stop"])
    parser.add_argument("--root", required=True, type=Path)
    parser.add_argument("--socket", help="the cmux DEV app's socket")
    parser.add_argument("--port", type=int)
    args = parser.parse_args(argv)
    root = args.root.resolve()
    try:
        return stop_fixture(root) if args.command == "stop" else start_fixture(args, root)
    except backend.BackendError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
