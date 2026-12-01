extension CmuxHostLoop {
    /// Runs under macOS's own Python 3.9 with the standard library alone.
    static let program = #"""
import json
import os
import pwd
import re
import select
import shlex
import signal
import socket
import subprocess
import sys
import time

TIMING = {
    "poll": 1.0 / 15,
    "list": 1.0,
    "renew": 1.0,
    "grace": 1.5,
    "heartbeat": 5.0,
    "silence": 30.0,
    "backoff": [0.5, 1.0, 2.0, 4.0, 8.0, 10.0],
    "call": 5.0,
}
DEFAULT_SOCKET = "~/.local/state/cmux/cmux.sock"
COMMAND_LIMIT = 4 * 1024 * 1024
EXIT_FLUSH_SECONDS = 1.0
PS = ("/bin/ps", "-axo", "pid=,pgid=,tpgid=,tty=,comm=")
VARIABLE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*\Z")
# One line that POSIX shells and fish read alike, so the login shell's PATH reaches the program.
LAUNCH = "exec /bin/sh -c \"$KEVIN_LAUNCH\""

UUID = re.compile(r"[0-9A-Fa-f]{8}-(?:[0-9A-Fa-f]{4}-){3}[0-9A-Fa-f]{12}\Z")

KEYS = {
    "enter": "enter",
    "escape": "escape",
    "tab": "tab",
    "shift-tab": "shift+tab",
    "shift-enter": "shift+enter",
    "alt-enter": "alt+enter",
    "backspace": "backspace",
    "delete": "delete",
    "up": "up",
    "down": "down",
    "left": "left",
    "right": "right",
    "home": "home",
    "end": "end",
    "page-up": "pageup",
    "page-down": "pagedown",
}
KEYS.update(("ctrl-" + letter, "ctrl+" + letter) for letter in "abcdefghijklmnopqrstuvwxyz")

# cmux advances these for every capture, whether or not the screen changed.
CAPTURE_COUNTERS = (
    "render_revision",
    "terminal_theme_revision",
    "state_seq",
    "applied_input_sequence",
    "delta_base_render_revision",
    "delta_base_history_rows",
)

GROUP_KEYS = ("id", "name", "is_collapsed", "is_pinned")
WORKSPACE_KEYS = (
    "id", "window_id", "title", "current_directory", "is_selected", "is_pinned", "group_id",
    "has_unread", "unread_count", "preview", "preview_at", "last_activity_at",
)
TERMINAL_KEYS = (
    "id", "title", "current_directory", "is_focused", "is_ready", "agent_source", "agent_state",
)


class Unavailable(Exception):
    def __init__(self, reason, detail):
        super().__init__(detail)
        self.reason = reason
        self.detail = detail


class Lost(Exception):
    pass


class Failure(Exception):
    def __init__(self, code, message):
        super().__init__(message)
        self.code = code
        self.message = message


# Run after the profile, which can put other directories ahead of the wrappers cmux seeds into PATH
# to follow its agents. Only a directory this user alone can write is trusted.
SHIMS = r"""for _kevin_root in "$CMUX_CLAUDE_WRAPPER_SHIM_ROOT" "$CMUX_AGENT_COMMAND_SHIM_ROOT"; do
  case $_kevin_root in /*) ;; *) continue ;; esac
  [ -d "$_kevin_root" ] && [ ! -L "$_kevin_root" ] && [ -O "$_kevin_root" ] || continue
  [ -z "$(/usr/bin/find "$_kevin_root" -prune \( -perm -020 -o -perm -002 \))" ] || continue
  PATH="$_kevin_root:$PATH"
done
export PATH"""
# cmux learns a pane's tty from its shell's prompt hooks, which a program started this way never runs.
REPORT_TTY = r"""if [ -n "$CMUX_PANEL_ID" ] && [ -n "$CMUX_SOCKET_PATH" ] && _kevin_tty=$(/usr/bin/tty); then
  printf 'report_tty %s --tab=%s --panel=%s\n' "${_kevin_tty##*/}" "$CMUX_TAB_ID" "$CMUX_PANEL_ID" |
    /usr/bin/nc -U -w 1 "$CMUX_SOCKET_PATH" >/dev/null 2>&1 &
fi"""


def connect_socket():
    path = os.environ.get("CMUX_SOCKET_PATH") or os.path.expanduser(DEFAULT_SOCKET)
    if os.stat(path).st_uid != os.getuid():
        raise Unavailable("foreign_socket", "Another user owns " + path)
    connection = socket.socket(socket.AF_UNIX)
    connection.settimeout(TIMING["call"])
    try:
        connection.connect(path)
    except OSError as error:
        connection.close()
        raise OSError(error.errno, error.strerror, path)
    return connection, path


def list_processes():
    completed = subprocess.run(
        PS, stdin=subprocess.DEVNULL, capture_output=True, timeout=TIMING["call"], check=True)
    return completed.stdout.decode("utf-8", "replace")


def foreground_by_tty(table):
    """Each terminal's foreground group, named by its leader or its lowest surviving member."""
    found = {}
    for line in table.splitlines():
        fields = line.split(None, 4)
        if len(fields) != 5 or fields[1] != fields[2] or not fields[0].isdigit():
            continue
        pid, group, _, tty, command = fields
        candidate = (pid != group, int(pid), command)
        if tty not in found or candidate < found[tty]:
            found[tty] = candidate
    return {tty: (pid, command) for tty, (_, pid, command) in found.items()}


def ttys_of(tree):
    """The terminals whose shell has told cmux its tty."""
    found = {}
    for window in tree.get("windows") or []:
        for workspace in window.get("workspaces") or []:
            for pane in workspace.get("panes") or []:
                for surface in pane.get("surfaces") or []:
                    tty = surface.get("tty")
                    if tty:
                        found[surface.get("id")] = tty.replace("/dev/", "")
    return found


class Cmux:
    def __init__(self, connection, timeout):
        self.connection = connection
        self.timeout = timeout
        self.buffer = b""
        self.count = 0

    def call(self, method, params):
        self.count += 1
        identifier = "k%d" % self.count
        request = {"id": identifier, "method": method, "params": params}
        data = json.dumps(request, ensure_ascii=False).encode("utf-8", "replace") + b"\n"
        deadline = time.monotonic() + self.timeout
        try:
            self.connection.settimeout(self.timeout)
            self.connection.sendall(data)
        except OSError as error:
            # A refusing cmux may have written why before it closed.
            self._reply(identifier, deadline)
            raise Lost(str(error))
        return self._reply(identifier, deadline)

    def _reply(self, identifier, deadline):
        while True:
            line = self._line(deadline)
            if line.startswith(b"ERROR:"):
                text = line.decode("utf-8", "replace")
                reason = "auth_required" if "Authentication" in text else "refused"
                raise Unavailable(reason, text)
            try:
                reply = json.loads(line)
                if reply.get("id") != identifier:
                    continue
                if reply.get("ok") is True:
                    return reply.get("result") or {}
                error = reply.get("error") or {}
                code = str(error.get("code") or "error")
                message = str(error.get("message") or "")
            except (ValueError, AttributeError) as error:
                raise Lost("cmux sent an unreadable reply: %s" % error)
            if code == "auth_required":
                raise Unavailable(code, message)
            raise Failure(code, message)

    def _line(self, deadline):
        while b"\n" not in self.buffer:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise Lost("cmux did not answer in time")
            try:
                self.connection.settimeout(remaining)
                data = self.connection.recv(65536)
            except OSError as error:
                raise Lost(str(error) or "cmux did not answer in time")
            if not data:
                raise Lost("cmux closed the connection")
            self.buffer += data
        line, self.buffer = self.buffer.split(b"\n", 1)
        return line

    def close(self):
        try:
            self.connection.close()
        except OSError:
            pass


class Output:
    """Standard output that never blocks, so a stalled SSH channel stops the polling instead."""

    def __init__(self, descriptor):
        self.descriptor = descriptor
        self.buffer = bytearray()
        self.broken = False
        self.written_at = time.monotonic()
        os.set_blocking(descriptor, False)

    def emit(self, event):
        line = json.dumps(event, ensure_ascii=False, separators=(",", ":"))
        self.buffer += line.encode("utf-8", "replace") + b"\n"
        self.written_at = time.monotonic()
        self.flush()

    def flush(self):
        while self.buffer and not self.broken:
            try:
                count = os.write(self.descriptor, self.buffer)
            except BlockingIOError:
                return
            except OSError:
                self.broken = True
                return
            del self.buffer[:count]

    def drain(self, seconds):
        deadline = time.monotonic() + seconds
        while self.buffer and not self.broken and time.monotonic() < deadline:
            select.select([], [self.descriptor], [], max(0.0, deadline - time.monotonic()))
            self.flush()


class Attachment:
    def __init__(self):
        self.poll_at = 0.0
        self.painted = None
        # The size this phone wants, and whether its report is the one cmux holds.
        self.size = None
        self.asserting = False
        self.activated_at = 0.0
        self.renew_at = 0.0

    def activate(self):
        if self.size is None:
            return
        self.asserting = True
        self.activated_at = time.monotonic()
        self.renew_at = 0.0
        self.poll_at = 0.0


def uuid_of(command, key):
    value = command.get(key)
    if not isinstance(value, str) or not UUID.match(value):
        raise Failure("invalid", key + " must be a UUID")
    return value


def text_of(value):
    return isinstance(value, str) and "\0" not in value


def launch_of(command):
    """The `surface.create` fields that start a terminal with its program, in one request."""
    cwd = command.get("cwd")
    arguments = command.get("argv", [])
    environment = command.get("env", {})
    if cwd is not None and not (text_of(cwd) and cwd):
        raise Failure("invalid", "cwd must be a path")
    if not isinstance(arguments, list) or not all(map(text_of, arguments)):
        raise Failure("invalid", "argv must be a list of strings")
    if not isinstance(environment, dict) or not all(
            VARIABLE.match(name) and text_of(value) for name, value in environment.items()):
        raise Failure("invalid", "env must map variable names to strings")
    fields = {} if cwd is None else {"working_directory": cwd}
    if not arguments and not environment:
        return fields
    shell = pwd.getpwuid(os.getuid()).pw_shell or "/bin/zsh"
    script = ["unset KEVIN_LAUNCH"]
    script += ["export %s=%s" % (name, shlex.quote(value)) for name, value in sorted(environment.items())]
    script += [SHIMS, REPORT_TTY]
    script.append("exec " + " ".join(map(shlex.quote, arguments or [shell, "-l"])))
    fields["initial_command"] = "%s -lic %s" % (shlex.quote(shell), shlex.quote(LAUNCH))
    fields["startup_environment"] = {"KEVIN_LAUNCH": "\n".join(script)}
    return fields


def pick(value, keys):
    return {key: value.get(key) for key in keys}


def inventory_of(listing):
    return {
        "groups": [pick(group, GROUP_KEYS) for group in listing.get("groups") or []],
        "workspaces": [
            dict(
                pick(workspace, WORKSPACE_KEYS),
                terminals=[pick(terminal, TERMINAL_KEYS) for terminal in workspace.get("terminals") or []])
            for workspace in listing.get("workspaces") or []
        ],
    }


def surfaces_of(inventory):
    return {
        terminal["id"]: workspace["id"]
        for workspace in inventory["workspaces"]
        for terminal in workspace["terminals"]
    }


class Loop:
    def __init__(self, connect, processes, client, timing, output):
        self.connector = connect
        self.processes = processes
        self.client = client
        self.timing = timing
        self.output = output
        self.cmux = None
        self.generation = 0
        self.attached = {}
        self.listed = {}
        self.inventory = None
        self.list_at = 0.0
        self.retry_at = 0.0
        self.failures = 0
        self.reported = None
        self.heard_at = time.monotonic()
        self.pending = b""
        self.stopping = False
        self.commands = {
            "attach": self.attach,
            "detach": self.detach,
            "input": self.input,
            "key": self.key,
            "viewport": self.viewport,
            "clear_viewport": self.clear_viewport,
            "create_terminal": self.create_terminal,
            "close": self.close_target,
        }

    def emit(self, kind, **fields):
        self.output.emit(dict(t=kind, **fields))

    def event(self, kind, **fields):
        self.emit(kind, gen=self.generation, **fields)

    def connect(self):
        cmux = None
        try:
            connection, path = self.connector()
            cmux = Cmux(connection, self.timing["call"])
            listing = cmux.call("mobile.workspace.list", {})
        except Unavailable as error:
            self.unavailable(error.reason, error.detail, cmux)
        except OSError as error:
            self.unavailable("not_running", str(error), cmux)
        except (Lost, Failure) as error:
            self.unavailable("socket_error", str(error), cmux)
        else:
            self.cmux = cmux
            self.generation += 1
            self.failures = 0
            self.reported = None
            self.inventory = None
            self.event("connected", socket=path)
            self.publish(listing)

    def unavailable(self, reason, detail, cmux):
        if cmux:
            cmux.close()
        if (reason, detail) != self.reported:
            self.reported = (reason, detail)
            self.emit("unavailable", reason=reason, detail=detail)
        self.back_off()

    def back_off(self):
        delays = self.timing["backoff"]
        self.retry_at = time.monotonic() + delays[min(self.failures, len(delays) - 1)]
        self.failures += 1

    def disconnect(self):
        for surface in list(self.attached):
            self.drop(surface, "disconnected")
        self.cmux.close()
        self.cmux = None
        self.listed = {}
        self.back_off()

    def call(self, method, params):
        if self.cmux is None:
            raise Failure("disconnected", "cmux is not connected")
        try:
            return self.cmux.call(method, params)
        except Unavailable as error:
            self.disconnect()
            self.unavailable(error.reason, error.detail, None)
            raise Failure("disconnected", error.detail)
        except Lost as error:
            self.disconnect()
            raise Failure("unknown_delivery", str(error))

    def drop(self, surface, reason):
        if self.attached.pop(surface, None) is not None:
            self.event("detached", surface_id=surface, reason=reason)

    def foregrounds(self):
        try:
            ttys = ttys_of(self.call("system.tree", {"all_windows": True}))
        except Failure:
            return {}
        front = {}
        if ttys:
            try:
                front = foreground_by_tty(self.processes())
            except (OSError, subprocess.SubprocessError):
                pass
        return {surface: (tty,) + front.get(tty, (None, None)) for surface, tty in ttys.items()}

    def publish(self, listing):
        inventory = inventory_of(listing)
        found = self.foregrounds()
        if self.cmux is None:
            return
        for workspace in inventory["workspaces"]:
            for terminal in workspace["terminals"]:
                tty, pid, command = found.get(terminal["id"], (None, None, None))
                terminal.update(tty=tty, foreground_pid=pid, foreground_executable=command)
        self.list_at = time.monotonic() + self.timing["list"]
        self.listed = surfaces_of(inventory)
        if inventory != self.inventory:
            self.inventory = inventory
            self.event("inventory", **inventory)
        for surface in [s for s in self.attached if s not in self.listed]:
            self.drop(surface, "closed")

    def refresh(self):
        self.list_at = time.monotonic() + self.timing["list"]
        try:
            listing = self.call("mobile.workspace.list", {})
        except Failure:
            return
        self.publish(listing)

    def poll(self, surface):
        attachment = self.attached[surface]
        now = time.monotonic()
        attachment.poll_at = now + self.timing["poll"]
        renewing = attachment.asserting and now >= attachment.renew_at
        params = {"surface_id": surface}
        if renewing:
            columns, rows = attachment.size
            params.update(client_id=self.client, viewport_columns=columns, viewport_rows=rows)
        try:
            result = self.call("mobile.terminal.replay", params)
        except Failure as error:
            # cmux can refuse the size while it resizes; plain replays must keep painting.
            if renewing:
                attachment.renew_at = now + self.timing["renew"]
            self.replay_failed(surface, attachment, error)
            return
        in_grace = now < attachment.activated_at + self.timing["grace"]
        if renewing:
            attachment.renew_at = now if in_grace else now + self.timing["renew"]
        elif attachment.asserting and not in_grace and self.taken_over(result, attachment.size):
            attachment.asserting = False
            self.event("viewport", surface_id=surface, active=False, reason="taken_over")
        self.paint(surface, attachment, result.get("render_grid"))

    def replay_failed(self, surface, attachment, error):
        if error.code == "not_found":
            self.drop(surface, "closed")
        elif error.code == "detached" and attachment.size:
            attachment.asserting = False
            attachment.size = None
            self.event("viewport", surface_id=surface, active=False, reason="disconnected_on_mac")

    def taken_over(self, result, size):
        # Every phone reports under one client id, so a different size under it is another phone's.
        for participant in (result.get("size_state") or {}).get("participants") or []:
            if participant.get("id") == "mobile:" + self.client:
                viewport = participant.get("viewport") or {}
                return (viewport.get("cols"), viewport.get("rows")) != size
        return False

    def paint(self, surface, attachment, grid):
        if not isinstance(grid, dict):
            return
        content = {key: value for key, value in grid.items() if key not in CAPTURE_COUNTERS}
        content = json.dumps(content, sort_keys=True)
        if content != attachment.painted:
            attachment.painted = content
            self.event("grid", surface_id=surface, grid=grid)

    def clear(self, surface):
        self.call("mobile.terminal.viewport", {"surface_id": surface, "client_id": self.client, "clear": True})

    def release_all(self):
        for surface, attachment in list(self.attached.items()):
            if not attachment.asserting:
                continue
            try:
                self.clear(surface)
            except Failure:
                continue

    def attachment(self, command):
        surface = uuid_of(command, "surface_id")
        if surface not in self.attached:
            raise Failure("not_attached", "The terminal is not attached")
        return surface, self.attached[surface]

    def attach(self, command):
        surface = uuid_of(command, "surface_id")
        if surface not in self.listed:
            raise Failure("not_found", "Terminal surface not found")
        attachment = self.attached.setdefault(surface, Attachment())
        attachment.painted = None
        attachment.poll_at = 0.0
        return {"surface_id": surface}

    def detach(self, command):
        surface = uuid_of(command, "surface_id")
        attachment = self.attached.pop(surface, None)
        if attachment and attachment.asserting:
            self.clear(surface)
        return {"surface_id": surface}

    def send(self, surface, attachment, method, params):
        try:
            result = self.call(method, params)
        except Failure as error:
            if error.code == "not_found":
                self.drop(surface, "closed")
            raise
        attachment.activate()
        attachment.poll_at = 0.0
        reply = {"surface_id": surface}
        if result.get("queued"):
            reply["queued"] = True
        return reply

    def input(self, command):
        surface, attachment = self.attachment(command)
        text = command.get("text")
        if not isinstance(text, str) or not text:
            raise Failure("invalid", "text must be a non-empty string")
        params = {"surface_id": surface, "client_id": self.client, "text": text}
        if command.get("paste") is True:
            return self.send(surface, attachment, "mobile.terminal.paste", dict(params, submit_key="none"))
        return self.send(surface, attachment, "mobile.terminal.input", params)

    def key(self, command):
        surface, attachment = self.attachment(command)
        name = command.get("key")
        if not isinstance(name, str) or name not in KEYS:
            raise Failure("invalid", "Unknown key")
        return self.send(surface, attachment, "surface.send_key", {"surface_id": surface, "key": KEYS[name]})

    def viewport(self, command):
        surface, attachment = self.attachment(command)
        columns, rows = command.get("columns"), command.get("rows")
        if type(columns) is not int or type(rows) is not int or columns <= 0 or rows <= 0:
            raise Failure("invalid", "columns and rows must be positive integers")
        # cmux's own limits, so a report reads back as it was sent.
        attachment.size = (min(max(columns, 20), 300), min(max(rows, 5), 120))
        attachment.activate()
        return {"surface_id": surface}

    def clear_viewport(self, command):
        surface = uuid_of(command, "surface_id")
        attachment = self.attached.get(surface)
        if attachment:
            attachment.size = None
            attachment.asserting = False
        self.clear(surface)
        return {"surface_id": surface}

    def create_terminal(self, command):
        params = launch_of(command)
        if command.get("workspace_id") is not None:
            params["workspace_id"] = uuid_of(command, "workspace_id")
        result = self.call("surface.create", params)
        surface, workspace = result.get("surface_id"), result.get("workspace_id")
        if not surface or not workspace:
            raise Failure("error", "cmux did not name the terminal it created")
        # Attachable before the next list.
        self.listed[surface] = workspace
        self.list_at = 0.0
        return {"surface_id": surface, "workspace_id": workspace}

    def close_target(self, command):
        force = command.get("force") is True
        if command.get("surface_id") is None:
            workspace = uuid_of(command, "workspace_id")
            self.call("workspace.close", {"workspace_id": workspace, "force": force})
            self.list_at = 0.0
            return {"workspace_id": workspace}
        surface = uuid_of(command, "surface_id")
        workspace = self.listed.get(surface)
        if workspace is None:
            raise Failure("not_found", "Terminal surface not found")
        self.call("surface.close", {"surface_id": surface, "workspace_id": workspace, "force": force})
        self.drop(surface, "closed")
        self.list_at = 0.0
        return {"surface_id": surface}

    def handle(self, line):
        try:
            command = json.loads(line)
            name = command.get("cmd")
            identifier = command.get("id")
        except (ValueError, AttributeError):
            return
        if identifier is None:
            return
        try:
            if self.cmux is None:
                raise Failure("disconnected", "cmux is not connected")
            if command.get("gen") != self.generation:
                raise Failure("stale", "The command was for an earlier cmux connection")
            run = self.commands.get(name) if isinstance(name, str) else None
            if run is None:
                raise Failure("invalid", "Unknown command")
            reply = run(command)
        except Failure as error:
            self.emit("result", id=identifier, ok=False, error={"code": error.code, "message": error.message})
        else:
            self.emit("result", id=identifier, ok=True, **reply)

    def read(self, descriptor):
        try:
            data = os.read(descriptor, 65536)
        except BlockingIOError:
            return
        except OSError:
            data = b""
        if not data:
            self.stopping = True
            return
        self.heard_at = time.monotonic()
        self.pending += data
        while b"\n" in self.pending:
            line, self.pending = self.pending.split(b"\n", 1)
            self.handle(line)
        if len(self.pending) > COMMAND_LIMIT:
            self.stopping = True

    def work(self):
        """Does what is due and returns when the next thing is."""
        if self.cmux is None and time.monotonic() >= self.retry_at:
            self.connect()
        if self.output.buffer:
            return None
        if self.cmux is not None and time.monotonic() >= self.list_at:
            self.refresh()
        for surface in list(self.attached):
            attachment = self.attached.get(surface)
            if attachment and time.monotonic() >= attachment.poll_at:
                self.poll(surface)
        if time.monotonic() >= self.output.written_at + self.timing["heartbeat"]:
            self.emit("alive")
        due = [self.output.written_at + self.timing["heartbeat"]]
        due.append(self.retry_at if self.cmux is None else self.list_at)
        due.extend(attachment.poll_at for attachment in self.attached.values())
        return min(due)

    def run(self, descriptor):
        try:
            while not self.stopping and not self.output.broken:
                due = self.work()
                now = time.monotonic()
                if now >= self.heard_at + self.timing["silence"]:
                    return
                wait = 1.0 if due is None else min(max(due - now, 0.0), 1.0)
                wait = min(wait, max(self.heard_at + self.timing["silence"] - now, 0.0))
                writers = [self.output.descriptor] if self.output.buffer else []
                readable, writable, _ = select.select([descriptor], writers, [], wait)
                if writable:
                    self.output.flush()
                if readable and not self.stopping:
                    self.read(descriptor)
        finally:
            self.release_all()
            self.output.drain(EXIT_FLUSH_SECONDS)


def probe(loop):
    loop.connect()
    loop.output.drain(EXIT_FLUSH_SECONDS)


def main(argv, connect=None, timing=None, processes=None):
    mode, client = argv[0], argv[1]
    loop = Loop(
        connect or connect_socket, processes or list_processes, client, dict(TIMING, **(timing or {})),
        Output(sys.stdout.fileno()))
    if mode == "probe":
        probe(loop)
        return 0

    def stop(number, frame):
        loop.stopping = True

    for number in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM):
        signal.signal(number, stop)
    loop.run(sys.stdin.fileno())
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
"""#
}
