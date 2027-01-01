#!/usr/bin/env python3
"""Run the cmux host loop against a fake cmux socket server.

Extracts the Python program that CmuxHostLoop+Script.swift embeds and runs it
under /usr/bin/python3 as a real subprocess. The fake server answers on the far
end of inherited socketpairs, so nothing here binds a socket path or can reach a
cmux of yours. The shell-wrapper checks also need swiftc and skip without it.
Uses only Python's standard library.
"""

from __future__ import annotations

import copy
import json
import math
import os
import pwd
import queue
import shlex
import shutil
import signal
import socket
import subprocess
import tempfile
import threading
import time
import unittest
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "Sources/Heeler/Transport/Cmux"
PROGRAM_FILE = SOURCES / "CmuxHostLoop+Script.swift"
VECTORS = json.loads((ROOT / "plugin/test-vectors/cmux-wire-v1.json").read_text())
SYSTEM_PYTHON = "/usr/bin/python3"

ONE = "11111111-1111-4111-8111-111111111111"
TWO = "22222222-2222-4222-8222-222222222222"
NEW = "33333333-3333-4333-8333-333333333333"
BROWSER = "44444444-4444-4444-8444-444444444444"
WORKSPACE = "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA"
OTHER_WORKSPACE = "DDDDDDDD-DDDD-4DDD-8DDD-DDDDDDDDDDDD"

NOBODY = "0" * 32
ATTACHED = {"detach", "input", "key", "viewport", "clear_viewport", "settle", "scroll", "click", "wheel"}
REFUSAL = "ERROR: Access denied - only processes started inside cmux can connect"

TIMING = {
    "poll": 0.02,
    "list": 0.05,
    "processes": 0.15,
    "tree": 0.5,
    "renew": 0.1,
    "heartbeat": 0.2,
    "silence": 20.0,
    "backoff": [0.05, 0.1, 0.2],
    "call": 0.5,
    "fresh": 0.15,
    "guard": [0.2, 0.2, 0.3, 0.5],
    "environments": 0.2,
    "launch": 30.0,
    "summaries": 0.1,
    "summary_gap": 0.5,
    "boot_retry": 0.3,
    "summary_age": 90.0,
}

BOOTSTRAP = r"""
import json, socket, sys, time
source_path, plan, timing, options, argv = (
    sys.argv[1], json.loads(sys.argv[2]), json.loads(sys.argv[3]), json.loads(sys.argv[4]), sys.argv[5:])
table_path = source_path + ".ps"
namespace = {"__name__": "cmux_host_loop"}
with open(source_path, encoding="utf-8") as handle:
    exec(compile(handle.read(), "cmux_host_loop", "exec"), namespace)

login_shell = options.pop("login_shell", None)
if login_shell:
    real = namespace["pwd"]
    class Login:
        @staticmethod
        def getpwuid(uid):
            return type("Entry", (), {"pw_shell": login_shell, "pw_dir": real.getpwuid(uid).pw_dir})
    namespace["pwd"] = Login

failures = {
    "missing": FileNotFoundError(2, "No such file or directory"),
    "denied": PermissionError(13, "Permission denied"),
    "unnamed": OSError("AF_UNIX path too long"),
}
opened = []

def connect():
    sys.stderr.write("connect %f\n" % time.monotonic())
    sys.stderr.flush()
    step = plan.pop(0) if plan else "missing"
    if step in failures:
        raise failures[step]
    opened.append(socket.socket(fileno=step))
    return opened[-1], "/fake/cmux.sock"

def environments():
    sys.stderr.write("environments\n")
    sys.stderr.flush()
    with open(source_path + ".env", encoding="utf-8") as handle:
        text = handle.read()
    if text == "refused":
        raise OSError(1, "Operation not permitted")
    return text

def processes():
    with open(table_path, encoding="utf-8") as handle:
        text = handle.read()
    if text == "refused":
        raise OSError(1, "Operation not permitted")
    return text

# Darwin rejects the whole -t list if one device disappeared.
if options.pop("emulate_scoped_ps", False):
    import subprocess
    def run_ps(args, **kwargs):
        print('ps', *args[1:-1], file=sys.stderr, flush=True)
        lines = processes().splitlines(keepends=True)
        if "-t" in args:
            selected = set(args[args.index("-t") + 1].split(","))
            if selected - {line.split()[3] for line in lines if line.strip()}:
                raise subprocess.CalledProcessError(1, args)
            lines = [line for line in lines if line.strip() and line.split()[3] in selected]
        elif "-axo" not in args:
            raise AssertionError(args)
        return subprocess.CompletedProcess(args, 0, stdout="".join(lines).encode())
    namespace["subprocess"].run = run_ps
    process_reader = None
else:
    process_reader = processes

# A test moves the loop's clock on by writing the seconds here, and a quiet spell passes at once.
if options.pop("movable_clock", False):
    class Clock:
        def __getattr__(self, name):
            return getattr(time, name)
        def monotonic(self):
            try:
                with open(source_path + ".clock", encoding="utf-8") as handle:
                    return time.monotonic() + float(handle.read() or 0)
            except FileNotFoundError:
                return time.monotonic()
    namespace["time"] = Clock()

# cmux's event stream, acknowledged and then silent.
if options.pop("event_stream", False):
    far_ends = []
    def event_connect():
        near, far = socket.socketpair()
        far.sendall(b'{"type":"ack","boot_id":"boot-1"}\n')
        far_ends.append(far)
        return near, "/fake/cmux.sock"
    options["event_connect"] = event_connect

status = namespace["main"](argv, connect=connect, timing=timing, processes=process_reader, environments=environments,
                           **options)
sys.stderr.write("left open %d\n" % sum(connection.fileno() >= 0 for connection in opened))
sys.exit(status)
"""


def program() -> str:
    if not PROGRAM_FILE.exists():
        raise AssertionError(f"{PROGRAM_FILE} does not exist")
    text = PROGRAM_FILE.read_text(encoding="utf-8")
    start = text.index('#"""\n') + len('#"""\n')
    end = text.index('\n"""#', start)
    return text[start:end] + "\n"


# pid, process group, foreground group, tty, UTC start date, command
PROCESSES = """
  100   100   200 ttys001  Wed Jan 01 00:00:00 2020 -zsh
  200   200   200 ttys001  Wed Jan 01 00:00:00 2020 /opt/homebrew/bin/claude
  201   200   200 ttys001  Wed Jan 01 00:00:00 2020 /usr/bin/helper with spaces
  300   300   300 ??       Wed Jan 01 00:00:00 2020 /usr/sbin/daemon
"""


def host_now():
    return time.clock_gettime(time.CLOCK_MONOTONIC)


def terminal(surface: str, title: str, **extra):
    base = {
        "id": surface, "title": title, "current_directory": "/tmp", "is_focused": False,
        "is_ready": True, "agent_source": None, "agent_state": None,
    }
    base.update(extra)
    return base


def workspace(identifier: str, terminals: list):
    surfaces = [{"surface_id": t["id"], "kind": "terminal", "title": t["title"]} for t in terminals]
    surfaces.append({"surface_id": BROWSER, "kind": "browser", "title": "docs"})
    return {
        "id": identifier, "window_id": "CCCCCCCC-CCCC-4CCC-8CCC-CCCCCCCCCCCC", "title": "ws",
        "current_directory": "/tmp", "is_selected": False, "is_pinned": False, "group_id": None,
        "has_unread": False, "unread_count": 0, "preview": None, "preview_at": None,
        "last_activity_at": 1.0, "custom_color": None, "description": None,
        "terminals": terminals, "surfaces": surfaces, "simulators": [],
    }


class FakeCmux:
    """The behaviour of cmux 0.65.2 this loop depends on, over any number of sockets."""

    def __init__(self):
        self.lock = threading.RLock()
        self.workspaces = [workspace(WORKSPACE, [terminal(ONE, "one"), terminal(TWO, "two")])]
        self.screens = {ONE: "first", TWO: "second", NEW: ""}
        self.without_grid: set = set()
        self.viewports: dict = {}
        # As the DEV app behaves: a size lapses after `lease`, the pane keeps it, and only
        # clearing a size cmux still knows gives the pane back.
        self.lease = 5.0
        self.renewed: dict = {}
        self.panes: dict = {}
        self.refuse_first_lease = False
        self.cold: set = set()
        # cmux 0.65.2's source gives the pane back some seconds after the last name lapses.
        self.lapse_restores = False
        self.sized: list = []
        self.calls: list = []
        self.refusal = None
        self.auth_required = False
        self.hang: set = set()
        self.docks: list = []
        self.errors: dict = {}
        self.resizing = False
        self.ttys = {ONE: "ttys001", TWO: None}
        self.revision = 0
        self.history = []
        self.connections: list = []
        self.revoked: set = set()
        self.slow: dict = {}
        self.state = tempfile.TemporaryDirectory()
        # Where the Helper keeps what it writes, and the boot cmux reports to a stream.
        self.helper = tempfile.TemporaryDirectory()
        self.boot = "boot-1"
        self.discarded = False
        self.launched: list = []
        # The terminal modes every pane reports; its program reads the mouse unless a test says not.
        self.modes = [mode(1000), mode(1006)]
        self.active_screen = "alternate"
        # The Mac's own split of a pane, which clamps it unless the size policy ranks a phone first.
        self.mac_split: dict = {}
        self.policies: dict = {}
        # A cmux from before replays took an anchor reads the viewport and says nothing of it.
        self.ignores_anchor = False
        # Methods on which cmux drops the connection.
        self.cut: set = set()
        self.unnamed = False
        # What a pane shows from the moment cmux next says `detached` of it.
        self.screen_after_refusal = None

    def discard(self):
        self.state.cleanup()
        self.helper.cleanup()
        for connection in self.connections:
            connection.close()

    def disconnect_on_mac(self, surface, client):
        with self.lock:
            # cmux's `disconnect` refuses a participant that is not sizing the pane.
            reports = self.viewports.get(surface, {})
            if reports.pop(client, None) is None:
                raise AssertionError("cmux can only disconnect a viewer that has sized the pane")
            self.renewed.pop((surface, client), None)
            self.panes[surface] = (
                (min(s[0] for s in reports.values()), min(s[1] for s in reports.values())) if reports else None)
            self.revoked.add((surface, client))

    def called(self, method: str) -> list:
        with self.lock:
            return [params for name, params in self.calls if name == method]

    def close_surface(self, surface: str):
        with self.lock:
            self.screens.pop(surface, None)
            for entry in self.workspaces:
                entry["terminals"] = [t for t in entry["terminals"] if t["id"] != surface]
                entry["surfaces"] = [s for s in entry["surfaces"] if s["surface_id"] != surface]

    def serve(self, connection: socket.socket):
        self.connections.append(connection)
        thread = threading.Thread(target=self._serve, args=(connection,), daemon=True)
        thread.start()

    def _serve(self, connection: socket.socket):
        buffer = b""
        try:
            while True:
                data = connection.recv(65536)
                if not data:
                    return
                buffer += data
                while b"\n" in buffer:
                    line, buffer = buffer.split(b"\n", 1)
                    if self.refusal:
                        connection.sendall(self.refusal.encode() + b"\n")
                        connection.shutdown(socket.SHUT_RDWR)
                        return
                    request = json.loads(line)
                    if request["method"] in self.cut:
                        connection.shutdown(socket.SHUT_RDWR)
                        return
                    reply = self._reply(request["method"], request.get("params", {}))
                    if reply is None:
                        continue
                    reply["id"] = request["id"]
                    connection.sendall(json.dumps(reply, ensure_ascii=False).encode() + b"\n")
        except OSError:
            return

    def _reply(self, method: str, params: dict):
        with self.lock:
            self.calls.append((method, copy.deepcopy(params)))
            if self.auth_required:
                return error("auth_required", "Authentication required. Send auth <password> first.")
            if method in self.hang:
                return None
            time.sleep(self.slow.get(method, 0))
            self._lapse()
            if method in self.errors:
                return error(*self.errors[method])
            handler = getattr(self, "_" + method.replace(".", "_"), None)
            if handler is None:
                return error("method_not_found", "Unknown method")
            return handler(params)

    def _lapse(self):
        for key, renewed in list(self.renewed.items()):
            if time.monotonic() - renewed > self.lease:
                surface, client = key
                self.viewports.get(surface, {}).pop(client, None)
                del self.renewed[key]
                if self.lapse_restores and not self.viewports.get(surface):
                    self.panes[surface] = None

    def pane_size(self, surface=ONE):
        """The size the Mac pane is held to; None once it is the Mac's own again."""
        with self.lock:
            return self.panes.get(surface)

    def shown_size(self, surface=ONE):
        """The grid cmux draws: a ranked phone's own size, else the smallest viewer's."""
        with self.lock:
            size, split = self.panes.get(surface), self.mac_split.get(surface)
            if split is None:
                return size or (80, 24)
            for ranked in self.policies.get(surface, {}).get("priority", []):
                held = self.viewports.get(surface, {}).get(ranked[len("mobile:"):])
                if held:
                    return held
            return (min(size[0], split[0]), min(size[1], split[1])) if size else split

    def _terminal_size_policy_set(self, params):
        self.policies[params["surface_id"]] = params["policy"]
        return ok({})

    def _terminal_size_counts_set(self, params):
        return ok({})

    def _surface(self, params):
        surface = params.get("surface_id")
        if surface is None:
            raise AssertionError("a request without surface_id would reach the focused pane")
        return surface if surface in self.screens else None

    def _mobile_workspace_list(self, params):
        return ok({"workspaces": copy.deepcopy(self.workspaces), "groups": []})

    def _system_tree(self, params):
        if params != {"all_windows": True}:
            return error("invalid_params", "expected every window")
        nodes = []
        for entry in self.workspaces:
            surfaces = [{"id": s["surface_id"], "tty": self.ttys.get(s["surface_id"])} for s in entry["surfaces"]]
            docks = [{"id": BROWSER, "dock_scope": scope} for scope in self.docks if entry is self.workspaces[0]]
            nodes.append({"id": entry["id"], "panes": [{"surfaces": surfaces}, {"surfaces": docks}]})
        return ok({"windows": [{"workspaces": nodes}]})

    def _mobile_terminal_replay(self, params):
        surface = self._surface(params)
        if surface is None:
            return error("not_found", "Terminal surface not found")
        if "viewport_columns" in params:
            # The control socket gates no replay; it only refuses to apply the size.
            if (surface, params["client_id"]) in self.revoked:
                return error("viewport_transition", "Terminal viewport is still resizing")
            reports = self.viewports.setdefault(surface, {})
            new = params["client_id"] not in reports
            reports[params["client_id"]] = (params["viewport_columns"], params["viewport_rows"])
            self.renewed[(surface, params["client_id"])] = time.monotonic()
            self.panes[surface] = (
                min(size[0] for size in reports.values()), min(size[1] for size in reports.values()))
            self.sized.append((surface, self.panes[surface]))
            if new and self.refuse_first_lease:
                return error("viewport_transition", "Terminal viewport is still resizing")
        if self.resizing and "viewport_columns" in params:
            return error("viewport_transition", "Terminal viewport is still resizing")
        result = {"surface_id": surface, "workspace_id": WORKSPACE, "seq": 0}
        if surface in self.without_grid:
            return ok(result)
        self.revision += 1
        text = self.screens[surface]
        columns, rows = self.shown_size(surface)
        result["render_grid"] = {
            "format": "cmux.render-grid.v1", "surface_id": surface, "columns": columns, "rows": rows,
            "render_revision": self.revision, "terminal_theme_revision": 1000 + self.revision,
            "modes": list(self.modes), "active_screen": self.active_screen,
            "state_seq": self.revision, "render_epoch": "epoch",
            "row_spans": [{"row": 0, "column": 0, "style_id": 0, "text": text}],
        }
        if self.history:
            count = min(len(self.history), params["max_scrollback_rows"])
            result["render_grid"].update(
                history_rows=len(self.history), scrollback_rows=count, row_space_revision=1,
                scrollback_spans=[{"row": row, "column": 0, "text": line, "style_id": 0}
                                  for row, line in enumerate(self.history[len(self.history) - count:])])
        if not self.ignores_anchor:
            result["render_grid"]["anchor"] = params.get("anchor", "viewport")
        if self.viewports.get(surface):
            result["size_state"] = {"participants": [
                {"id": "mobile:" + client, "viewport": {"cols": size[0], "rows": size[1]}}
                for client, size in self.viewports[surface].items()
            ]}
            if surface in self.policies:
                result["size_state"]["policy"] = self.policies[surface]
        return ok(result)

    def _mobile_terminal_viewport(self, params):
        surface = self._surface(params)
        if surface is None:
            return error("not_found", "Terminal surface not found")
        if (surface, params["client_id"]) in self.revoked:
            if self.screen_after_refusal:
                self.screens[surface] = self.screen_after_refusal
            return error("detached", "This device was disconnected from the terminal.")
        if params.get("clear"):
            reports = self.viewports.get(surface, {})
            if reports.pop(params["client_id"], None) is not None:
                self.renewed.pop((surface, params["client_id"]), None)
                self.panes[surface] = (
                    (min(s[0] for s in reports.values()), min(s[1] for s in reports.values())) if reports else None)
        elif "viewport_columns" in params:
            raise AssertionError("a sticky viewport report outlives a dead loop")
        return ok({"surface_id": surface})

    def _mobile_terminal_input(self, params):
        if self._surface(params) is None:
            return error("not_found", "Terminal surface not found")
        return ok({"surface_id": params["surface_id"], "queued": params["surface_id"] in self.cold})

    def _mobile_terminal_paste(self, params):
        if self._surface(params) is None:
            return error("not_found", "Terminal surface not found")
        delivery = "queued" if params["surface_id"] in self.cold else "delivered"
        return ok({"surface_id": params["surface_id"], "delivery": delivery, "submitted": False})

    _surface_send_key = _mobile_terminal_input

    def _mobile_terminal_mouse(self, params):
        if self._surface(params) is None:
            return error("not_found", "Terminal surface not found")
        return ok({"surface_id": params["surface_id"], "queued": params["surface_id"] in self.cold})

    def _mobile_terminal_scroll(self, params):
        if self._surface(params) is None:
            return error("not_found", "Terminal surface not found")
        return ok({"surface_id": params["surface_id"], "queued": params["surface_id"] in self.cold})

    def _surface_create(self, params):
        if self.unnamed:
            return ok({})
        self.screens[NEW] = ""
        self.workspaces[0]["terminals"].append(terminal(NEW, "new"))
        return ok({"workspace_id": params.get("workspace_id", WORKSPACE), "surface_id": NEW})

    def _workspace_create(self, params):
        if self.unnamed:
            return ok({})
        ws_id = "DDDDDDDD-DDDD-4DDD-8DDD-DDDDDDDDDDDD"
        self.screens[NEW] = ""
        ws = workspace(ws_id, [terminal(NEW, params.get("title") or "new")])
        ws["title"] = params.get("title") or "ws"
        ws["current_directory"] = params.get("cwd") or "/tmp"
        self.workspaces.append(ws)
        return ok({"workspace_id": ws_id, "surface_id": NEW})

    def _events_stream(self, params):
        return {"type": "ack", "protocol": "cmux.events", "boot_id": self.boot, "replay_count": 0}

    def _surface_close(self, params):
        surface = self._surface(params)
        if surface is None:
            return error("not_found", "Surface not found")
        if any([s["surface_id"] for s in entry["surfaces"]] == [surface] for entry in self.workspaces):
            return error("invalid_state", "Cannot close the last surface")
        self.close_surface(surface)
        return ok({"surface_id": surface})

    def _workspace_close(self, params):
        self.workspaces = [entry for entry in self.workspaces if entry["id"] != params["workspace_id"]]
        return ok({"workspace_id": params["workspace_id"]})


def mode(code, on=True, ansi=False):
    return {"code": code, "ansi": ansi, "on": on}


def ok(result):
    return {"ok": True, "result": result}


def error(code, message):
    return {"ok": False, "error": {"code": code, "message": message}}


class Loop:
    """One running host loop and the fake sockets it may connect to, in order."""

    def __init__(
            self, test, fake=None, plan=("up",), timing=None, mode="loop", client=None, options=None, environment="",
            process_table=PROCESSES):
        self.fake = fake or FakeCmux()
        self.client = client or uuid.uuid4().hex
        self.attachments: dict = {}
        options = dict(
            {"state_dir": self.fake.state.name, "helper_dir": self.fake.helper.name, "first_generation": 0},
            **(options or {}))
        steps, inherited = [], []
        for step in plan:
            if step != "up":
                steps.append(step)
                continue
            ours, theirs = socket.socketpair()
            self.fake.serve(ours)
            inherited.append(theirs)
            steps.append(theirs.fileno())
        self.directory = tempfile.TemporaryDirectory()
        source = Path(self.directory.name) / "program.py"
        source.write_text(program(), encoding="utf-8")
        self.table = Path(self.directory.name) / "program.py.ps"
        self.table.write_text(process_table, encoding="utf-8")
        self.environment = Path(self.directory.name) / "program.py.env"
        self.environment.write_text(environment, encoding="utf-8")
        merged = dict(TIMING, **(timing or {}))
        self.process = subprocess.Popen(
            [SYSTEM_PYTHON, "-I", "-u", "-c", BOOTSTRAP, str(source), json.dumps(steps),
             json.dumps(merged), json.dumps(options), mode, self.client],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            pass_fds=[s.fileno() for s in inherited],
        )
        for theirs in inherited:
            theirs.close()
        self.events: queue.Queue = queue.Queue()
        self.seen: list = []
        self.stderr: list = []
        self.reading = threading.Event()
        self.reading.set()
        # How much of the output is read at a time, and the rest after each.
        self.pace = (65536, 0.0)
        self.threads = [
            threading.Thread(target=self._read_stdout, daemon=True),
            threading.Thread(target=self._read_stderr, daemon=True),
        ]
        for thread in self.threads:
            thread.start()
        if not self.fake.discarded:
            self.fake.discarded = True
            test.addCleanup(self.fake.discard)
        test.addCleanup(self.stop)

    def _read_stdout(self):
        buffer = bytearray()
        while True:
            self.reading.wait()
            size, rest = self.pace
            try:
                data = self.process.stdout.read1(size)
            except (OSError, ValueError):
                return
            if not data:
                return
            buffer += data
            while b"\n" in data and b"\n" in buffer:
                line, _, remainder = bytes(buffer).partition(b"\n")
                buffer = bytearray(remainder)
                event = json.loads(line)
                self.seen.append(event)
                self.events.put(event)
            time.sleep(rest)

    def _read_stderr(self):
        for line in self.process.stderr:
            self.stderr.append(line.decode(errors="replace"))

    def send(self, **command):
        # A viewport here is the user's take unless a test says it is a resize.
        if command.get("cmd") == "viewport":
            command.setdefault("take", True)
        if command.get("cmd") != "ping":
            command.setdefault("deadline", host_now() + 30)
        surface = command.get("surface_id")
        if command.get("cmd") in ATTACHED or (command.get("cmd") == "close" and surface):
            command.setdefault("attachment", self.attachments.get(surface, NOBODY))
        self.process.stdin.write(json.dumps(command, ensure_ascii=False).encode() + b"\n")
        self.process.stdin.flush()

    def participant(self, surface=ONE):
        return "kevin-%s-%s" % (self.client, self.attachments[surface])

    def size_held(self, surface=ONE):
        return self.fake.viewports.get(surface, {}).get(self.participant(surface))

    def expect(self, kind, timeout=3.0, **fields):
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise AssertionError(f"no {kind} {fields}; saw {self.seen[-12:]} {''.join(self.stderr[-30:])}")
            try:
                event = self.events.get(timeout=remaining)
            except queue.Empty:
                continue
            if event["t"] == kind and all(event.get(k) == v for k, v in fields.items()):
                return event

    def result(self, identifier, timeout=3.0):
        return self.expect("result", timeout=timeout, id=identifier)

    def none(self, kind, duration=0.3, **fields):
        deadline = time.monotonic() + duration
        while time.monotonic() < deadline:
            try:
                event = self.events.get(timeout=max(0.0, deadline - time.monotonic()))
            except queue.Empty:
                break
            if event["t"] == kind and all(event.get(k) == v for k, v in fields.items()):
                raise AssertionError(f"unexpected {event}")

    def attach(self, surface=ONE, identifier=1, gen=1):
        self.send(id=identifier, gen=gen, cmd="attach", surface_id=surface)
        reply = self.result(identifier)
        self.assert_ok(reply)
        self.attachments[surface] = reply["attachment"]
        self.attach_reply = reply
        return reply["attachment"]

    def assert_ok(self, event):
        if not event["ok"]:
            raise AssertionError(event)

    def wait_exit(self, timeout=3.0):
        return self.process.wait(timeout=timeout)

    def connects(self) -> list:
        return [float(line.split()[1]) for line in self.stderr if line.startswith("connect ")]

    def stop(self):
        self.reading.set()
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        self.threads[0].join(timeout=2)
        for stream in (self.process.stdin, self.process.stdout, self.process.stderr):
            try:
                stream.close()
            except OSError:
                pass
        for thread in self.threads:
            thread.join(timeout=2)
        self.directory.cleanup()


def record(fake, participant, surface=ONE):
    """The note a loop keeps on its Host of a size it set."""
    path = Path(fake.state.name, "sized-%s-%s" % (surface, participant))
    path.write_text("")
    return path


def until(predicate, timeout=3.0, what="condition"):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if predicate():
            return
        time.sleep(0.01)
    raise AssertionError(f"{what} never became true")


class InventoryTests(unittest.TestCase):
    def test_lists_terminals_once_then_only_on_change(self):
        loop = Loop(self)
        loop.expect("connected", gen=1)
        inventory = loop.expect("inventory")
        ids = [t["id"] for w in inventory["workspaces"] for t in w["terminals"]]
        self.assertEqual(ids, [ONE, TWO])
        self.assertNotIn(BROWSER, json.dumps(inventory))
        loop.none("inventory")
        with loop.fake.lock:
            loop.fake.workspaces[0]["terminals"][0]["agent_state"] = "Running"
        changed = loop.expect("inventory")
        self.assertEqual(changed["workspaces"][0]["terminals"][0]["agent_state"], "Running")

    def test_known_ttys_are_reused_until_a_refresh_requests_fresh_inventory(self):
        fake = FakeCmux()
        fake.ttys[TWO] = "ttys002"
        loop = Loop(self, fake=fake, timing={"tree": 30.0, "processes": 30.0})
        loop.expect("inventory")
        until(lambda: sum(name == "mobile.workspace.list" for name, _ in fake.calls) >= 4,
              what="several inventory passes")
        self.assertEqual(sum(name == "system.tree" for name, _ in fake.calls), 1)
        loop.table.write_text("17 17 17 ttys002 Wed Jan 01 00:00:00 2020 editor\n")
        loop.send(cmd="refresh", id="fresh", gen=1)
        updated = loop.expect("inventory")
        self.assertFalse(updated.get("delta", False))
        self.assertEqual(updated["workspaces"][0]["terminals"][1]["foreground_pid"], 17)
        self.assertTrue(loop.expect("result", id="fresh")["ok"])

    def test_cwd_change_bypasses_cached_git_metadata_and_negative_entries_expire(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            first, second = root / "first", root / "second"
            first.mkdir()
            second.mkdir()
            fake = FakeCmux()
            terminal = fake.workspaces[0]["terminals"][0]
            terminal["current_directory"] = str(first)
            loop = Loop(self, fake=fake, timing={"git_cache": 0.4})
            initial = loop.expect("inventory")["workspaces"][0]["terminals"][0]
            self.assertNotIn("repo_name", initial)
            (first / ".git").mkdir()
            refreshed = loop.expect("inventory")["workspaces"][0]["terminals"][0]
            self.assertEqual(refreshed["repo_root"], str(first))
            (second / ".git").mkdir()
            with fake.lock:
                terminal["current_directory"] = str(second)
            moved = loop.expect("inventory")["workspaces"][0]["terminals"][0]
            self.assertEqual(moved["repo_root"], str(second))

    def test_inventory_keys_match_the_shared_vector(self):
        expected = next(e["line"] for e in VECTORS["events"] if e["name"] == "inventory")
        loop = Loop(self)
        inventory = loop.expect("inventory")
        self.assertIs(inventory.pop("attach_viewport"), True)
        self.assertEqual(set(inventory), set(expected))
        self.assertEqual(set(inventory["workspaces"][0]), set(expected["workspaces"][0]))
        terminal = dict(inventory["workspaces"][0]["terminals"][0])
        if "output_at_ms" in terminal:
            self.assertIsInstance(terminal.pop("output_at_ms"), int)
        self.assertEqual(
            set(terminal),
            set(expected["workspaces"][0]["terminals"][0]))

    def test_every_replay_reads_the_live_screen_wherever_the_mac_has_scrolled(self):
        loop = Loop(self, plan=("up", "up"), timing={"fresh": 0.0})
        loop.expect("inventory")
        loop.attach()
        loop.send(id=2, gen=1, cmd="viewport", surface_id=ONE, columns=50, rows=30)
        loop.assert_ok(loop.result(2))
        until(lambda: loop.size_held() == (50, 30), what="size")
        loop.send(id=3, gen=1, cmd="scroll", surface_id=ONE, lines=1, column=0, row=0)
        loop.assert_ok(loop.result(3))
        time.sleep(0.1)
        loop.send(id=4, gen=1, cmd="detach", surface_id=ONE)
        loop.assert_ok(loop.result(4))
        loop.send(id=5, gen=1, cmd="create_terminal", argv=["claude"])
        loop.assert_ok(loop.result(5))
        replays = loop.fake.called("mobile.terminal.replay")
        self.assertGreater(len(replays), 5)
        self.assertEqual(
            {(p.get("anchor"), p.get("max_scrollback_rows")) for p in replays}, {("screen", 0), ("screen", 2000), ("screen", 240)})

    def test_a_screen_says_which_rows_it_holds(self):
        for old, anchor in ((False, "screen"), (True, "viewport")):
            fake = FakeCmux()
            fake.ignores_anchor = old
            loop = Loop(self, fake=fake)
            loop.expect("inventory")
            loop.attach()
            self.assertEqual(loop.expect("grid")["grid"]["anchor"], anchor)

    def test_says_it_is_alive_while_nothing_changes(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.expect("alive")

    def test_a_pane_that_never_stops_repainting_still_carries_the_host_clock(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.attach()
        loop.expect("grid")
        before = len(loop.seen)
        for number in range(60):
            loop.fake.screens[ONE] = "frame %d" % number
            time.sleep(0.02)
        painted = [e["t"] for e in loop.seen[before:]]
        self.assertGreater(painted.count("grid"), 20)
        self.assertGreaterEqual(painted.count("alive"), 3)

    def test_inventory_resolves_git_repo_subfolder_worktree_and_nongit(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo = root / "widget-api"
            sub = repo / "Sources" / "Server"
            wt_dir = root / "widget-api-wt"
            wt_sub = wt_dir / "Sources"
            plain = root / "scratch-notes"
            for path in (sub, wt_sub, plain, repo / ".git" / "worktrees" / "wt1"):
                path.mkdir(parents=True)
            (repo / ".git" / "worktrees" / "wt1" / "commondir").write_text("../..\n")
            (wt_dir / ".git").write_text(f"gitdir: {repo / '.git' / 'worktrees' / 'wt1'}\n")

            fake = FakeCmux()
            t_repo_root = dict(fake.workspaces[0]["terminals"][0], id=ONE, current_directory=str(repo))
            t_repo_sub = dict(fake.workspaces[0]["terminals"][1], id=TWO, current_directory=str(sub))
            t_wt = dict(fake.workspaces[0]["terminals"][0], id=NEW, current_directory=str(wt_sub))
            t_plain = dict(fake.workspaces[0]["terminals"][1], id="55555555-5555-4555-8555-555555555555",
                           current_directory=str(plain))
            fake.workspaces[0]["terminals"] = [t_repo_root, t_repo_sub, t_wt, t_plain]

            loop = Loop(self, fake=fake)
            inventory = loop.expect("inventory")
            by_id = {t["id"]: t for t in inventory["workspaces"][0]["terminals"]}

            self.assertEqual(by_id[ONE]["repo_name"], "widget-api")
            self.assertEqual(by_id[ONE]["repo_root"], str(repo))
            self.assertEqual(by_id[ONE]["checkout_path"], str(repo))
            self.assertFalse(by_id[ONE]["is_linked_worktree"])

            self.assertEqual(by_id[TWO]["repo_name"], "widget-api")
            self.assertEqual(by_id[TWO]["repo_root"], str(repo))
            self.assertEqual(by_id[TWO]["checkout_path"], str(repo))
            self.assertFalse(by_id[TWO]["is_linked_worktree"])

            self.assertEqual(by_id[NEW]["repo_name"], "widget-api")
            self.assertEqual(by_id[NEW]["repo_root"], str(repo))
            self.assertEqual(by_id[NEW]["checkout_path"], str(wt_dir))
            self.assertTrue(by_id[NEW]["is_linked_worktree"])

            nongit = by_id["55555555-5555-4555-8555-555555555555"]
            for key in ("repo_name", "repo_root", "checkout_path", "is_linked_worktree"):
                self.assertNotIn(key, nongit)


class ForegroundTests(unittest.TestCase):
    def foreground(self, event, surface=ONE):
        found = next(t for w in event["workspaces"] for t in w["terminals"] if t["id"] == surface)
        return found["tty"], found["foreground_pid"], found["foreground_executable"]

    def test_a_terminal_names_its_tty_and_foreground_process(self):
        loop = Loop(self)
        inventory = loop.expect("inventory")
        self.assertEqual(self.foreground(inventory), ("ttys001", 200, "/opt/homebrew/bin/claude"))
        self.assertEqual(self.foreground(inventory, TWO), (None, None, None))

    def test_a_new_foreground_process_is_a_new_inventory(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.table.write_text("100 100 100 ttys001 Wed Jan 01 00:00:00 2020 -zsh\n", encoding="utf-8")
        self.assertEqual(self.foreground(loop.expect("inventory")), ("ttys001", 100, "-zsh"))

    def test_a_group_without_its_leader_is_named_by_a_member(self):
        fake = FakeCmux()
        loop = Loop(self, fake=fake)
        loop.expect("inventory")
        loop.table.write_text("205 200 200 ttys001 Wed Jan 01 00:00:00 2020 node\n201 200 200 ttys001 Wed Jan 01 00:00:00 2020 tee\n", encoding="utf-8")
        self.assertEqual(self.foreground(loop.expect("inventory")), ("ttys001", 201, "tee"))

    def test_a_child_numbered_below_the_agent_after_pids_wrap_is_not_the_foreground(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.table.write_text(
            "500 500 500 ttys001 Wed Jan 01 09:00:00 2020 /usr/bin/login\n"
            "501 500 500 ttys001 Wed Jan 01 09:00:00 2020 claude\n"
            "120 500 500 ttys001 Wed Jan 01 10:30:00 2020 caffeinate\n", encoding="utf-8")
        self.assertEqual(self.foreground(loop.expect("inventory")), ("ttys001", 501, "claude"))

    def test_start_times_order_by_date_not_by_their_text(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.table.write_text(
            "500 500 500 ttys001 Wed Dec 31 23:59:00 2025 /usr/bin/login\n"
            "501 500 500 ttys001 Wed Dec 31 23:59:00 2025 claude\n"
            "120 500 500 ttys001 Thu Jan  1 00:01:00 2026 caffeinate\n", encoding="utf-8")
        self.assertEqual(self.foreground(loop.expect("inventory")), ("ttys001", 501, "claude"))

    def test_a_start_that_does_not_read_as_a_date_ranks_last(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.table.write_text(
            "120 500 500 ttys001 - - - - - caffeinate\n"
            "501 500 500 ttys001 Wed Jan 01 09:00:00 2020 claude\n", encoding="utf-8")
        self.assertEqual(self.foreground(loop.expect("inventory")), ("ttys001", 501, "claude"))

    def test_a_host_that_hides_its_processes_still_lists_terminals(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.table.write_text("refused", encoding="utf-8")
        self.assertEqual(self.foreground(loop.expect("inventory")), ("ttys001", None, None))

    def test_a_cmux_without_the_tree_still_lists_terminals(self):
        fake = FakeCmux()
        fake.errors["system.tree"] = ("method_not_found", "Unknown method")
        loop = Loop(self, fake=fake)
        self.assertEqual(self.foreground(loop.expect("inventory")), (None, None, None))


class PollingTests(unittest.TestCase):
    def test_attach_claims_the_viewport_before_the_first_paint_then_backfills(self):
        fake = FakeCmux()
        fake.history = ["history %d" % i for i in range(2100)]
        loop = Loop(self, fake=fake)
        loop.expect("inventory")
        loop.send(id=1, gen=1, cmd="attach", surface_id=ONE, columns=44, rows=18, take=True)
        self.assertIs(loop.result(1)["viewport_applied"], True)
        first = loop.expect("grid")["grid"]
        self.assertEqual((first["columns"], first["rows"], first["scrollback_rows"]), (44, 18, 0))
        self.assertEqual(first["max_scrollback_rows"], 0)
        self.assertEqual(first["row_spans"][0]["text"], "first")
        backfill = loop.expect("grid")["grid"]
        self.assertEqual((backfill["scrollback_rows"], backfill["max_scrollback_rows"]), (2000, 2000))
        self.assertEqual(backfill["scrollback_spans"][0]["text"], "history 100")
        self.assertEqual(backfill["scrollback_spans"][-1]["text"], "history 2099")
        requests = fake.called("mobile.terminal.replay")
        self.assertEqual((requests[0]["viewport_columns"], requests[0]["viewport_rows"]), (44, 18))
        self.assertEqual(requests[0]["max_scrollback_rows"], 0)

    def test_polls_only_the_attached_surface(self):
        fake = FakeCmux()
        many = ["%08d-1111-4111-8111-111111111111" % n for n in range(22)]
        fake.workspaces = [workspace(WORKSPACE, [terminal(s, s) for s in many])]
        fake.screens = {s: s for s in many}
        loop = Loop(self, fake=fake)
        loop.expect("inventory")
        time.sleep(0.2)
        self.assertEqual(fake.called("mobile.terminal.replay"), [])
        loop.attach(many[7])
        loop.expect("grid", surface_id=many[7])
        time.sleep(0.2)
        self.assertEqual({p["surface_id"] for p in fake.called("mobile.terminal.replay")}, {many[7]})

    def test_full_history_buffer_sends_changed_lines_with_the_same_counts(self):
        fake = FakeCmux()
        fake.history = ["first", "second"]
        loop = Loop(self, fake=fake)
        loop.expect("inventory")
        loop.attach()
        loop.expect("grid")
        self.assertEqual(loop.expect("grid")["grid"]["scrollback_spans"][0]["text"], "first")
        with fake.lock:
            fake.history = ["second", "third"]
        changed = loop.expect("grid")["grid"]
        self.assertEqual([span["text"] for span in changed["scrollback_spans"]], ["second", "third"])

    def test_emits_a_grid_only_when_its_content_differs(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.attach()
        first = loop.expect("grid", surface_id=ONE)
        self.assertEqual(first["grid"]["row_spans"][0]["text"], "first")
        before = len(loop.fake.called("mobile.terminal.replay"))
        loop.none("grid")
        self.assertGreater(len(loop.fake.called("mobile.terminal.replay")), before + 2)
        loop.fake.screens[ONE] = "changed"
        self.assertEqual(loop.expect("grid")["grid"]["row_spans"][0]["text"], "changed")

    def test_a_reply_without_a_grid_keeps_the_last_paint_and_retries(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.fake.without_grid.add(ONE)
        loop.attach()
        loop.none("grid")
        loop.fake.without_grid.clear()
        loop.expect("grid", surface_id=ONE)
        loop.fake.without_grid.add(ONE)
        loop.none("grid")
        loop.fake.without_grid.clear()
        loop.none("grid")

    def test_a_resize_in_progress_is_retried(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.fake.errors["mobile.terminal.replay"] = ("viewport_transition", "still resizing")
        loop.attach()
        loop.none("grid")
        loop.none("detached", duration=0.1)
        loop.fake.errors.clear()
        loop.expect("grid", surface_id=ONE)

    def test_a_second_attach_repaints_in_full(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.attach()
        loop.expect("grid")
        loop.attach(identifier=2)
        loop.expect("grid", surface_id=ONE)

    def test_a_reader_that_stops_draining_gets_the_latest_grid_not_every_grid(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.attach()
        loop.expect("grid")
        loop.reading.clear()
        for number in range(120):
            loop.fake.screens[ONE] = "%d " % number + "x" * 20000
            time.sleep(0.01)
        loop.fake.screens[ONE] = "last"
        time.sleep(0.2)
        loop.reading.set()
        until(lambda: any(
            e["t"] == "grid" and e["grid"]["row_spans"][0]["text"] == "last" for e in loop.seen), what="last grid")
        self.assertLess(sum(e["t"] == "grid" for e in loop.seen), 30)


class ClosedPaneTests(unittest.TestCase):
    def test_a_closed_pane_ends_the_attach_and_receives_no_input(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.attach()
        loop.expect("grid")
        loop.fake.close_surface(ONE)
        loop.expect("detached", surface_id=ONE, reason="closed")
        loop.send(id=2, gen=1, cmd="input", surface_id=ONE, text="rm -rf\r")
        refused = loop.result(2)
        self.assertEqual(refused["error"]["code"], "not_attached")
        loop.send(id=3, gen=1, cmd="key", surface_id=ONE, key="enter")
        self.assertEqual(loop.result(3)["error"]["code"], "not_attached")
        self.assertEqual(loop.fake.called("mobile.terminal.input"), [])
        self.assertEqual(loop.fake.called("surface.send_key"), [])

    def test_input_that_finds_the_pane_gone_ends_the_attach(self):
        fake = FakeCmux()
        fake.history = ["scrollback"]
        loop = Loop(self, fake=fake, timing={"poll": 30, "list": 30})
        loop.expect("connected")
        loop.attach()
        # Let both opening replays finish so input discovers the missing pane.
        loop.expect("grid", seq=2)
        loop.fake.close_surface(ONE)
        loop.send(id=2, gen=1, cmd="input", surface_id=ONE, text="a")
        loop.expect("detached", surface_id=ONE, reason="closed")
        self.assertEqual(loop.result(2)["error"]["code"], "not_found")
        loop.send(id=3, gen=1, cmd="input", surface_id=ONE, text="b")
        self.assertEqual(loop.result(3)["error"]["code"], "not_attached")
        self.assertEqual(loop.fake.called("mobile.terminal.input"), [])


class ConnectionTests(unittest.TestCase):
    def test_a_missing_socket_reads_as_not_running_without_a_busy_loop(self):
        loop = Loop(self, plan=())
        loop.expect("unavailable", reason="not_running")
        time.sleep(1.0)
        self.assertIsNone(loop.process.poll())
        self.assertLessEqual(len(loop.connects()), 9)
        loop.none("unavailable")

    def test_cmux_starting_later_is_picked_up(self):
        loop = Loop(self, plan=("missing", "missing", "up"))
        loop.expect("unavailable", reason="not_running")
        loop.expect("connected", gen=1)
        loop.expect("inventory")

    def test_a_refusing_socket_mode_is_reported_and_never_changed(self):
        fake = FakeCmux()
        fake.refusal = REFUSAL
        loop = Loop(self, fake=fake, plan=("up", "up", "up"))
        refused = loop.expect("unavailable", reason="refused")
        self.assertEqual(refused["detail"], REFUSAL)
        time.sleep(0.5)
        self.assertEqual(fake.calls, [])
        self.assertIsNone(loop.process.poll())

    def test_password_mode_is_reported(self):
        fake = FakeCmux()
        fake.auth_required = True
        loop = Loop(self, fake=fake)
        loop.expect("unavailable", reason="auth_required")
        self.assertEqual({name for name, _ in fake.calls}, {"mobile.workspace.list"})

    def test_a_socket_that_refuses_this_user_does_not_read_as_a_stopped_cmux(self):
        for step, detail in (("denied", "Permission denied"), ("unnamed", "path too long")):
            event = Loop(self, plan=(step,)).expect("unavailable")
            self.assertEqual(event["reason"], "socket_error", event)
            self.assertIn(detail, event["detail"])

    def test_the_connection_to_cmux_is_closed_on_the_way_out(self):
        for mode in ("loop", "probe"):
            loop = Loop(self, mode=mode)
            loop.expect("inventory" if mode == "loop" else "connected")
            loop.process.stdin.close()
            self.assertEqual(loop.wait_exit(), 0)
            until(lambda: "left open 0\n" in loop.stderr, what="%s closed" % mode)

    def test_an_attach_that_loses_cmux_while_releasing_the_old_one_attaches_nothing(self):
        loop = Loop(self, plan=("up", "up"), timing={"poll": 30, "list": 30, "renew": 30})
        loop.expect("inventory")
        loop.attach()
        loop.send(id=2, gen=1, cmd="viewport", surface_id=ONE, columns=50, rows=30)
        loop.assert_ok(loop.result(2))
        until(lambda: loop.size_held() == (50, 30), what="size")
        loop.fake.cut = {"mobile.terminal.viewport"}
        loop.send(id=3, gen=1, cmd="attach", surface_id=ONE, reopen=True)
        reply = loop.result(3)
        loop.fake.cut = set()
        self.assertEqual(reply.get("error", {}).get("code"), "disconnected", reply)

    def test_an_attach_that_loses_cmux_over_an_earlier_execs_size_attaches_nothing(self):
        fake = FakeCmux()
        loop = Loop(self, fake=fake, plan=("up", "up"), timing={"list": 30})
        loop.expect("inventory")
        left = "kevin-%s-%s" % (loop.client, "a" * 32)
        fake.viewports[ONE] = {left: (50, 30)}
        record(fake, left)
        fake.cut = {"mobile.terminal.replay"}
        loop.send(id=2, gen=1, cmd="attach", surface_id=ONE)
        reply = loop.result(2)
        fake.cut = set()
        self.assertEqual(reply.get("error", {}).get("code"), "disconnected", reply)

    def test_input_while_disconnected_is_refused_and_never_replayed(self):
        loop = Loop(self, plan=("missing", "missing", "missing", "up"), timing={"backoff": [0.25]})
        loop.expect("unavailable", reason="not_running")
        loop.send(id=1, gen=1, cmd="input", surface_id=ONE, text="queued?\r")
        self.assertEqual(loop.result(1, timeout=0.2)["error"]["code"], "disconnected")
        loop.expect("connected", gen=1)
        loop.expect("inventory")
        time.sleep(0.2)
        self.assertEqual(loop.fake.called("mobile.terminal.input"), [])

    def test_a_cmux_restart_drops_every_attachment(self):
        loop = Loop(self, plan=("up", "up"))
        loop.expect("connected", gen=1)
        loop.attach()
        loop.expect("grid")
        loop.fake.connections[0].shutdown(socket.SHUT_RDWR)
        loop.expect("detached", surface_id=ONE, reason="disconnected")
        loop.expect("connected", gen=2)
        loop.expect("inventory", gen=2)
        replays = len(loop.fake.called("mobile.terminal.replay"))
        loop.send(id=2, gen=1, cmd="input", surface_id=ONE, text="old\r")
        self.assertEqual(loop.result(2)["error"]["code"], "stale")
        loop.send(id=3, gen=2, cmd="input", surface_id=ONE, text="unattached\r")
        self.assertEqual(loop.result(3)["error"]["code"], "not_attached")
        time.sleep(0.2)
        self.assertEqual(len(loop.fake.called("mobile.terminal.replay")), replays)
        self.assertEqual(loop.fake.called("mobile.terminal.input"), [])
        loop.attach(identifier=4, gen=2)
        loop.expect("grid", gen=2, surface_id=ONE)

    def test_input_with_no_answer_is_never_sent_again(self):
        loop = Loop(self, plan=("up", "up"))
        loop.expect("connected", gen=1)
        loop.attach()
        loop.fake.hang.add("mobile.terminal.input")
        loop.send(id=2, gen=1, cmd="input", surface_id=ONE, text="once\r")
        self.assertEqual(loop.result(2)["error"]["code"], "unknown_delivery")
        loop.expect("connected", gen=2)
        time.sleep(0.3)
        self.assertEqual(len(loop.fake.called("mobile.terminal.input")), 1)


class InputTests(unittest.TestCase):
    def setUp(self):
        self.loop = Loop(self)
        self.loop.expect("inventory")
        self.loop.attach()
        self.fake = self.loop.fake

    def test_text_reaches_the_surface_by_uuid_alone_unchanged(self):
        text = next(c["line"] for c in VECTORS["commands"] if c["name"] == "input")["text"]
        self.loop.send(id=2, gen=1, cmd="input", surface_id=ONE, text=text)
        self.loop.assert_ok(self.loop.result(2))
        self.assertEqual(
            self.fake.called("mobile.terminal.input"),
            [{"surface_id": ONE, "client_id": self.loop.participant(), "text": text}])

    def test_a_moved_surface_still_receives_input(self):
        with self.fake.lock:
            moved = self.fake.workspaces[0]["terminals"].pop(0)
            self.fake.workspaces.append(workspace(OTHER_WORKSPACE, [moved]))
        self.loop.expect("inventory")
        self.loop.none("detached", duration=0.1)
        self.loop.send(id=2, gen=1, cmd="input", surface_id=ONE, text="a")
        self.loop.assert_ok(self.loop.result(2))
        self.assertNotIn("workspace_id", self.fake.called("mobile.terminal.input")[0])

    def test_anything_but_a_uuid_is_refused(self):
        for number, surface in enumerate(["surface:3", "1", "", None], start=10):
            self.loop.send(id=number, gen=1, cmd="input", surface_id=surface, text="a")
            self.assertEqual(self.loop.result(number)["error"]["code"], "invalid")
        self.loop.send(id=20, gen=1, cmd="close", surface_id="surface:3")
        self.assertEqual(self.loop.result(20)["error"]["code"], "invalid")
        self.assertEqual(self.fake.called("mobile.terminal.input"), [])
        self.assertEqual(self.fake.called("surface.close"), [])

    def test_paste_is_bracketed_by_cmux_and_not_submitted(self):
        self.loop.send(id=2, gen=1, cmd="input", surface_id=ONE, text="one\ntwo", paste=True)
        self.loop.assert_ok(self.loop.result(2))
        self.assertEqual(
            self.fake.called("mobile.terminal.paste"),
            [{"surface_id": ONE, "client_id": self.loop.participant(), "text": "one\ntwo", "submit_key": "none"}])
        self.assertEqual(self.fake.called("mobile.terminal.input"), [])

    def test_the_attach_reply_names_the_typed_fence(self):
        self.assertEqual(self.loop.attach_reply["features"], ["typed_fence"])

    def test_every_typed_reply_carries_the_screens_out_when_it_was_sent(self):
        loop = Loop(self, timing={"poll": 30, "list": 30, "renew": 30})
        loop.expect("inventory")
        loop.attach()
        shown = loop.expect("grid")
        commands = [
            ("input", {"text": "a"}), ("input", {"text": "one\ntwo", "paste": True}),
            ("key", {"key": "backspace"}), ("key", {"key": "ctrl-m"}),
        ]
        for number, (name, fields) in enumerate(commands, start=2):
            loop.send(id=number, gen=1, cmd=name, surface_id=ONE, **fields)
            reply = loop.result(number)
            loop.assert_ok(reply)
            self.assertEqual((reply["delivery"], reply["after_seq"]), ("sent", shown["seq"]), (name, fields))

    def test_a_typed_command_the_pane_holds_is_fenced_and_queued(self):
        self.fake.cold.add(ONE)
        for number, (name, fields) in enumerate([("input", {"text": "a"}), ("key", {"key": "left"})], start=2):
            self.loop.send(id=number, gen=1, cmd=name, surface_id=ONE, **fields)
            reply = self.loop.result(number)
            self.assertEqual((reply["delivery"], reply["queued"]), ("queued", True), name)
            self.assertIsInstance(reply["after_seq"], int)

    def test_keys_go_through_send_key(self):
        expected = {
            "enter": "enter", "escape": "escape", "tab": "tab", "shift-tab": "shift+tab",
            "shift-enter": "shift+enter", "alt-enter": "alt+enter", "backspace": "backspace",
            "delete": "delete", "up": "up", "down": "down", "left": "left", "right": "right",
            "home": "home", "end": "end", "page-up": "pageup", "page-down": "pagedown",
            "ctrl-c": "ctrl+c", "ctrl-d": "ctrl+d", "ctrl-r": "ctrl+r",
        }
        for number, name in enumerate(expected, start=10):
            self.loop.send(id=number, gen=1, cmd="key", surface_id=ONE, key=name)
            self.loop.assert_ok(self.loop.result(number))
        sent = self.fake.called("surface.send_key")
        self.assertEqual([p["key"] for p in sent], list(expected.values()))
        self.assertEqual({p["surface_id"] for p in sent}, {ONE})
        self.assertEqual(self.fake.called("mobile.terminal.input"), [])

    def test_every_shared_key_name_is_pressed_typed_or_refused(self):
        keys = VECTORS["keys"]
        number = 100
        for name, pressed in keys["pressed"].items():
            number += 1
            self.loop.send(id=number, gen=1, cmd="key", surface_id=ONE, key=name)
            self.loop.assert_ok(self.loop.result(number))
            self.assertEqual(self.fake.called("surface.send_key")[-1], {"surface_id": ONE, "key": pressed}, name)
        for name, text in keys["typed"].items():
            number += 1
            self.loop.send(id=number, gen=1, cmd="key", surface_id=ONE, key=name)
            self.loop.assert_ok(self.loop.result(number))
            self.assertEqual(
                self.fake.called("mobile.terminal.input")[-1],
                {"surface_id": ONE, "client_id": self.loop.participant(), "text": text}, name)
        sent = len(self.fake.calls)
        for name in keys["refused"]:
            number += 1
            self.loop.send(id=number, gen=1, cmd="key", surface_id=ONE, key=name)
            self.assertEqual(self.loop.result(number)["error"]["code"], "invalid", repr(name))
        self.assertEqual(self.fake.called("surface.send_key")[len(keys["pressed"]):], [], self.fake.calls[sent:])

    def test_an_unknown_key_is_refused(self):
        self.loop.send(id=2, gen=1, cmd="key", surface_id=ONE, key="ctrl-é")
        self.assertEqual(self.loop.result(2)["error"]["code"], "invalid")
        self.assertEqual(self.fake.called("surface.send_key"), [])

    def test_input_and_paste_cmux_holds_for_a_starting_terminal_say_so(self):
        self.fake.cold.add(ONE)
        for number, paste in ((2, False), (3, True)):
            self.loop.send(id=number, gen=1, cmd="input", surface_id=ONE, text="a", paste=paste)
            self.assertIs(self.loop.result(number).get("queued"), True, paste)
        self.fake.cold.clear()
        self.loop.send(id=4, gen=1, cmd="input", surface_id=ONE, text="a", paste=True)
        self.assertNotIn("queued", self.loop.result(4))

    def test_cmux_errors_are_passed_on(self):
        self.fake.errors["mobile.terminal.input"] = ("process_exited", "The process exited")
        self.loop.send(id=2, gen=1, cmd="input", surface_id=ONE, text="a")
        self.assertEqual(self.loop.result(2)["error"], {"code": "process_exited", "message": "The process exited"})

    def test_a_line_that_is_not_a_command_does_not_stop_the_loop(self):
        self.loop.process.stdin.write(b"nonsense\n[1]\n{\"cmd\":\"nope\",\"id\":5,\"gen\":1}\n")
        self.loop.process.stdin.flush()
        self.assertEqual(self.loop.result(5)["error"]["code"], "invalid")
        self.loop.send(id=6, gen=1, cmd="input", surface_id=ONE, text="a")
        self.loop.assert_ok(self.loop.result(6))

    def test_every_shared_command_is_answered(self):
        for entry in VECTORS["commands"]:
            line = dict(entry["line"])
            if "deadline" in line:
                line["deadline"] = host_now() + 30
            if "attachment" in line:
                line["attachment"] = self.loop.attachments[ONE]
            self.loop.send(**line)
            if "id" in line:
                reply = self.loop.result(line["id"])
                if not reply["ok"]:
                    self.assertNotEqual(reply["error"]["code"], "invalid", entry["name"])


class LifecycleTests(unittest.TestCase):
    def test_creates_a_terminal(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.send(id=1, gen=1, cmd="create_terminal", workspace_id=WORKSPACE)
        created = loop.result(1)
        self.assertEqual((created["surface_id"], created["workspace_id"]), (NEW, WORKSPACE))
        self.assertEqual(loop.fake.called("surface.create"), [{"workspace_id": WORKSPACE}])
        loop.attach(NEW, identifier=2)
        loop.expect("grid", surface_id=NEW)

    def launch(self, **fields):
        loop = Loop(self)
        loop.expect("inventory")
        loop.send(id=1, gen=1, cmd="create_terminal", workspace_id=WORKSPACE, **fields)
        loop.assert_ok(loop.result(1))
        calls = loop.fake.called("surface.create")
        self.assertEqual(len(calls), 1)
        self.assertEqual(loop.fake.called("mobile.terminal.input"), [])
        return calls[0]

    def script_of(self, call):
        return Path(call["startup_environment"]["KEVIN_LAUNCH"])

    def test_a_directory_alone_runs_no_command(self):
        self.assertEqual(
            self.launch(cwd="/tmp/a b"), {"workspace_id": WORKSPACE, "working_directory": "/tmp/a b"})

    def test_a_program_starts_with_its_terminal_with_exact_arguments_and_environment(self):
        report = (
            "import json,os,sys;print(json.dumps([sys.argv[1:],os.environ.get('A'),"
            "os.environ.get('BLANK'),'KEVIN_LAUNCH' in os.environ]))")
        arguments = ["it's $HOME \\ `id` ;x", "two words", "", "line\nbreak", "漢字"]
        call = self.launch(
            cwd="/tmp", argv=[SYSTEM_PYTHON, "-c", report, *arguments], env={"A": "x 'y' $z", "BLANK": ""})
        self.assertEqual(set(call), {"workspace_id", "working_directory", "initial_command", "startup_environment"})
        login = pwd.getpwuid(os.getuid()).pw_shell
        shells = [s for s in ("/bin/zsh", "/bin/bash", "/bin/sh", shutil.which("fish")) if s]
        script = self.script_of(call).read_text()
        with tempfile.TemporaryDirectory() as home:
            for shell, completed in self.run_launch(call, home, {}, script=script, shells=shells).items():
                printed = completed.stdout.decode().strip().splitlines()
                self.assertTrue(printed, (shell, completed.stderr))
                self.assertEqual(
                    json.loads(printed[-1]), [arguments, "x 'y' $z", "", False], (shell, completed.stderr))

    def test_no_environment_value_travels_in_a_command_or_an_argument(self):
        secret = "sk-very-secret-value"
        call = self.launch(argv=["claude"], env={"API_KEY": secret})
        self.assertNotIn(secret, json.dumps(call))
        script = self.script_of(call)
        self.assertEqual(script.stat().st_mode & 0o777, 0o600)
        self.assertEqual(script.parent.stat().st_mode & 0o777, 0o700)
        self.assertIn(secret, script.read_text())
        self.assertNotIn("-c", call["initial_command"].split("exec /bin/sh", 1)[1])

    def test_the_launch_file_is_gone_before_the_program_runs(self):
        fake = FakeCmux()
        loop = Loop(self, fake=fake)
        loop.expect("inventory")
        count = 'ls "$1" 2>/dev/null | /usr/bin/grep -c "^launch-"; :'
        loop.send(id=1, gen=1, cmd="create_terminal", argv=["/bin/sh", "-c", count, "x", fake.state.name])
        loop.assert_ok(loop.result(1))
        call = fake.called("surface.create")[0]
        self.assertEqual(len(list(Path(fake.state.name).glob("launch-*"))), 1)
        with tempfile.TemporaryDirectory() as home:
            for shell, completed in self.run_launch(call, home, {}, shells=["/bin/zsh"]).items():
                self.assertEqual(completed.stdout.decode().split()[-1:], ["0"], (shell, completed.stderr))
        self.assertEqual(list(Path(fake.state.name).glob("launch-*")), [])

    def test_a_terminal_cmux_refuses_leaves_no_launch_file(self):
        fake = FakeCmux()
        fake.errors["surface.create"] = ("not_found", "Workspace not found")
        loop = Loop(self, fake=fake)
        loop.expect("inventory")
        loop.send(id=1, gen=1, cmd="create_terminal", argv=["claude"], env={"A": "b"})
        self.assertEqual(loop.result(1)["error"]["code"], "not_found")
        self.assertEqual(list(Path(fake.state.name).glob("launch-*")), [])

    def unrun(self, **options):
        """A loop whose new terminal has not started its program yet, and the file it will read."""
        loop = Loop(self, **options)
        loop.expect("inventory")
        loop.send(id=1, gen=1, cmd="create_terminal", argv=["claude"], env={"API_KEY": "secret"})
        loop.assert_ok(loop.result(1))
        return loop, self.script_of(loop.fake.called("surface.create")[0])

    def test_a_new_terminal_with_a_program_is_started_at_once(self):
        loop, _ = self.unrun()
        self.assertEqual([p["surface_id"] for p in loop.fake.called("mobile.terminal.replay")], [NEW])

    def test_creates_a_workspace_with_direct_launch_script_and_replays(self):
        fake = FakeCmux()
        loop = Loop(self, fake=fake)
        loop.expect("inventory")
        loop.send(
            id=1, gen=1, cmd="create_workspace", title="muesli",
            cwd="/tmp/muesli", argv=["agy"], env={"FOO": "bar"})
        created = loop.result(1)
        loop.assert_ok(created)
        self.assertEqual(created["surface_id"], NEW)
        self.assertEqual(created["workspace_id"], "DDDDDDDD-DDDD-4DDD-8DDD-DDDDDDDDDDDD")
        calls = fake.called("workspace.create")
        self.assertEqual(len(calls), 1)
        call = calls[0]
        self.assertEqual(call["title"], "muesli")
        self.assertEqual(call["cwd"], "/tmp/muesli")
        self.assertIs(call["focus"], False)
        self.assertIs(call["eager_load_terminal"], True)
        self.assertNotIn("startup_environment", call)
        self.assertIn("exec /bin/sh ", call["initial_command"])
        self.assertEqual([p["surface_id"] for p in fake.called("mobile.terminal.replay")], [NEW])
        launch_files = list(Path(fake.state.name).glob("launch-*"))
        self.assertEqual(len(launch_files), 1)
        self.assertIn("export FOO=bar", launch_files[0].read_text())
        self.assertIn("exec agy", launch_files[0].read_text())

    def test_a_workspace_cmux_refuses_leaves_no_launch_file(self):
        fake = FakeCmux()
        fake.errors["workspace.create"] = ("error", "Unable to create workspace")
        loop = Loop(self, fake=fake)
        loop.expect("inventory")
        loop.send(id=1, gen=1, cmd="create_workspace", title="bad", cwd="/tmp", argv=["claude"])
        self.assertEqual(loop.result(1)["error"]["code"], "error")
        self.assertEqual(list(Path(fake.state.name).glob("launch-*")), [])

    def test_a_launch_file_nobody_ran_goes_while_the_loop_runs(self):
        loop, path = self.unrun(timing={"launch": 0.4, "sweep": 0.05})
        self.assertTrue(path.exists())
        until(lambda: not path.exists(), what="swept launch file")
        self.assertIsNone(loop.process.poll())

    def test_a_launch_file_nobody_ran_goes_after_the_loop_has_left(self):
        loop, path = self.unrun(timing={"launch": 0.8})
        loop.process.stdin.close()
        self.assertEqual(loop.wait_exit(), 0)
        # The terminal may still be about to read it.
        self.assertTrue(path.exists())
        until(lambda: not path.exists(), what="swept launch file")

    def test_a_launch_file_goes_even_when_the_loop_is_killed(self):
        loop, path = self.unrun(timing={"launch": 0.4})
        loop.process.kill()
        loop.process.wait()
        until(lambda: not path.exists(), what="swept launch file")

    def test_a_terminal_cmux_does_not_name_leaves_no_launch_file(self):
        fake = FakeCmux()
        fake.unnamed = True
        loop = Loop(self, fake=fake)
        loop.expect("inventory")
        loop.send(id=1, gen=1, cmd="create_terminal", argv=["claude"], env={"A": "b"})
        self.assertEqual(loop.result(1)["error"]["code"], "error")
        self.assertEqual(list(Path(fake.state.name).glob("launch-*")), [])

    @unittest.skipUnless(os.path.exists("/bin/tcsh"), "needs tcsh")
    def test_a_login_shell_that_reads_no_such_command_still_launches(self):
        loop, path = self.unrun(options={"login_shell": "/bin/tcsh"})
        call = loop.fake.called("surface.create")[0]
        path.write_text(path.read_text().replace("exec claude", "exec /bin/echo ran"))
        with tempfile.TemporaryDirectory() as home:
            completed = subprocess.run(
                ["/bin/bash", "--noprofile", "--norc", "-c", "exec -l " + call["initial_command"]],
                env={"KEVIN_LAUNCH": str(path), "HOME": home, "PATH": "/usr/bin:/bin"},
                stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
        self.assertEqual(completed.stdout.decode().split()[-1:], ["ran"], completed.stderr)

    def test_a_launch_file_left_long_ago_is_swept_at_the_start(self):
        fake = FakeCmux()
        old = Path(fake.state.name) / "launch-old.sh"
        new = Path(fake.state.name) / "launch-new.sh"
        for path in (old, new):
            path.write_text("x")
        os.utime(old, (time.time() - 100000, time.time() - 100000))
        Loop(self, fake=fake).expect("inventory")
        self.assertEqual((old.exists(), new.exists()), (False, True))

    def run_launch(self, call, home, environment, replace=(), script=None, shells=("/bin/zsh", "/bin/bash", "/bin/sh")):
        command = call["initial_command"].replace(shlex.quote(pwd.getpwuid(os.getuid()).pw_shell), "/bin/zsh", 1)
        path = self.script_of(call)
        if script is None:
            if str(path) not in self.scripts:
                self.scripts[str(path)] = path.read_text()
            script = self.scripts[str(path)]
        for old, new in replace:
            self.assertIn(old, script)
            script = script.replace(old, new)
        completed = {}
        for shell in shells:
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(script)
            this = command.replace("/bin/zsh", shell, 1)
            self.assertTrue(this.startswith(shell + " "), this)
            # cmux runs a surface's command as bash would `exec -l <command>`.
            completed[shell] = subprocess.run(
                ["/bin/bash", "--noprofile", "--norc", "-c", "exec -l " + this],
                env=dict(environment, KEVIN_LAUNCH=str(path), HOME=str(home), PATH="/usr/bin:/bin"),
                stdin=subprocess.DEVNULL, capture_output=True, timeout=20)
        return completed

    def setUp(self):
        self.scripts: dict = {}

    def executable(self, path, text):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text("#!/bin/sh\n" + text + "\n")
        path.chmod(0o755)

    def test_the_agent_shims_of_cmux_stay_ahead_of_what_the_profile_adds(self):
        call = self.launch(argv=["claude"])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            shim, other = root / "shim", root / "other"
            self.executable(shim / "claude", "echo shim")
            self.executable(other / "claude", "echo other")
            for name in (".zshrc", ".bash_profile", ".profile"):
                (root / name).write_text('PATH="%s:$PATH"; export PATH\n' % other)
            for variable in ("CMUX_CLAUDE_WRAPPER_SHIM_ROOT", "CMUX_AGENT_COMMAND_SHIM_ROOT"):
                for shell, completed in self.run_launch(call, root, {variable: str(shim)}).items():
                    self.assertEqual(completed.stdout.decode().split()[-1:], ["shim"], (shell, completed.stderr))
            shim.chmod(0o777)
            unsafe = self.run_launch(call, root, {"CMUX_AGENT_COMMAND_SHIM_ROOT": str(shim)})
            for shell, completed in unsafe.items():
                self.assertEqual(completed.stdout.decode().split()[-1:], ["other"], (shell, completed.stderr))

    def test_a_launched_program_reports_its_tty_as_cmux_shells_do(self):
        call = self.launch(argv=["/bin/echo", "ran"])
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            sent = root / "sent"
            self.executable(root / "tty", "echo /dev/ttys042")
            self.executable(root / "nc", 'echo "$@" >> %s; cat >> %s' % (sent, sent))
            environment = {
                "CMUX_SOCKET_PATH": str(root / "c.sock"), "CMUX_TAB_ID": WORKSPACE, "CMUX_PANEL_ID": NEW}
            stubs = [("/usr/bin/tty", str(root / "tty")), ("/usr/bin/nc", str(root / "nc"))]
            for shell, completed in self.run_launch(call, root, environment, stubs).items():
                self.assertEqual(completed.stdout.decode().split()[-1:], ["ran"], (shell, completed.stderr))
            expected = "report_tty ttys042 --tab=%s --panel=%s" % (WORKSPACE, NEW)
            until(lambda: sent.exists() and sent.read_text().count(expected) == 3, what="tty report")
            self.assertIn("-U -w 1 " + str(root / "c.sock"), sent.read_text())
            sent.unlink()
            self.run_launch(call, root, {}, stubs)
            time.sleep(0.3)
            self.assertFalse(sent.exists())

    def test_a_launch_that_cannot_be_exact_creates_nothing(self):
        loop = Loop(self)
        loop.expect("inventory")
        bad = [
            {"argv": "claude"}, {"argv": [1]}, {"argv": ["a\u0000b"]}, {"env": {"A=B": "x"}},
            {"env": {"A": 1}}, {"env": ["A"]}, {"cwd": 7}, {"cwd": ""},
        ]
        for number, fields in enumerate(bad, start=1):
            loop.send(id=number, gen=1, cmd="create_terminal", **fields)
            self.assertEqual(loop.result(number)["error"]["code"], "invalid", fields)
        self.assertEqual(loop.fake.called("surface.create"), [])

    def test_closes_a_listed_surface(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.attach()
        loop.send(id=2, gen=1, cmd="close", surface_id=ONE, force=True)
        loop.expect("detached", surface_id=ONE, reason="closed")
        loop.assert_ok(loop.result(2))
        self.assertEqual(
            loop.fake.called("surface.close"),
            [{"surface_id": ONE, "workspace_id": WORKSPACE, "force": True}])

    def alone(self, docks=(), others=True, browser=False, **options):
        """A loop attached to the only terminal of its workspace."""
        fake = FakeCmux()
        fake.workspaces = [workspace(WORKSPACE, [terminal(ONE, "one")])]
        if not browser:
            fake.workspaces[0]["surfaces"].pop()
        if others:
            fake.workspaces.append(workspace(OTHER_WORKSPACE, [terminal(TWO, "two")]))
        fake.docks = list(docks)
        loop = Loop(self, fake=fake, **options)
        loop.expect("inventory")
        loop.attach()
        return loop

    def test_closes_the_workspace_with_its_last_surface(self):
        # Another workspace keeps the window, and with it the global Dock.
        for docks, others in (((), True), ((), False), (("global",), True)):
            with self.subTest(docks=docks, others=others):
                loop = self.alone(docks, others)
                loop.send(id=2, gen=1, cmd="close", surface_id=ONE, force=True)
                loop.expect("detached", surface_id=ONE, reason="closed")
                loop.assert_ok(loop.result(2))
                self.assertEqual(loop.fake.called("workspace.close"), [{"workspace_id": WORKSPACE, "force": True}])
                self.assertNotIn(WORKSPACE, [entry["id"] for entry in loop.fake.workspaces])

    def test_closes_only_the_surface_beside_a_browser(self):
        loop = self.alone(browser=True)
        loop.send(id=2, gen=1, cmd="close", surface_id=ONE, force=True)
        loop.assert_ok(loop.result(2))
        self.assertEqual(loop.fake.called("workspace.close"), [])

    def test_keeps_a_workspace_whose_close_would_end_a_dock(self):
        for docks, others in ((("workspace",), True), (("global",), False)):
            with self.subTest(docks=docks, others=others):
                loop = self.alone(docks, others)
                loop.send(id=2, gen=1, cmd="close", surface_id=ONE, force=True)
                self.assertEqual(loop.result(2)["error"]["message"], "Cannot close the last surface")
                self.assertEqual(loop.fake.called("workspace.close"), [])

    def test_keeps_the_workspace_when_a_close_fails_for_another_reason(self):
        for refusal in (("invalid_state", "Surface is busy"), ("not_found", "Surface not found")):
            with self.subTest(refusal=refusal):
                loop = self.alone()
                loop.fake.errors["surface.close"] = refusal
                loop.send(id=2, gen=1, cmd="close", surface_id=ONE, force=True)
                error = loop.result(2)["error"]
                self.assertEqual((error["code"], error["message"]), refusal)
                self.assertEqual(loop.fake.called("workspace.close"), [])

    def test_keeps_the_attachment_when_the_workspace_is_refused(self):
        loop = self.alone()
        loop.fake.errors["workspace.close"] = ("protected", "Workspace is pinned")
        loop.send(id=2, gen=1, cmd="close", surface_id=ONE, force=True)
        self.assertEqual(loop.result(2)["error"]["code"], "protected")
        loop.send(id=3, gen=1, cmd="input", surface_id=ONE, text="a")
        loop.assert_ok(loop.result(3))

    def test_does_not_close_the_workspace_once_the_command_has_expired(self):
        loop = self.alone(timing={"poll": 30, "list": 30, "renew": 30})
        loop.fake.slow = {"surface.close": 0.4}
        loop.send(id=2, gen=1, cmd="close", surface_id=ONE, force=True, deadline=host_now() + 0.3)
        self.assertEqual(loop.result(2)["error"]["code"], "expired")
        self.assertEqual(len(loop.fake.called("surface.close")), 1)
        self.assertEqual(loop.fake.called("workspace.close"), [])

    def test_a_dock_check_with_no_answer_reports_that_nothing_was_closed(self):
        loop = self.alone(plan=("up", "up"), timing={"tree": 30, "processes": 30})
        loop.fake.hang.add("system.tree")
        loop.send(id=2, gen=1, cmd="close", surface_id=ONE, force=True)
        self.assertEqual(loop.result(2)["error"]["code"], "disconnected")
        self.assertEqual(loop.fake.called("workspace.close"), [])

    def test_a_workspace_close_with_no_answer_is_never_sent_again(self):
        loop = self.alone(plan=("up", "up"))
        loop.fake.hang.add("workspace.close")
        loop.send(id=2, gen=1, cmd="close", surface_id=ONE, force=True)
        self.assertEqual(loop.result(2)["error"]["code"], "unknown_delivery")
        loop.expect("connected", gen=2)
        time.sleep(0.3)
        self.assertEqual(len(loop.fake.called("workspace.close")), 1)

    def test_does_not_close_what_is_not_attached(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.send(id=2, gen=1, cmd="close", surface_id=ONE)
        self.assertEqual(loop.result(2)["error"]["code"], "not_attached")
        self.assertEqual(loop.fake.called("surface.close"), [])

    def test_closes_a_workspace_only_when_asked_by_workspace(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.send(id=2, gen=1, cmd="close", workspace_id=WORKSPACE)
        loop.assert_ok(loop.result(2))
        self.assertEqual(loop.fake.called("workspace.close"), [{"workspace_id": WORKSPACE, "force": False}])


class AttachmentTests(unittest.TestCase):
    def start(self, **options):
        loop = Loop(self, **options)
        loop.expect("inventory")
        loop.attach()
        loop.expect("grid")
        return loop

    def inputs(self, loop):
        return [m for m, _ in loop.fake.calls
                if m in ("mobile.terminal.input", "mobile.terminal.paste", "mobile.terminal.scroll",
                         "mobile.terminal.mouse", "surface.send_key", "surface.close")]

    def test_each_attach_has_its_own_identity(self):
        loop = Loop(self)
        loop.expect("inventory")
        first = loop.attach()
        self.assertEqual(loop.expect("grid")["attachment"], first)
        second = loop.attach(identifier=2)
        self.assertNotEqual(first, second)
        for number, fields in enumerate(
                [{"cmd": "input", "text": "a"}, {"cmd": "key", "key": "enter"}, {"cmd": "settle"},
                 {"cmd": "viewport", "columns": 50, "rows": 30}, {"cmd": "detach"}, {"cmd": "close"}], start=3):
            loop.send(id=number, gen=1, surface_id=ONE, attachment=first, **fields)
            self.assertEqual(loop.result(number)["error"]["code"], "not_attached", fields)
        self.assertEqual(self.inputs(loop), [])
        loop.send(id=20, gen=1, cmd="input", surface_id=ONE, text="b")
        loop.assert_ok(loop.result(20))

    def test_every_input_path_needs_the_attachment(self):
        loop = self.start()
        for number, fields in enumerate(
                [{"cmd": "input", "text": "a"}, {"cmd": "input", "text": "a", "paste": True},
                 {"cmd": "key", "key": "enter"}, {"cmd": "close"}], start=3):
            loop.send(id=number, gen=1, surface_id=ONE, attachment=None, **fields)
            self.assertIn(loop.result(number)["error"]["code"], ("invalid", "not_attached"), fields)
        self.assertEqual(self.inputs(loop), [])

    def test_a_barrier_answers_after_what_came_before_and_keeps_the_attachment(self):
        loop = self.start()
        loop.send(id=2, gen=1, cmd="input", surface_id=ONE, text="a")
        loop.send(id=3, gen=1, cmd="settle", surface_id=ONE)
        loop.assert_ok(loop.result(3))
        self.assertEqual([e["id"] for e in loop.seen if e["t"] == "result"][-2:], [2, 3])
        loop.send(id=4, gen=1, cmd="input", surface_id=ONE, text="b")
        loop.assert_ok(loop.result(4))

    def test_a_barrier_is_followed_by_the_screen_even_when_it_is_unchanged(self):
        loop = self.start()
        loop.none("grid")
        for number in (2, 3):
            loop.send(id=number, gen=1, cmd="settle", surface_id=ONE)
            loop.assert_ok(loop.result(number))
            self.assertEqual(loop.expect("grid", surface_id=ONE)["grid"]["row_spans"][0]["text"], "first")

    def test_screens_are_numbered_and_a_barrier_names_the_first_that_follows_it(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.attach()
        self.assertEqual(loop.expect("grid")["seq"], 1)
        loop.fake.screens[ONE] = "second"
        self.assertEqual(loop.expect("grid")["seq"], 2)
        loop.send(id=2, gen=1, cmd="settle", surface_id=ONE)
        named = loop.result(2)["seq"]
        self.assertEqual((named, loop.expect("grid")["seq"]), (3, 3))
        loop.attach(identifier=3)
        self.assertEqual(loop.expect("grid")["seq"], 1)

    def size(self, loop, identifier=90):
        loop.send(id=identifier, gen=1, cmd="viewport", surface_id=ONE, columns=50, rows=30)
        loop.assert_ok(loop.result(identifier))
        until(lambda: loop.size_held() == (50, 30), what="size")

    def disconnected(self, command):
        loop = self.start(timing={"poll": 30, "list": 30, "renew": 30})
        self.size(loop)
        loop.fake.disconnect_on_mac(ONE, loop.participant())
        loop.send(id=2, gen=1, surface_id=ONE, **command)
        loop.expect("detached", surface_id=ONE, reason="revoked", attachment=loop.attachments[ONE])
        self.assertEqual(loop.result(2)["error"]["code"], "revoked")
        loop.send(id=3, gen=1, cmd="key", surface_id=ONE, key="enter")
        self.assertEqual(loop.result(3)["error"]["code"], "not_attached")
        self.assertEqual(self.inputs(loop), [])

    def test_a_disconnected_phone_types_nothing(self):
        self.disconnected({"cmd": "input", "text": "a"})

    def test_a_disconnected_phone_pastes_nothing(self):
        self.disconnected({"cmd": "input", "text": "a", "paste": True})

    def test_a_disconnected_phone_presses_nothing(self):
        self.disconnected({"cmd": "key", "key": "ctrl-c"})

    def test_a_disconnected_phone_scrolls_nothing(self):
        self.disconnected({"cmd": "scroll", "lines": 1, "column": 0, "row": 0})

    def test_a_disconnected_phone_clicks_nothing(self):
        self.disconnected({"cmd": "click", "column": 0, "row": 0})

    def test_a_disconnected_phone_closes_nothing(self):
        self.disconnected({"cmd": "close"})

    def test_a_disconnected_phone_settles_nothing(self):
        self.disconnected({"cmd": "settle"})

    def test_a_disconnect_ends_the_attachment_without_any_input(self):
        loop = self.start()
        self.size(loop)
        loop.fake.disconnect_on_mac(ONE, loop.participant())
        loop.expect("detached", surface_id=ONE, reason="revoked")
        replays = len(loop.fake.called("mobile.terminal.replay"))
        time.sleep(0.2)
        self.assertEqual(len(loop.fake.called("mobile.terminal.replay")), replays)

    def reattach(self, loop, identifier, **fields):
        loop.send(id=identifier, gen=1, cmd="attach", surface_id=ONE, **fields)
        return loop.result(identifier)

    def test_a_disconnected_terminal_is_attached_again_only_when_asked_to_be(self):
        loop = self.start()
        self.size(loop)
        loop.fake.disconnect_on_mac(ONE, loop.participant())
        loop.expect("detached", surface_id=ONE, reason="revoked")
        self.assertEqual(self.reattach(loop, 2)["error"]["code"], "revoked")
        later = Loop(self, fake=loop.fake, client=loop.client)
        later.expect("inventory")
        self.assertEqual(self.reattach(later, 3)["error"]["code"], "revoked")
        other = Loop(self, fake=loop.fake)
        other.expect("inventory")
        other.attach()
        later.assert_ok(self.reattach(later, 4, reopen=True))
        later.assert_ok(self.reattach(later, 5))

    def test_nothing_waiting_is_typed_once_the_reply_pipe_is_dead(self):
        loop = self.start(timing={"poll": 30, "list": 30, "renew": 30, "heartbeat": 30})
        self.size(loop)
        time.sleep(0.2)
        loop.reading.clear()
        # One line of output frees the reader, which then waits, so the pipe can be closed.
        loop.send(id=2, gen=1, cmd="settle", surface_id=ONE)
        time.sleep(0.3)
        loop.process.stdout.close()
        batch = b"".join(
            json.dumps({
                "id": number, "gen": 1, "cmd": "input", "surface_id": ONE, "text": text,
                "attachment": loop.attachments[ONE], "deadline": host_now() + 30}).encode() + b"\n"
            for number, text in ((3, "a"), (4, "b"), (5, "c")))
        loop.process.stdin.write(batch)
        loop.process.stdin.flush()
        self.assertEqual(loop.wait_exit(), 0)
        self.assertEqual([p["text"] for p in loop.fake.called("mobile.terminal.input")], ["a"])
        self.assertIsNone(loop.fake.pane_size())

    def test_a_loop_told_to_stop_while_cmux_answers_types_nothing(self):
        for number in (signal.SIGHUP, signal.SIGTERM):
            loop = self.start(timing={"poll": 30, "list": 30, "renew": 30})
            self.size(loop)
            loop.fake.slow = {"mobile.terminal.viewport": 0.3}
            loop.send(id=2, gen=1, cmd="key", surface_id=ONE, key="enter")
            time.sleep(0.1)
            loop.process.send_signal(number)
            self.assertEqual(loop.result(2)["error"]["code"], "disconnected", number)
            self.assertEqual(loop.wait_exit(), 0)
            self.assertEqual(self.inputs(loop), [])
            self.assertIsNone(loop.fake.pane_size())

    def test_a_loop_that_cannot_tell_whether_it_was_replaced_types_nothing(self):
        loop = self.start(timing={"poll": 30, "list": 30, "renew": 30})
        self.size(loop)
        marker = Path(loop.fake.state.name, "exec-" + loop.client)
        marker.unlink()
        marker.mkdir()
        for number, fields in enumerate(
                [{"cmd": "input", "text": "a"}, {"cmd": "key", "key": "enter"}, {"cmd": "close"},
                 {"cmd": "create_terminal"}], start=2):
            loop.send(id=number, gen=1, surface_id=ONE, **fields)
            self.assertEqual(loop.result(number)["error"]["code"], "host_state", fields)
        self.assertEqual(self.inputs(loop), [])
        self.assertEqual(loop.fake.called("surface.create"), [])
        loop.send(id=9, gen=1, cmd="detach", surface_id=ONE)
        loop.assert_ok(loop.result(9))
        self.assertIsNone(loop.fake.pane_size())

    def test_an_exec_replaced_while_cmux_answers_carries_nothing_out(self):
        for fields in ({"cmd": "input", "text": "a"}, {"cmd": "key", "key": "enter"}, {"cmd": "close"},
                       {"cmd": "viewport", "columns": 50, "rows": 30}, {"cmd": "settle"}, {"cmd": "scroll", "lines": 2, "column": 7, "row": 4}, {"cmd": "click", "column": 7, "row": 4}):
            loop = self.start(timing={"poll": 30, "list": 30, "renew": 30})
            loop.fake.slow = {"mobile.terminal.viewport": 0.3}
            loop.send(id=2, gen=1, surface_id=ONE, **fields)
            time.sleep(0.1)
            Path(loop.fake.state.name, "exec-" + loop.client).write_text("a newer exec")
            self.assertEqual(loop.result(2)["error"]["code"], "superseded", fields)
            self.assertEqual(self.inputs(loop), [])
            self.assertEqual(loop.wait_exit(), 0)
            self.assertIsNone(loop.fake.pane_size())

    def test_a_size_or_an_attach_that_expires_while_cmux_answers_is_not_carried_out(self):
        loop = self.start(timing={"poll": 30, "list": 30, "renew": 30})
        loop.fake.slow = {"mobile.terminal.viewport": 0.3}
        loop.send(id=2, gen=1, cmd="viewport", surface_id=ONE, columns=50, rows=30, deadline=host_now() + 0.15)
        self.assertEqual(loop.result(2)["error"]["code"], "expired")
        loop.send(id=3, gen=1, cmd="settle", surface_id=ONE, deadline=host_now() + 0.15)
        self.assertEqual(loop.result(3)["error"]["code"], "expired")
        time.sleep(0.2)
        self.assertIsNone(loop.size_held())

    def test_a_command_that_expires_while_cmux_answers_is_not_carried_out(self):
        for number, fields in enumerate(
                [{"cmd": "input", "text": "a"}, {"cmd": "key", "key": "enter"}, {"cmd": "close"},
                 {"cmd": "scroll", "lines": 2, "column": 7, "row": 4}, {"cmd": "click", "column": 7, "row": 4}], start=2):
            loop = self.start(timing={"poll": 30, "list": 30, "renew": 30})
            loop.fake.slow = {"mobile.terminal.viewport": 0.3}
            loop.send(id=number, gen=1, surface_id=ONE, deadline=host_now() + 0.15, **fields)
            self.assertEqual(loop.result(number)["error"]["code"], "expired", fields)
            self.assertEqual(self.inputs(loop), [])

    def test_generations_of_two_execs_differ(self):
        seen = set()
        for _ in range(2):
            loop = Loop(self, options={"first_generation": None})
            seen.add(loop.expect("connected")["gen"])
        self.assertEqual(len(seen), 2)

    def test_a_replaced_exec_carries_nothing_out_and_leaves(self):
        first = self.start(timing={"poll": 30, "list": 30, "renew": 30})
        first.send(id=2, gen=1, cmd="viewport", surface_id=ONE, columns=50, rows=30)
        first.assert_ok(first.result(2))
        until(lambda: first.size_held() == (50, 30), what="size")
        held = first.participant()
        second = Loop(self, fake=first.fake, client=first.client)
        second.expect("inventory")
        first.send(id=3, gen=1, cmd="input", surface_id=ONE, text="late")
        self.assertEqual(first.result(3)["error"]["code"], "superseded")
        self.assertEqual(first.wait_exit(), 0)
        self.assertEqual(first.fake.called("mobile.terminal.input"), [])
        self.assertNotIn(held, first.fake.viewports[ONE])

    def test_a_replaced_exec_leaves_without_being_asked_anything(self):
        first = self.start()
        Loop(self, fake=first.fake, client=first.client).expect("inventory")
        self.assertEqual(first.wait_exit(), 0)

    def test_a_release_is_carried_out_however_late_it_arrives(self):
        for number, fields in enumerate([{"cmd": "clear_viewport"}, {"cmd": "detach"}], start=2):
            loop = self.start()
            self.size(loop)
            loop.send(id=number, gen=1, surface_id=ONE, deadline=host_now() - 60, **fields)
            loop.assert_ok(loop.result(number))
            until(lambda: loop.size_held() is None and loop.fake.pane_size() is None, what=fields["cmd"])
            loop.send(id=9, gen=1, surface_id=ONE, deadline=None, **fields)
            self.assertEqual(loop.result(9)["error"]["code"], "invalid", fields)

    def test_a_late_release_still_needs_the_current_connection(self):
        loop = self.start()
        loop.send(id=2, gen=9, cmd="detach", surface_id=ONE, deadline=host_now() - 60)
        self.assertEqual(loop.result(2)["error"]["code"], "stale")

    def test_a_command_that_arrives_after_its_deadline_is_dead(self):
        loop = self.start()
        for number, fields in enumerate(
                [{"cmd": "input", "text": "a"}, {"cmd": "key", "key": "enter"},
                 {"cmd": "create_terminal"}], start=2):
            loop.send(id=number, gen=1, surface_id=ONE, deadline=host_now() - 0.01, **fields)
            self.assertEqual(loop.result(number)["error"]["code"], "expired", fields)
        self.assertEqual(self.inputs(loop), [])
        self.assertEqual(loop.fake.called("surface.create"), [])
        loop.send(id=9, gen=1, cmd="input", surface_id=ONE, text="a", deadline=None)
        self.assertEqual(loop.result(9)["error"]["code"], "invalid")

    def test_the_host_clock_travels_with_what_the_app_times_by(self):
        before = host_now()
        loop = Loop(self)
        for event in (loop.expect("connected"), loop.expect("alive")):
            self.assertTrue(before <= event["now"] <= host_now(), event)
        loop.attach()
        self.assertIn("now", loop.seen[[e["t"] for e in loop.seen].index("result")])


class ScrollTests(unittest.TestCase):
    def start(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.attach()
        return loop

    def scroll(self, loop, identifier, **fields):
        command = dict({"lines": 1, "column": 7, "row": 4}, **fields)
        loop.send(id=identifier, gen=1, cmd="scroll", surface_id=ONE, **command)
        return loop.result(identifier)

    def test_scrolls_where_asked_and_answers_with_the_surface_alone(self):
        loop = self.start()
        loop.fake.cold.add(ONE)
        reply = self.scroll(loop, 2, lines=-2)
        self.assertEqual(
            {key: reply[key] for key in reply if key not in ("t", "id", "now", "after_seq")},
            {"ok": True, "surface_id": ONE, "delivery": "queued", "queued": True})
        self.assertEqual(
            loop.fake.called("mobile.terminal.scroll"),
            [{"surface_id": ONE, "delta_lines": -2, "col": 7, "row": 4}])

    def test_a_scroll_says_how_it_was_delivered_and_how_many_screens_were_out(self):
        loop = Loop(self, timing={"poll": 30, "list": 30, "renew": 30})
        loop.expect("inventory")
        loop.attach()
        shown = loop.expect("grid")
        reply = self.scroll(loop, 2)
        self.assertEqual((reply["delivery"], reply["after_seq"]), ("sent", shown["seq"]))
        loop.fake.cold.add(ONE)
        queued = self.scroll(loop, 3)
        self.assertEqual(queued["delivery"], "queued")
        self.assertEqual(queued["queued"], True)

    def test_caps_what_one_command_scrolls(self):
        loop = self.start()
        for number, (asked, sent) in enumerate([(1000, 10), (-1000, -10), (10, 10)], start=2):
            loop.assert_ok(self.scroll(loop, number, lines=asked))
            self.assertEqual(loop.fake.called("mobile.terminal.scroll")[-1]["delta_lines"], sent)

    def test_refuses_what_is_not_a_scroll(self):
        loop = self.start()
        bad = [{"lines": 0}, {"lines": 1.5}, {"lines": "2"}, {"lines": True}, {"column": -1},
               {"row": None}, {"column": 1.0}]
        for number, fields in enumerate(bad, start=2):
            self.assertEqual(self.scroll(loop, number, **fields)["error"]["code"], "invalid", fields)
        self.assertEqual(loop.fake.called("mobile.terminal.scroll"), [])

    def test_scrolls_only_while_the_program_reads_the_mouse(self):
        loop = self.start()
        quiet = [
            [], [mode(1049), mode(1007)], [mode(1000, on=False), mode(1002, on=False), mode(1003, on=False)],
            [mode(1000, ansi=True)], [mode(9), mode(1006)],
        ]
        for number, modes in enumerate(quiet, start=2):
            loop.fake.modes = modes
            self.assertEqual(self.scroll(loop, number)["error"]["code"], "no_mouse", modes)
        self.assertEqual(loop.fake.called("mobile.terminal.scroll"), [])
        for number, code in enumerate((1000, 1002, 1003), start=20):
            loop.fake.modes = [mode(code)]
            loop.assert_ok(self.scroll(loop, number))
        self.assertEqual(len(loop.fake.called("mobile.terminal.scroll")), 3)

    def test_tracking_turned_off_after_the_app_last_saw_it_scrolls_nothing(self):
        loop = Loop(self, timing={"poll": 30, "list": 30, "renew": 30})
        loop.expect("inventory")
        loop.attach()
        self.assertIn(mode(1000), loop.expect("grid")["grid"]["modes"])
        loop.fake.modes = [mode(1000, on=False)]
        self.assertEqual(self.scroll(loop, 2)["error"]["code"], "no_mouse")
        self.assertEqual(loop.fake.called("mobile.terminal.scroll"), [])

    def test_scrolls_only_the_alternate_screen(self):
        loop = self.start()
        loop.fake.active_screen = "primary"
        self.assertEqual(self.scroll(loop, 2)["error"]["code"], "no_mouse")
        self.assertEqual(loop.fake.called("mobile.terminal.scroll"), [])
        loop.fake.active_screen = "alternate"
        loop.assert_ok(self.scroll(loop, 3))

    def click(self, loop, identifier, **fields):
        command = dict({"column": 12, "row": 8}, **fields)
        loop.send(id=identifier, gen=1, cmd="click", surface_id=ONE, **command)
        return loop.result(identifier)

    def test_clicks_where_asked_on_either_screen(self):
        loop = self.start()
        loop.fake.cold.add(ONE)
        for number, screen in enumerate(("primary", "alternate"), start=2):
            loop.fake.active_screen = screen
            reply = self.click(loop, number)
            self.assertEqual(
                {key: reply[key] for key in reply if key not in ("t", "id", "now", "after_seq")},
                {"ok": True, "surface_id": ONE, "delivery": "queued", "queued": True}, screen)
        self.assertEqual(loop.fake.called("mobile.terminal.mouse"), [{"surface_id": ONE, "col": 12, "row": 8}] * 2)

    def test_clicks_only_while_the_program_reads_the_mouse(self):
        loop = self.start()
        for number, modes in enumerate(
                ([], [mode(1000, on=False)], [mode(1000, ansi=True)], [mode(1006), mode(9)]), start=2):
            loop.fake.modes = modes
            self.assertEqual(self.click(loop, number)["error"]["code"], "no_mouse", modes)
        for number, code in enumerate((1000, 1002, 1003), start=20):
            loop.fake.modes = [mode(code)]
            loop.assert_ok(self.click(loop, number))
        self.assertEqual(len(loop.fake.called("mobile.terminal.mouse")), 3)

    def test_refuses_what_is_not_a_cell(self):
        loop = self.start()
        for number, fields in enumerate(
                [{"column": -1}, {"row": -1}, {"column": 1.0}, {"row": "4"}, {"column": None}, {"row": True}], start=2):
            self.assertEqual(self.click(loop, number, **fields)["error"]["code"], "invalid", fields)
        self.assertEqual(loop.fake.called("mobile.terminal.mouse"), [])

    def test_a_click_takes_no_size_and_needs_the_attachment(self):
        loop = self.start()
        self.assertEqual(self.click(loop, 2, attachment=NOBODY)["error"]["code"], "not_attached")
        loop.assert_ok(self.click(loop, 3))
        time.sleep(0.3)
        self.assertIsNone(loop.size_held())
        self.assertEqual(list(Path(loop.fake.state.name).glob("claim-*")), [])

    def test_a_pane_that_shows_no_screen_is_not_scrolled(self):
        loop = self.start()
        loop.fake.without_grid.add(ONE)
        self.assertEqual(self.scroll(loop, 2)["error"]["code"], "no_mouse")
        self.assertEqual(loop.fake.called("mobile.terminal.scroll"), [])

    def test_a_scroll_needs_the_attachment_and_takes_no_size(self):
        loop = self.start()
        reply = self.scroll(loop, 2, attachment=NOBODY)
        self.assertEqual(reply["error"]["code"], "not_attached")
        loop.assert_ok(self.scroll(loop, 3))
        time.sleep(0.3)
        self.assertIsNone(loop.size_held())
        self.assertEqual(list(Path(loop.fake.state.name).glob("claim-*")), [])


class TypedBoostTests(unittest.TestCase):
    """Typed input and keys ask for the screen at once and then poll fast for a while, on that
    attachment only, never cutting short a longer boost already running. Drives `Loop.input` and
    `Loop.key` in process on a clock of its own, so `boost_until` and `poll_at` are read exactly."""

    BOOST_FOR = 0.6

    def setUp(self):
        self.namespace = {"__name__": "cmux_host_loop"}
        exec(compile(program(), "cmux_host_loop", "exec"), self.namespace)
        self.clock = 100.0
        self.namespace["time"] = type("Clock", (), {
            "monotonic": staticmethod(lambda: self.clock), "time": staticmethod(lambda: 0.0)})
        host_class = self.namespace["Loop"]
        self.host = host_class.__new__(host_class)
        self.one = self.attachment(ONE)
        self.two = self.attachment(TWO)
        self.two.boost_until = self.clock + 5.0
        self.calls = []
        self.host.__dict__.update(
            timing={"boost_for": self.BOOST_FOR}, attached={ONE: self.one, TWO: self.two}, key_sent_at={},
            fast_list_deadlines=[], list_at=math.inf, summaries_checked_at=0.0, statuses_checked_at=0.0,
            authorize=lambda attachment: None, still_wanted=lambda: None,
            attachment=lambda command: self.one,
            call=lambda method, params: self.calls.append((method, params)) or {})

    @staticmethod
    def attachment(surface):
        return type("Attachment", (), dict(
            surface=surface, participant="phone", screens=3, paused=False, forced=False,
            boost_until=0.0, poll_at=50.0))()

    def commands(self):
        return {
            "text": (self.host.input, {"text": "a"}, "mobile.terminal.input"),
            "paste": (self.host.input, {"text": "one\ntwo", "paste": True}, "mobile.terminal.paste"),
            "typed key": (self.host.key, {"key": "ctrl-m"}, "mobile.terminal.input"),
            "pressed key": (self.host.key, {"key": "up"}, "surface.send_key"),
        }

    def test_each_typed_command_polls_at_once_then_boosts_that_attachment_only(self):
        for name in self.commands():
            with self.subTest(name):
                self.setUp()
                send, command, method = self.commands()[name]
                send(command)
                self.assertEqual([called for called, _ in self.calls], [method])
                self.assertEqual(self.one.poll_at, 0.0)
                self.assertEqual(self.one.boost_until, self.clock + self.BOOST_FOR)
                self.assertEqual(self.two.boost_until, 0.0)

    def test_a_key_during_a_boost_extends_it_without_another_immediate_poll(self):
        self.one.boost_until = self.clock + 0.1
        self.one.poll_at = self.clock + 0.02
        self.host.key({"key": "left"})
        self.assertEqual(self.one.poll_at, self.clock + 0.02)
        self.assertEqual(self.one.boost_until, self.clock + self.BOOST_FOR)

    def test_a_key_never_shortens_a_longer_resize_boost(self):
        resize_boost = self.clock + 1.2
        self.one.boost_until = resize_boost
        self.host.input({"text": "a"})
        self.assertEqual(self.one.boost_until, resize_boost)


class WheelTests(unittest.TestCase):
    """One SGR wheel event a command, behind a gate that asks the pane itself, a reservation that
    paces every surface, and a deadline that holds through the gate's own replay."""

    def start(self, **timing):
        loop = Loop(self, timing=dict({"raw_wheel": True}, **timing))
        loop.expect("inventory")
        loop.attach()
        return loop

    def wheel(self, loop, identifier, **fields):
        command = dict({"direction": "up", "column": 7, "row": 4}, **fields)
        deadline = command.pop("deadline", None)
        extra = {} if deadline is None else {"deadline": deadline}
        loop.send(id=identifier, gen=1, cmd="wheel", surface_id=ONE, **command, **extra)
        return loop.result(identifier)

    def test_sends_one_sgr_event_at_a_one_based_cell_and_says_how_it_went(self):
        loop = self.start(wheel_gap=0.0)
        loop.expect("grid")
        up = self.wheel(loop, 2, direction="up")
        down = self.wheel(loop, 3, direction="down", column=0, row=0)
        for reply in (up, down):
            loop.assert_ok(reply)
        self.assertEqual(
            [call["text"] for call in loop.fake.called("mobile.terminal.input")],
            ["\x1b[<64;8;5M", "\x1b[<65;1;1M"])
        self.assertEqual(
            {call["client_id"] for call in loop.fake.called("mobile.terminal.input")}, {loop.participant()})
        self.assertEqual((up["delivery"], up["surface_id"]), ("sent", ONE))
        self.assertNotIn("wheel_seq", up)
        self.assertIsInstance(up["after_seq"], int)

    def test_stays_off_until_the_queuing_check_is_in_and_says_so_before_any_gesture(self):
        loop = Loop(self)
        self.assertIs(loop.expect("inventory")["wheel"], False)
        loop.attach()
        self.assertEqual(self.wheel(loop, 2)["error"]["code"], "unavailable")
        self.assertEqual(loop.fake.called("mobile.terminal.input"), [])
        on = Loop(self, timing={"raw_wheel": True})
        self.assertIs(on.expect("inventory")["wheel"], True)

    def test_refuses_what_is_not_a_wheel(self):
        loop = self.start(wheel_gap=0.0)
        bad = [{"direction": "sideways"}, {"direction": None}, {"column": -1}, {"row": 1.5}, {"column": "3"}]
        for number, fields in enumerate(bad, start=2):
            self.assertEqual(self.wheel(loop, number, **fields)["error"]["code"], "invalid", fields)
        self.assertEqual(loop.fake.called("mobile.terminal.input"), [])

    def test_a_cell_outside_the_pane_as_it_is_now_is_refused(self):
        loop = self.start(wheel_gap=0.0)
        columns, rows = 80, 24
        for number, cell in enumerate([{"column": columns}, {"row": rows}], start=2):
            self.assertEqual(self.wheel(loop, number, **cell)["error"]["code"], "invalid", cell)
        loop.assert_ok(self.wheel(loop, 9, column=columns - 1, row=rows - 1))

    def test_the_gate_reads_the_pane_each_time_and_splits_fallback_from_refusal(self):
        loop = self.start(wheel_gap=0.0)
        fallback = [[mode(1000)], [mode(1002), mode(1006, on=False)], [mode(1003), mode(1006, ansi=True)]]
        refused = [[], [mode(1006)], [mode(1000, on=False), mode(1006)], [mode(1000, ansi=True), mode(1006)],
                   [mode(9), mode(1006)]]
        number = 2
        for modes in fallback:
            loop.fake.modes = modes
            self.assertEqual(self.wheel(loop, number)["error"]["code"], "no_sgr", modes)
            number += 1
        for modes in refused:
            loop.fake.modes = modes
            self.assertEqual(self.wheel(loop, number)["error"]["code"], "no_mouse", modes)
            number += 1
        self.assertEqual(loop.fake.called("mobile.terminal.input"), [])
        loop.fake.modes = [mode(1002), mode(1006)]
        loop.assert_ok(self.wheel(loop, number))
        # Tracking gone after that good wheel: the next one reads it fresh and sends nothing.
        loop.fake.modes = [mode(1002, on=False), mode(1006)]
        self.assertEqual(self.wheel(loop, number + 1)["error"]["code"], "no_mouse")
        self.assertEqual(len(loop.fake.called("mobile.terminal.input")), 1)

    def test_only_the_alternate_screen_and_only_an_anchor_cmux_echoed(self):
        loop = self.start(wheel_gap=0.0)
        loop.fake.active_screen = "primary"
        self.assertEqual(self.wheel(loop, 2)["error"]["code"], "no_mouse")
        loop.fake.active_screen = "alternate"
        loop.fake.ignores_anchor = True
        self.assertEqual(self.wheel(loop, 3)["error"]["code"], "no_mouse")
        self.assertEqual(loop.fake.called("mobile.terminal.input"), [])
        loop.fake.ignores_anchor = False
        loop.assert_ok(self.wheel(loop, 4))
        replays = [call for call in loop.fake.called("mobile.terminal.replay") if call.get("anchor") == "screen"]
        self.assertTrue(replays)

    def test_a_wheel_less_than_the_gap_after_the_last_attempt_is_paced_either_way(self):
        loop = self.start(wheel_gap=0.3)
        loop.assert_ok(self.wheel(loop, 2, direction="up"))
        self.assertEqual(self.wheel(loop, 3, direction="down")["error"]["code"], "paced")
        self.assertEqual(len(loop.fake.called("mobile.terminal.input")), 1)
        time.sleep(0.35)
        loop.assert_ok(self.wheel(loop, 4, direction="down"))
        self.assertEqual(len(loop.fake.called("mobile.terminal.input")), 2)

    def test_an_attempt_whose_answer_was_lost_still_paces_the_next_wheel_from_any_loop(self):
        loop = self.start(wheel_gap=30.0)
        loop.fake.cut.add("mobile.terminal.input")
        self.assertEqual(self.wheel(loop, 2)["error"]["code"], "unknown_delivery")
        loop.fake.cut.clear()
        other = Loop(self, fake=loop.fake, timing={"raw_wheel": True, "wheel_gap": 30.0})
        other.expect("inventory")
        other.attach()
        self.assertEqual(self.wheel(other, 2)["error"]["code"], "paced")

    def test_a_queued_answer_is_passed_on_and_still_paces(self):
        loop = self.start(wheel_gap=0.3)
        loop.fake.cold.add(ONE)
        reply = self.wheel(loop, 2)
        self.assertEqual(reply["delivery"], "queued")
        self.assertEqual(self.wheel(loop, 3)["error"]["code"], "paced")

    def test_the_floor_holds_across_loops_and_reattaches_on_one_surface(self):
        # Longer than the second loop can take to start.
        loop = self.start(wheel_gap=60.0)
        loop.assert_ok(self.wheel(loop, 2))
        other = Loop(self, fake=loop.fake, timing={"raw_wheel": True, "wheel_gap": 60.0})
        other.expect("inventory")
        other.attach()
        self.assertEqual(self.wheel(other, 2)["error"]["code"], "paced")
        self.assertEqual(len(loop.fake.called("mobile.terminal.input")), 1)

    def test_the_viewer_is_checked_first_then_the_pane_is_read_then_the_input_goes(self):
        loop = self.start(wheel_gap=0.0, poll=30.0, list=30.0, renew=30.0)
        loop.expect("grid")
        loop.fake.calls.clear()
        loop.assert_ok(self.wheel(loop, 2))
        methods = [name for name, _ in loop.fake.calls]
        sent = methods.index("mobile.terminal.input")
        self.assertEqual(methods[sent - 2:sent], ["mobile.terminal.viewport", "mobile.terminal.replay"])

    def test_a_deadline_that_passes_during_the_gates_replay_sends_nothing(self):
        loop = self.start(wheel_gap=0.0)
        loop.fake.slow["mobile.terminal.replay"] = 0.3
        reply = self.wheel(loop, 2, deadline=host_now() + 0.15)
        self.assertEqual(reply["error"]["code"], "expired")
        self.assertEqual(loop.fake.called("mobile.terminal.input"), [])

    def test_a_viewer_the_mac_disconnected_during_the_gate_sends_nothing_and_the_loop_lives(self):
        # Slow polls, so it is the wheel's own viewer check that finds out.
        loop = self.start(wheel_gap=0.0, poll=30.0, renew=30.0, list=30.0)
        loop.expect("grid")
        loop.fake.revoked.add((ONE, loop.participant()))
        self.assertEqual(self.wheel(loop, 2)["error"]["code"], "revoked")
        self.assertEqual(loop.fake.called("mobile.terminal.input"), [])
        self.assertIsNone(loop.process.poll())

    def test_a_wheel_gets_a_replay_and_faster_polling_for_a_while_on_that_attachment_only(self):
        loop = self.start(wheel_gap=0.0, poll=30.0, boost_gap=0.03, boost_for=0.3)
        loop.expect("grid")
        before = len(loop.fake.called("mobile.terminal.replay"))
        loop.assert_ok(self.wheel(loop, 2))
        time.sleep(0.2)
        during = len(loop.fake.called("mobile.terminal.replay")) - before
        self.assertGreaterEqual(during, 4)
        time.sleep(0.4)
        after = len(loop.fake.called("mobile.terminal.replay"))
        time.sleep(0.2)
        self.assertEqual(len(loop.fake.called("mobile.terminal.replay")), after)

    def test_a_legacy_scroll_boosts_the_same_way(self):
        loop = self.start(poll=30.0, boost_gap=0.03, boost_for=0.3)
        loop.expect("grid")
        before = len(loop.fake.called("mobile.terminal.replay"))
        loop.send(id=2, gen=1, cmd="scroll", surface_id=ONE, lines=1, column=7, row=4)
        loop.assert_ok(loop.result(2))
        time.sleep(0.2)
        self.assertGreaterEqual(len(loop.fake.called("mobile.terminal.replay")) - before, 4)

    def test_a_key_that_arrives_during_a_wheel_is_answered_before_the_next_poll(self):
        loop = self.start(wheel_gap=0.0, poll=0.02, boost_gap=0.03, boost_for=1.0)
        loop.attach(TWO, identifier=30)
        loop.expect("grid")
        loop.fake.calls.clear()
        loop.fake.slow["mobile.terminal.input"] = 0.15
        loop.send(id=2, gen=1, cmd="wheel", surface_id=ONE, direction="up", column=1, row=1)
        time.sleep(0.05)
        loop.send(id=3, gen=1, cmd="key", surface_id=ONE, key="up")
        loop.assert_ok(loop.result(2))
        loop.assert_ok(loop.result(3))
        names = [name for name, _ in loop.fake.calls]
        after_wheel = names.index("mobile.terminal.input")
        key = [index for index, name in enumerate(names) if name == "surface.send_key"][0]
        polls_between = [name for name in names[after_wheel + 1:key] if name == "mobile.terminal.replay"]
        self.assertEqual(polls_between, [])

    def test_a_throttled_change_is_published_later_and_a_settle_is_never_held(self):
        loop = self.start(wheel_gap=0.0, poll=0.02, boost_gap=0.02, boost_for=1.0, boost_emit=0.3)
        loop.expect("grid")
        loop.assert_ok(self.wheel(loop, 2))
        loop.fake.screens[ONE] = "one"
        first = loop.expect("grid")
        loop.fake.screens[ONE] = "two"
        started = time.monotonic()
        second = loop.expect("grid", timeout=2.0)
        self.assertEqual(second["grid"]["row_spans"][0]["text"], "two")
        self.assertGreaterEqual(time.monotonic() - started, 0.2)
        loop.fake.screens[ONE] = "three"
        loop.send(id=3, gen=1, cmd="settle", surface_id=ONE)
        loop.assert_ok(loop.result(3))
        self.assertEqual(loop.expect("grid", timeout=0.2)["grid"]["row_spans"][0]["text"], "three")
        self.assertEqual(first["grid"]["row_spans"][0]["text"], "one")


class TraceTests(unittest.TestCase):
    """The recorded-grid traces a phone-side player replays: current, causal and fenced."""

    directory = ROOT / "plugin/test-vectors/cmux-scroll-traces"

    def traces(self):
        files = sorted(self.directory.glob("*.jsonl"))
        self.assertGreaterEqual(len(files), 9)
        return {path.stem: [json.loads(line) for line in path.read_text().splitlines()] for path in files}

    def test_the_files_are_what_the_generator_writes(self):
        script = ROOT / "scripts/cmux-scroll-trace.py"
        result = subprocess.run([SYSTEM_PYTHON, "-I", str(script), "--check"], capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_each_trace_runs_in_time_and_numbers_its_grids_from_one(self):
        for name, events in self.traces().items():
            self.assertEqual(events[0]["t"], "header", name)
            self.assertEqual(events[0]["name"], name)
            body = events[1:]
            self.assertEqual([event["at"] for event in body], sorted(event["at"] for event in body), name)
            grids = [event for event in body if event["t"] == "grid"]
            self.assertEqual([grid["seq"] for grid in grids], list(range(1, len(grids) + 1)), name)
            for first, second in zip(grids, grids[1:]):
                self.assertNotEqual(first["grid"], second["grid"], name)
                self.assertLess(first["emitted"], second["emitted"] + 1, name)

    def test_after_seq_is_the_number_of_grids_emitted_when_the_wheel_was_sent(self):
        for name, events in self.traces().items():
            grids = [event for event in events if event["t"] == "grid"]
            for wheel in (event for event in events if event["t"] == "wheel"):
                self.assertLessEqual(wheel["sent"], wheel["dispatched"], name)
                self.assertLessEqual(wheel["dispatched"], wheel["at"], name)
                if "delivery" in wheel["reply"]:
                    emitted = sum(1 for grid in grids if grid["emitted"] <= wheel["dispatched"])
                    self.assertEqual(wheel["reply"]["after_seq"], emitted, (name, wheel["wheel_seq"]))

    def test_the_cases_a_player_must_meet_are_there(self):
        traces = self.traces()
        for name in ("duplicate-rows", "first-paint-730", "unrelated-redraw", "omitted-frames",
                     "late-paint-after-cancel", "queued", "zero-overscan-reverse", "quiet-pane", "plain",
                     "pre-dispatch-grid-late"):
            self.assertIn(name, traces)
        first = [event for event in traces["first-paint-730"] if event["t"] == "grid"][1]
        self.assertGreaterEqual(first["at"], 730)
        late = traces["late-paint-after-cancel"]
        cancel = next(event["at"] for event in late if event["t"] == "mark")
        self.assertTrue(any(event["t"] == "grid" and event["at"] > cancel and event["seq"] > 1 for event in late))
        self.assertEqual(
            [event["reply"]["delivery"] for event in traces["queued"] if event["t"] == "wheel"], ["sent", "queued"])
        self.assertEqual([event for event in traces["quiet-pane"] if event["t"] == "grid"][1:], [])
        late = traces["pre-dispatch-grid-late"]
        wheel = next(event for event in late if event["t"] == "wheel")
        arrived = [event for event in late if event["t"] == "grid" and event["at"] > wheel["sent"] and event["seq"] > 1]
        self.assertTrue(arrived)
        self.assertLessEqual(arrived[0]["seq"], wheel["reply"]["after_seq"])
        self.assertLess(arrived[0]["emitted"], wheel["dispatched"])


class DisconnectedViewerTests(unittest.TestCase):
    """A disconnect on the Mac stands until the user reopens, whoever hears of it first."""

    QUIET = {"poll": 30, "list": 30, "renew": 30}

    def start(self, **options):
        options.setdefault("timing", self.QUIET)
        options.setdefault("plan", ("up", "up"))
        loop = Loop(self, **options)
        loop.expect("inventory")
        loop.attach()
        loop.send(id=2, gen=1, cmd="viewport", surface_id=ONE, columns=50, rows=30)
        loop.assert_ok(loop.result(2))
        until(lambda: loop.size_held() == (50, 30), what="size")
        return loop

    def disconnect(self, loop, participant=None):
        loop.fake.disconnect_on_mac(ONE, participant or loop.participant())

    def command(self, loop, identifier, **fields):
        loop.send(id=identifier, gen=1, surface_id=ONE, **fields)
        return loop.result(identifier)

    def assert_refused(self, loop, identifier=50):
        reply = self.command(loop, identifier, cmd="attach")
        self.assertEqual((reply["ok"], reply.get("error", {}).get("code")), (False, "revoked"), reply)

    def revocation(self, loop):
        return Path(loop.fake.state.name) / ("revoked-%s-%s" % (loop.client, ONE))

    def revocations(self, loop):
        return [e["attachment"] for e in loop.seen if e["t"] == "detached" and e["reason"] == "revoked"]

    def later(self, loop):
        later = Loop(self, fake=loop.fake, client=loop.client, timing=self.QUIET)
        later.expect("inventory")
        return later

    def test_heard_of_while_detaching(self):
        loop = self.start()
        self.disconnect(loop)
        loop.assert_ok(self.command(loop, 3, cmd="detach"))
        self.assertTrue(self.revocation(loop).exists())
        self.assert_refused(loop)

    def test_heard_of_while_attaching_again(self):
        loop = self.start()
        self.disconnect(loop)
        self.assert_refused(loop)
        self.assertEqual(self.revocations(loop), [loop.attachments[ONE]])

    def test_heard_of_while_leaving(self):
        loop = self.start()
        self.disconnect(loop)
        loop.process.stdin.close()
        self.assertEqual(loop.wait_exit(), 0)
        self.assertTrue(self.revocation(loop).exists())
        self.assert_refused(self.later(loop))

    def test_heard_of_while_clearing_what_an_earlier_exec_left(self):
        loop = self.start(timing=dict(self.QUIET, guard=[3.0]))
        old = loop.attachments[ONE]
        self.disconnect(loop)
        loop.process.kill()
        loop.process.wait()
        later = self.later(loop)
        later.assert_ok(self.command(later, 3, cmd="clear_viewport", attachment=old))
        self.assertTrue(self.revocation(loop).exists())
        self.assert_refused(later)

    def test_nobody_heard_of_it_before_the_next_exec_attaches(self):
        loop = self.start(timing=dict(self.QUIET, guard=[3.0]))
        self.disconnect(loop)
        loop.process.kill()
        loop.process.wait()
        self.assertFalse(self.revocation(loop).exists())
        self.assert_refused(self.later(loop))

    def test_heard_of_by_the_watcher(self):
        loop = self.start(timing=dict(self.QUIET, guard=[0.2]))
        self.disconnect(loop)
        loop.process.kill()
        loop.process.wait()
        until(self.revocation(loop).exists, what="revocation")

    def test_of_a_size_that_outlived_its_attachment_ends_the_one_that_replaced_it(self):
        loop = self.start()
        old, held = loop.attachments[ONE], loop.participant()
        loop.fake.errors["mobile.terminal.viewport"] = ("internal_error", "not now")
        self.assertIs(self.command(loop, 3, cmd="detach")["released"], False)
        loop.fake.errors.clear()
        loop.attach(identifier=4)
        loop.send(id=5, gen=1, cmd="viewport", surface_id=ONE, columns=60, rows=20)
        loop.assert_ok(loop.result(5))
        until(lambda: loop.size_held() == (60, 20), what="new size")
        current = loop.participant()
        self.disconnect(loop, held)
        loop.assert_ok(self.command(loop, 6, cmd="clear_viewport", attachment=old))
        self.assertEqual(self.revocations(loop), [loop.attachments[ONE]])
        until(lambda: current not in loop.fake.viewports[ONE], what="current size released")
        self.assert_refused(loop)

    def test_no_screen_follows_a_disconnect_found_while_yielding_the_size(self):
        loop = self.start(timing={"renew": 30, "list": 30})
        loop.fake.screen_after_refusal = "after the disconnect"
        self.disconnect(loop)
        Path(loop.fake.state.name, "claim-" + ONE).write_text("another viewer")
        loop.expect("detached", surface_id=ONE, reason="revoked")
        loop.none("grid")

    def test_an_attach_gives_back_and_forgets_what_a_killed_exec_left(self):
        loop = self.start(timing=dict(self.QUIET, guard=[3.0]))
        loop.process.kill()
        loop.process.wait()
        later = self.later(loop)
        later.assert_ok(self.command(later, 3, cmd="attach"))
        self.assertEqual(list(Path(loop.fake.state.name).glob("sized-*")), [])
        self.assertIsNone(loop.fake.pane_size())

    def test_a_disconnected_size_is_not_named_again_before_cmux_is_asked(self):
        loop = self.start(timing=dict(self.QUIET, guard=[3.0]))
        old, participant = loop.attachments[ONE], loop.participant()
        self.disconnect(loop)
        loop.process.kill()
        loop.process.wait()
        later = self.later(loop)
        before = len(loop.fake.calls)
        later.assert_ok(self.command(later, 3, cmd="clear_viewport", attachment=old))
        self.assertEqual(
            [p for _, p in loop.fake.calls[before:]
             if p.get("client_id") == participant and "viewport_columns" in p], [])
        self.assertTrue(self.revocation(loop).exists())

    def test_clearing_a_size_known_to_be_gone_asks_nothing(self):
        loop = self.start()
        old, participant = loop.attachments[ONE], loop.participant()
        loop.assert_ok(self.command(loop, 3, cmd="detach"))
        before = len(loop.fake.calls)
        loop.assert_ok(self.command(loop, 4, cmd="clear_viewport", attachment=old))
        self.assertEqual([m for m, p in loop.fake.calls[before:] if p.get("client_id") == participant], [])

    def test_one_clients_name_never_takes_in_anothers(self):
        longer = Loop(self, client="phone-2", timing=self.QUIET)
        longer.expect("inventory")
        longer.attach()
        longer.assert_ok(self.command(longer, 2, cmd="viewport", columns=50, rows=30))
        until(lambda: longer.size_held() == (50, 30), what="size")
        shorter = Loop(self, fake=longer.fake, client="phone", timing=self.QUIET)
        shorter.expect("inventory")
        for number, fields in ((3, {}), (4, {"reopen": True})):
            shorter.assert_ok(self.command(shorter, number, cmd="attach", **fields))
            self.assertEqual(longer.size_held(), (50, 30), fields)
            self.assertEqual(len(list(Path(longer.fake.state.name).glob("sized-*"))), 1, fields)

    def test_reopening_forgives_what_came_before_it(self):
        loop = self.start()
        old = loop.attachments[ONE]
        self.disconnect(loop)
        self.assert_refused(loop, 3)
        reply = self.command(loop, 4, cmd="attach", reopen=True)
        loop.assert_ok(reply)
        loop.attachments[ONE] = reply["attachment"]
        loop.assert_ok(self.command(loop, 5, cmd="clear_viewport", attachment=old))
        loop.assert_ok(self.command(loop, 6, cmd="input", text="a"))
        loop.assert_ok(self.command(loop, 7, cmd="attach"))

    def test_a_size_cleared_in_time_cannot_be_held_against_the_next(self):
        loop = self.start()
        loop.assert_ok(self.command(loop, 3, cmd="detach"))
        self.assertEqual(list(Path(loop.fake.state.name).glob("sized-*")), [])

    def test_an_attach_that_cannot_ask_about_an_earlier_size_is_refused(self):
        loop = self.start()
        loop.fake.errors["mobile.terminal.viewport"] = ("internal_error", "not now")
        self.assertEqual(self.command(loop, 3, cmd="attach")["error"]["code"], "internal_error")


class ReplacedExecTests(unittest.TestCase):
    """Two loops of one phone in this process, stepped by hand: the first has been replaced and
    has not noticed yet."""

    def setUp(self):
        self.fake = FakeCmux()
        self.addCleanup(self.fake.discard)
        self.namespace = {"__name__": "cmux_host_loop"}
        exec(compile(program(), "cmux_host_loop", "exec"), self.namespace)

    def start(self):
        ours, theirs = socket.socketpair()
        self.fake.serve(ours)
        readable, writable = os.pipe()
        for descriptor in (readable, writable):
            self.addCleanup(os.close, descriptor)
        self.addCleanup(theirs.close)
        namespace = self.namespace
        loop = namespace["Loop"](
            lambda: (theirs, "/fake"), lambda: "", lambda: "", "phone", dict(namespace["TIMING"], **TIMING),
            namespace["Output"](writable), namespace["State"](self.fake.state.name), 0)
        loop.start_guard = lambda: None
        loop.deadline = float("inf")
        loop.claim_execution()
        loop.connect()
        return loop

    def sized(self):
        loop = self.start()
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 50, "rows": 30, "take": True})
        loop.poll(ONE)
        return loop, loop.attached[ONE]

    def due(self, loop):
        attachment = loop.attached[ONE]
        attachment.check_at = attachment.renew_at = 0.0
        loop.poll(ONE)

    def renewals(self):
        return sum("viewport_columns" in p for p in self.fake.called("mobile.terminal.replay"))

    def test_it_renews_nothing_and_goes(self):
        first, _ = self.sized()
        self.start()
        before = self.renewals()
        self.due(first)
        self.assertEqual((self.renewals() - before, first.stopping), (0, True))

    def test_omp_surface_never_receives_synthetic_width_nudge(self):
        loop = self.start()
        hex_id = "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee"
        loop.omp_surfaces.add(hex_id.upper())
        self.assertTrue(loop.is_omp_surface(hex_id))
        self.assertTrue(loop.is_omp_surface(hex_id.upper()))
        loop.omp_surfaces.add(ONE)
        self.fake.active_screen = "primary"
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        attachment = loop.attached[ONE]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 80, "rows": 33, "take": True})
        target_id = "mobile:" + attachment.participant
        priority_state = {
            "size_state": {
                "participants": [{"id": target_id, "priority_key": target_id, "counts": True, "effective_counts": True}],
                "policy": {"mode": "priority", "priority": [target_id]},
            }
        }

        def poll_mismatched(result, screen, columns, rows, stalled_for):
            attachment.size_changed_at = time.monotonic() - stalled_for
            loop.promote_mobile_size_policy(
                ONE, attachment, result, {"active_screen": screen, "columns": columns, "rows": rows}, time.monotonic()
            )

        # A stall in height alone or in width gets ONE row-only nudge, never cols-1, whether cmux
        # reports no size_state or a priority already held.
        for screen in ("primary", "alternate"):
            for result in ({}, priority_state):
                for columns, rows in ((80, 11), (60, 33)):
                    with self.subTest(screen=screen, held=result is priority_state, got=(columns, rows)):
                        attachment.policy_set = result is priority_state
                        attachment.size = (80, 33)
                        attachment.nudge_target = None
                        attachment.mismatch_nudges = 0
                        poll_mismatched(result, screen, columns, rows, stalled_for=1.5)
                        self.assertEqual((attachment.size, attachment.mismatch_nudges), ((80, 33), 0))
                        poll_mismatched(result, screen, columns, rows, stalled_for=5.0)
                        self.assertEqual(attachment.size, (80, 32))
                        self.assertEqual(attachment.nudge_target, (80, 33))
                        self.assertEqual(attachment.mismatch_nudges, 1)
                        # The exact size is back and cmux still sits on the old grid: no second nudge.
                        attachment.size, attachment.nudge_target = (80, 33), None
                        poll_mismatched(result, screen, columns, rows, stalled_for=5.0)
                        self.assertEqual((attachment.size, attachment.mismatch_nudges), ((80, 33), 1))

    def test_vertical_only_alternate_growth_applies_target_directly_and_recovers_on_stall(self):
        loop = self.start()
        self.fake.active_screen = "alternate"
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 80, "rows": 11, "take": True})
        loop.poll(ONE)
        attachment = loop.attached[ONE]
        self.assertEqual(attachment.last_alt_size, (80, 11))
        self.assertIsNone(attachment.nudge_target)

        # Keyboard dismissal: rows grow 11 -> 33 with unchanged columns (80).
        # Must apply exact target directly (no eager cols-1 double resize).
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 80, "rows": 33, "take": False})
        self.assertEqual(attachment.size, (80, 33))
        self.assertIsNone(attachment.nudge_target)

        # If cmux immediately returns the old row count before the 1.2s stall window, do NOT nudge yet.
        loop.promote_mobile_size_policy(
            ONE, attachment, {}, {"active_screen": "alternate", "columns": 80, "rows": 11}, time.monotonic()
        )
        self.assertEqual(attachment.size, (80, 33))
        self.assertIsNone(attachment.nudge_target)

        # Only after stalling >= 1.2s does promote_mobile_size_policy arm the recovery nudge.
        attachment.size_changed_at = time.monotonic() - 1.5
        loop.promote_mobile_size_policy(
            ONE, attachment, {}, {"active_screen": "alternate", "columns": 80, "rows": 11}, time.monotonic()
        )
        self.assertEqual(attachment.size, (79, 33))
        self.assertEqual(attachment.nudge_target, (80, 33))
        loop.poll(ONE)
        self.assertIsNotNone(attachment.nudge_restore_at)

        # A convergence retry asking for (80, 33) during the settle window preserves the nudge.
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 80, "rows": 33, "take": False})
        self.assertEqual(attachment.size, (79, 33))
        self.assertEqual(attachment.nudge_target, (80, 33))

        # Once the settle window elapses, poll restores the exact (80, 33) size.
        attachment.nudge_restore_at = 0.0
        loop.poll(ONE)
        self.assertEqual(attachment.size, (80, 33))
        self.assertIsNone(attachment.nudge_target)
        self.assertEqual(attachment.last_alt_size, (80, 33))

        # Shrinking (keyboard up: 33 -> 11) must NOT nudge.
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 80, "rows": 11, "take": False})
        self.assertEqual(attachment.size, (80, 11))
        self.assertIsNone(attachment.nudge_target)

        # Primary screen vertical growth must NOT nudge.
        self.fake.active_screen = "primary"
        loop.poll(ONE)
        self.assertIsNone(attachment.last_alt_size)
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 80, "rows": 33, "take": False})
        self.assertEqual(attachment.size, (80, 33))
        self.assertIsNone(attachment.nudge_target)

    def test_duplicate_viewport_for_same_target_preserves_stall_timer(self):
        loop = self.start()
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 120, "rows": 40, "take": True})
        attachment = loop.attached[ONE]
        earlier = attachment.size_changed_at - 1.5
        attachment.size_changed_at = earlier
        attachment.mismatch_nudges = 1

        # A convergence retry for the exact same size must keep size_changed_at and mismatch_nudges
        # intact so promote_mobile_size_policy's 1.2s recovery nudge is never starved.
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 120, "rows": 40, "take": False})
        self.assertEqual(attachment.size_changed_at, earlier)
        self.assertEqual(attachment.mismatch_nudges, 1)

    def test_taking_the_same_size_again_keeps_the_policy_and_rearms_the_nudge(self):
        loop = self.start()
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 120, "rows": 40, "take": True})
        loop.poll(ONE)
        attachment = loop.attached[ONE]
        stalled_since = attachment.size_changed_at = time.monotonic() - 30.0
        attachment.mismatch_nudges = 4
        attachment.policy_set = True
        calls_before = len(self.fake.calls)

        reply = loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 120, "rows": 40, "take": True})
        self.assertEqual(attachment.size, (120, 40))
        self.assertTrue(attachment.policy_set)
        self.assertEqual(attachment.size_changed_at, stalled_since)
        self.assertEqual((attachment.mismatch_nudges, attachment.renew_at), (0, 0.0))
        self.assertTrue(reply["policy_set"])
        self.assertFalse(reply["nudges_exhausted"])
        released = [(method, params) for method, params in self.fake.calls[calls_before:]
                    if (method == "terminal.size_policy.set" and params.get("policy", {}).get("mode") == "smallest")
                    or params.get("clear")]
        self.assertEqual(released, [])
        reapplied = [(method, params) for method, params in self.fake.calls[calls_before:]
                     if method == "terminal.size_policy.set" and params.get("policy", {}).get("mode") == "priority"]
        self.assertEqual(len(reapplied), 1)
        counts_reapplied = [params for method, params in self.fake.calls[calls_before:]
                            if method == "terminal.size_counts.set" and params.get("counts") is True]
        self.assertEqual(len(counts_reapplied), 1)

        loop.promote_mobile_size_policy(
            ONE, attachment, {}, {"active_screen": "alternate", "columns": 120, "rows": 24}, time.monotonic()
        )
        self.assertEqual((attachment.size, attachment.nudge_target), ((119, 40), (120, 40)))

    def test_noop_viewport_retry_does_not_extend_boost_until_and_reports_clamped(self):
        loop = self.start()
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": True})
        attachment = loop.attached[ONE]
        attachment.policy_set = True
        attachment.last_grid_size = (81, 33)
        attachment.mismatch_nudges = 4
        attachment.boost_until = 1.0

        # Duplicate non-take retry before 6s preserves stall clock, exhausted budget, and boost_until.
        recent_clock = attachment.size_changed_at
        reply_recent = loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": False})
        self.assertEqual(attachment.boost_until, 1.0)
        self.assertEqual(attachment.size_changed_at, recent_clock)
        self.assertEqual(attachment.mismatch_nudges, 4)
        self.assertTrue(reply_recent["policy_set"])
        self.assertTrue(reply_recent["clamped"])
        self.assertTrue(reply_recent["nudges_exhausted"])
        self.assertEqual(reply_recent["server_size"], [81, 33])

        # Late duplicate non-take retry past 6s must also preserve stall clock, exhausted budget, and boost_until.
        aged_clock = attachment.size_changed_at = time.monotonic() - 6.5
        reply_late = loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": False})
        self.assertEqual(attachment.boost_until, 1.0)
        self.assertEqual(attachment.size_changed_at, aged_clock)
        self.assertEqual(attachment.mismatch_nudges, 4)
        self.assertTrue(reply_late["policy_set"])
        self.assertTrue(reply_late["clamped"])
        self.assertTrue(reply_late["nudges_exhausted"])

    def test_reapply_policy_propagates_disconnect_and_clears_policy_set_on_refusal(self):
        loop = self.start()
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": True})
        attachment = loop.attached[ONE]
        attachment.policy_set = True

        # Non-disconnect refusal (busy) invalidates cached policy_set accurately.
        self.fake.errors["terminal.size_policy.set"] = ("busy", "cmux busy")
        reply = loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": True})
        self.assertFalse(reply["policy_set"])
        self.assertFalse(attachment.policy_set)
        self.fake.errors.pop("terminal.size_policy.set", None)

        # Socket cut on terminal.size_policy.set propagates Failure instead of returning ok=True/policy_set=True.
        attachment.policy_set = True
        self.fake.cut = "terminal.size_policy.set"
        with self.assertRaises(self.namespace["Failure"]) as ctx:
            loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": True})
        self.assertEqual(ctx.exception.code, "unknown_delivery")
        self.assertFalse(attachment.policy_set)

    def test_reapply_policy_emits_alive_between_slow_rpcs_and_honors_deadline(self):
        loop = self.start()
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": True})
        timeline = []
        original_emit = loop.emit
        original_call = loop.call

        def capture_emit(kind, **fields):
            timeline.append(("emit", kind))
            return original_emit(kind, **fields)

        def capture_call(method, params):
            result = original_call(method, params)
            timeline.append(("rpc", method))
            return result

        loop.emit = capture_emit
        loop.call = capture_call
        self.fake.slow["mobile.terminal.viewport"] = 0.08
        self.fake.slow["terminal.size_counts.set"] = 0.08
        self.fake.slow["terminal.size_policy.set"] = 0.08
        loop.deadline = host_now() + 5.0
        reply = loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": True})
        self.assertTrue(reply["policy_set"])
        # Exact ordering: authorize -> alive -> size_counts.set -> alive -> size_policy.set.
        self.assertEqual(
            timeline,
            [
                ("rpc", "mobile.terminal.viewport"),
                ("emit", "alive"),
                ("rpc", "terminal.size_counts.set"),
                ("emit", "alive"),
                ("rpc", "terminal.size_policy.set"),
            ],
        )

        # If deadline expires during the first slow RPC, abort before starting size_policy.set.
        calls_before = len(self.fake.called("terminal.size_policy.set"))
        loop.deadline = host_now() + 0.12
        with self.assertRaises(self.namespace["Failure"]) as ctx:
            loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": True})
        self.assertEqual(ctx.exception.code, "expired")
        self.assertEqual(len(self.fake.called("terminal.size_policy.set")), calls_before)

        # If policy_lock contention outlasts the command deadline, recheck after acquiring the
        # lock and raise expired without calling terminal.size_policy.set.
        self.fake.slow.clear()
        calls_before = len(self.fake.called("terminal.size_policy.set"))
        lock_acquired = threading.Event()
        release_lock = threading.Event()

        def hold_policy_lock():
            with loop.state.policy_lock(ONE):
                lock_acquired.set()
                release_lock.wait(2.0)

        holder = threading.Thread(target=hold_policy_lock)
        holder.start()
        try:
            self.assertTrue(lock_acquired.wait(2.0))
            timer = threading.Timer(0.18, release_lock.set)
            timer.start()
            loop.deadline = host_now() + 0.06
            with self.assertRaises(self.namespace["Failure"]) as ctx:
                loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": True})
            self.assertEqual(ctx.exception.code, "expired")
            self.assertEqual(len(self.fake.called("terminal.size_policy.set")), calls_before)
            timer.cancel()
        finally:
            release_lock.set()
            holder.join(timeout=2.0)

    def test_repeated_take_then_clear_before_first_poll_restores_priority_policy(self):
        loop = self.start()
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": True})
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": True})
        key = (ONE, loop.attached[ONE].participant)
        self.assertIn(key, loop.held)
        self.assertIn(key, loop.policy_held)

        loop.clear_viewport({"surface_id": ONE, "attachment": identifier})
        self.assertNotIn(key, loop.held)
        self.assertNotIn(key, loop.policy_held)
        self.assertEqual(len(self.policy_resets()), 1)

    def test_clear_viewport_restore_uses_zero_scrollback_and_emits_alive_heartbeat(self):
        loop = self.start()
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 39, "take": True})
        emitted = []
        original_emit = loop.emit

        def capture_emit(kind, **fields):
            emitted.append(kind)
            return original_emit(kind, **fields)

        loop.emit = capture_emit
        # Make the claim non-fresh so restore() executes the two replay RPCs before clearing.
        key = (ONE, loop.attached[ONE].participant)
        loop.held[key] = 0.0
        replays_before = len(self.fake.called("mobile.terminal.replay"))

        loop.clear_viewport({"surface_id": ONE, "attachment": identifier})
        replays = self.fake.called("mobile.terminal.replay")[replays_before:]
        self.assertEqual(len(replays), 2)
        for params in replays:
            self.assertEqual(params.get("max_scrollback_rows"), 0)
        self.assertGreaterEqual(emitted.count("alive"), 3)

    def test_backlogged_work_still_emits_alive_heartbeat(self):
        loop = self.start()
        emitted = []
        original_emit = loop.emit

        def capture_emit(kind, **fields):
            emitted.append(kind)
            return original_emit(kind, **fields)

        loop.emit = capture_emit
        loop.backlogged = lambda: True
        loop.alive_at = 0.0
        loop.work()
        self.assertIn("alive", emitted)

    def test_clamped_viewport_retry_does_not_force_full_grid_replay(self):
        loop = self.start()
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 14, "take": True})
        attachment = loop.attached[ONE]
        attachment.policy_set = True
        attachment.mismatch_nudges = 4
        attachment.forced = False
        attachment.last_grid_size = (81, 39)
        result = loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 81, "rows": 14, "take": False})
        self.assertTrue(result.get("clamped"))
        self.assertFalse(attachment.forced)

    def narrow_split(self):
        """A phone that fills a pane whose Mac split is only 25 columns wide."""
        self.fake.mac_split[ONE] = (25, 49)
        loop = self.start()
        self.take(loop)
        self.settle(loop)
        self.assertEqual(self.fake.shown_size(), (116, 49))
        return loop

    def take(self, loop):
        if ONE not in loop.attached:
            loop.attach({"surface_id": ONE})
        loop.viewport({"surface_id": ONE, "attachment": loop.attached[ONE].identifier,
                       "columns": 116, "rows": 49, "take": True})

    def settle(self, loop):
        for _ in range(3):
            loop.attached[ONE].renew_at = 0.0
            loop.poll(ONE)

    def policy_resets(self):
        return [p for p in self.fake.called("terminal.size_policy.set") if p["policy"]["mode"] == "smallest"]

    def test_taking_the_size_again_never_shows_the_narrow_mac_split(self):
        loop = self.narrow_split()
        self.take(loop)
        self.assertEqual(self.fake.shown_size(), (116, 49))
        self.settle(loop)
        self.assertEqual((self.fake.shown_size(), self.policy_resets()), ((116, 49), []))

    def test_a_replaced_loop_leaving_late_keeps_its_successors_policy(self):
        first = self.narrow_split()
        second = self.start()
        self.take(second)
        self.settle(second)
        first.give_back_all()
        self.assertEqual((self.fake.shown_size(), self.policy_resets()), ((116, 49), []))
        second.give_back_all()
        self.assertEqual((self.fake.shown_size(), len(self.policy_resets())), ((25, 49), 1))

    def interrupted(self, loop, mode, leave, successor):
        """Stops `leave` on `loop` just before it sets the policy `mode`, has the successor take and
        fill the pane there, and lets both finish."""
        call, reached, resume = loop.call, threading.Event(), threading.Event()

        def pausing(method, params, *arguments, **options):
            if method == "terminal.size_policy.set" and params["policy"]["mode"] == mode:
                reached.set()
                resume.wait(5)
            return call(method, params, *arguments, **options)

        def succeed():
            self.take(successor)
            self.settle(successor)

        loop.call = pausing
        leaving, taking = threading.Thread(target=leave), threading.Thread(target=succeed)
        leaving.start()
        self.assertTrue(reached.wait(5))
        taking.start()
        taking.join(0.3)
        resume.set()
        for thread in (leaving, taking):
            thread.join(10)
            self.assertFalse(thread.is_alive())
        loop.call = call

    def test_a_take_during_a_late_restore_ends_with_the_successors_policy(self):
        first = self.narrow_split()
        second = self.start()
        self.interrupted(first, "smallest", first.give_back_all, second)
        changes = self.fake.called("terminal.size_policy.set")
        self.assertEqual([p["policy"]["mode"] for p in changes], ["priority", "smallest", "priority"])
        self.assertEqual(self.fake.shown_size(), (116, 49))

    def test_a_take_during_a_guards_restore_ends_with_the_successors_policy(self):
        first = self.narrow_split()
        second = self.start()
        key = (ONE, first.attached[ONE].participant)
        restore = self.namespace["restore"]
        self.interrupted(first, "smallest", lambda: restore(first.call, first.state, *key, policy_held=True), second)
        changes = self.fake.called("terminal.size_policy.set")
        self.assertEqual([p["policy"]["mode"] for p in changes], ["priority", "smallest", "priority"])
        self.assertEqual(self.fake.shown_size(), (116, 49))

    def test_a_take_during_a_late_promotion_ends_with_the_successors_policy(self):
        self.fake.mac_split[ONE] = (25, 49)
        first = self.start()
        self.take(first)
        second = self.start()
        first.superseded = lambda: False
        self.interrupted(first, "priority", lambda: first.poll(ONE), second)
        ranked = self.fake.policies[ONE]["priority"]
        self.assertEqual(ranked, ["mobile:" + second.attached[ONE].participant])

    def test_a_loop_that_loses_its_claim_while_promoting_sets_no_policy(self):
        self.fake.mac_split[ONE] = (25, 49)
        first = self.start()
        self.take(first)
        second = self.start()
        first.superseded = lambda: False
        call = first.call

        def overtaken(method, params, *arguments, **options):
            if method == "terminal.size_counts.set" and params["counts"]:
                self.take(second)
                self.settle(second)
            return call(method, params, *arguments, **options)

        first.call = overtaken
        first.poll(ONE)
        ranked = self.fake.policies[ONE]["priority"]
        self.assertEqual(ranked, ["mobile:" + second.attached[ONE].participant])

    def test_a_policy_lock_that_stays_taken_leaves_the_policy_for_the_guard(self):
        first = self.narrow_split()
        first.state.policy_wait = 0.1
        with self.namespace["State"](self.fake.state.name).policy_lock(ONE):
            first.give_back_all()
        self.assertEqual(self.policy_resets(), [])
        self.assertIn((ONE, first.attached[ONE].participant), first.held)
        first.give_back_all()
        self.assertEqual((self.fake.shown_size(), len(self.policy_resets())), ((25, 49), 1))

    def test_reaching_the_nudged_size_does_not_grant_omp_another_nudge(self):
        loop = self.start()
        loop.omp_surfaces.add(ONE)
        self.fake.shown_size = lambda surface=ONE: (80, 32)
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 80, "rows": 33, "take": True})
        attachment = loop.attached[ONE]
        self.settle(loop)
        sizes = []
        for _ in range(3):
            attachment.size_changed_at -= 2.1
            for _ in range(2):
                loop.poll(ONE)
                sizes.append(attachment.size)
            if attachment.nudge_restore_at is not None:
                attachment.nudge_restore_at = 0.0
            loop.poll(ONE)
            sizes.append(attachment.size)
        self.assertEqual(sizes, [(80, 32), (80, 32)] + [(80, 33)] * 7)
        del self.fake.shown_size
        self.settle(loop)
        self.assertEqual((self.fake.shown_size(), attachment.mismatch_nudges), ((80, 33), 0))

    def test_resuming_takes_the_pane_back_from_a_narrow_mac_split_without_a_nudge(self):
        loop = self.narrow_split()
        attachment = loop.attached[ONE]
        loop.set_paused({"surface_id": ONE, "attachment": attachment.identifier, "paused": True})
        attachment.size_changed_at = time.monotonic() - 60.0
        attachment.renew_at = time.monotonic() + 60.0
        attachment.mismatch_nudges = 1
        self.fake.viewports[ONE].clear()
        self.fake.policies[ONE] = {"mode": "smallest"}
        self.assertEqual(self.fake.shown_size(), (25, 49))

        loop.set_paused({"surface_id": ONE, "attachment": attachment.identifier, "paused": False})
        loop.poll(ONE)
        loop.poll(ONE)
        self.assertEqual(self.fake.shown_size(), (116, 49))
        self.assertEqual((attachment.size, attachment.nudge_target), ((116, 49), None))

    def test_a_policy_lost_long_after_the_resize_is_set_again_before_any_nudge(self):
        loop = self.narrow_split()
        attachment = loop.attached[ONE]
        attachment.size_changed_at = time.monotonic() - 60.0
        self.fake.policies[ONE] = {"mode": "smallest"}
        self.settle(loop)
        self.assertEqual(self.fake.shown_size(), (116, 49))
        loop.promote_mobile_size_policy(
            ONE, attachment, {"size_state": {"participants": [{"id": "mobile:" + attachment.participant}],
                                             "policy": self.fake.policies[ONE]}},
            {"active_screen": "alternate", "columns": 25, "rows": 49}, time.monotonic())
        self.assertIsNone(attachment.nudge_target)

    def test_omp_surface_skips_vertical_nudge_and_holds_transient_alt_resize_borrow(self):
        self.fake.workspaces = [workspace(WORKSPACE, [terminal(ONE, "π kevin", agent_source="omp"), terminal(TWO, "two")])]
        self.fake.active_screen = "primary"
        loop = self.start()
        self.assertTrue(loop.is_omp_surface(ONE))
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        attachment = loop.attached[ONE]

        # Pre-paint vertical growth on an OMP surface must NOT arm a cols-1 nudge.
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 80, "rows": 11, "take": True})
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 80, "rows": 33, "take": False})
        self.assertEqual(attachment.size, (80, 33))
        self.assertIsNone(attachment.nudge_target)

        # Paint settled primary screen at (80, 33).
        loop.poll(ONE)
        self.assertEqual(attachment.screens, 1)
        self.assertTrue(attachment.seen_primary)
        self.assertIsNone(attachment.last_alt_size)

        # Resize vertically (keyboard open) while OMP borrows the alternate screen for ~100 ms.
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 80, "rows": 18, "take": False})
        self.assertEqual(attachment.size, (80, 18))
        self.assertIsNone(attachment.nudge_target)
        self.fake.active_screen = "alternate"
        # Even if cmux briefly returns the previous row count on the borrowed alternate screen,
        # promote_mobile_size_policy must not fire a cols-1 nudge, and paint must hold the borrow.
        loop.promote_mobile_size_policy(
            ONE, attachment, {}, {"active_screen": "alternate", "columns": 80, "rows": 33}, time.monotonic()
        )
        self.assertIsNone(attachment.nudge_target)
        loop.poll(ONE)
        self.assertEqual(attachment.screens, 1)
        self.assertGreater(attachment.alt_borrow_until, 0.0)
        self.assertIsNone(attachment.last_alt_size)

        # Once OMP settles back to primary, the settled frame paints immediately.
        self.fake.active_screen = "primary"
        loop.poll(ONE)
        self.assertEqual(attachment.screens, 2)
        self.assertEqual(attachment.alt_borrow_until, 0.0)
        self.assertIsNone(attachment.last_alt_size)

        # A genuine fullscreen OMP overlay (alt screen lasting past the borrow holdback) still paints.
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 80, "rows": 33, "take": False})
        self.fake.active_screen = "alternate"
        loop.poll(ONE)
        self.assertEqual(attachment.screens, 2)
        attachment.alt_borrow_until = time.monotonic() - 0.01
        loop.poll(ONE)
        self.assertEqual(attachment.screens, 3)
        self.assertIsNone(attachment.last_alt_size)

        # Clearing viewport resets transient resize-borrow state cleanly.
        loop.clear_viewport({"surface_id": ONE, "attachment": identifier})
        self.assertIsNone(attachment.last_alt_size)
        self.assertEqual(attachment.alt_borrow_until, 0.0)

    def test_shell_surface_entering_persistent_alt_screen_applies_vertical_growth_directly(self):
        self.fake.active_screen = "primary"
        loop = self.start()
        identifier = loop.attach({"surface_id": ONE})["attachment"]
        attachment = loop.attached[ONE]
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 66, "rows": 37, "take": True})
        loop.poll(ONE)
        self.assertTrue(attachment.seen_primary)
        self.assertIsNone(attachment.last_alt_size)

        # User starts Claude Code fullscreen (persistent alternate screen) in the shell pane.
        self.fake.active_screen = "alternate"
        attachment.size_changed_at = time.monotonic() - 5.0
        loop.poll(ONE)
        self.assertFalse(attachment.seen_primary)
        self.assertEqual(attachment.last_alt_size, (66, 37))

        # Dismissing keyboard (vertical-only growth 37 -> 64) applies exact target directly.
        loop.viewport({"surface_id": ONE, "attachment": identifier, "columns": 66, "rows": 64, "take": False})
        self.assertEqual(attachment.size, (66, 64))
        self.assertIsNone(attachment.nudge_target)

    def test_it_revokes_nothing_the_user_has_reopened(self):
        first, attachment = self.sized()
        self.fake.disconnect_on_mac(ONE, attachment.participant)
        self.start().attach({"surface_id": ONE, "reopen": True})
        self.due(first)
        self.assertEqual(list(Path(self.fake.state.name).glob("revoked-*")), [])

    def test_it_leaves_for_its_successor_a_disconnect_heard_as_it_was_replaced(self):
        first, attachment = self.sized()
        self.fake.disconnect_on_mac(ONE, attachment.participant)
        second = self.start()
        with self.assertRaises(self.namespace["Failure"]):
            first.authorize(attachment)
        with self.assertRaises(self.namespace["Failure"]) as refused:
            second.attach({"surface_id": ONE})
        self.assertEqual(refused.exception.code, "revoked")

    def test_it_reopens_nothing_for_a_user_it_no_longer_serves(self):
        first, attachment = self.sized()
        self.fake.disconnect_on_mac(ONE, attachment.participant)
        notes = [Path(self.fake.state.name, "revoked-phone-" + ONE),
                 Path(self.fake.state.name, "sized-%s-%s" % (ONE, "kevin-phone-" + "b" * 32))]
        for note in notes:
            note.write_text("")
        self.start()
        with self.assertRaises(self.namespace["Failure"]) as refused:
            first.attach({"surface_id": ONE, "reopen": True})
        self.assertEqual(refused.exception.code, "superseded")
        self.assertEqual([note.exists() for note in notes], [True, True])

    def test_it_renews_no_size_lost_while_cmux_answered(self):
        def taken(loop):
            Path(self.fake.state.name, "claim-" + ONE).write_text("another viewer")

        def replaced(loop):
            self.start()

        def told_to_stop(loop):
            loop.stopping = True

        for change in (taken, replaced, told_to_stop):
            loop, attachment = self.sized()
            real = loop.ask

            def answered(surface, participant, real=real, loop=loop, change=change):
                real(surface, participant)
                change(loop)

            loop.ask = answered
            before = len(self.fake.calls)
            self.due(loop)
            renewed = [
                p for m, p in self.fake.calls[before:]
                if m == "mobile.terminal.replay" and p.get("client_id") == attachment.participant]
            self.assertEqual(renewed, [], change.__name__)

    def test_a_size_is_recorded_for_as_long_as_it_is_renewed(self):
        loop, attachment = self.sized()
        path = Path(self.fake.state.name, "sized-%s-%s" % (ONE, attachment.participant))
        path.unlink()
        self.due(loop)
        self.assertTrue(path.exists())

    def test_input_that_has_nothing_to_read_is_not_its_end(self):
        loop = self.start()
        readable, writable = os.pipe()
        for descriptor in (readable, writable):
            self.addCleanup(os.close, descriptor)
        os.set_blocking(readable, False)
        loop.read(readable)
        self.assertFalse(loop.stopping)


class ViewportTests(unittest.TestCase):
    def start(self, size=(50, 30), **options):
        loop = Loop(self, **options)
        loop.expect("inventory")
        loop.attach()
        loop.send(id=2, gen=1, cmd="viewport", surface_id=ONE, columns=size[0], rows=size[1])
        loop.assert_ok(loop.result(2))
        until(lambda: loop.size_held() == size, what="viewport")
        return loop

    def cleared(self, loop):
        until(lambda: loop.size_held() is None, what="viewport clear")

    def renewals(self, loop):
        return sum(
            p.get("client_id") == loop.participant() and "viewport_columns" in p
            for p in loop.fake.called("mobile.terminal.replay"))

    def test_a_viewport_is_a_lease_renewed_through_replay(self):
        loop = self.start()
        before = self.renewals(loop)
        time.sleep(0.8)
        self.assertGreater(self.renewals(loop), before + 2)

    def test_a_size_cmux_cannot_apply_yet_does_not_stop_the_painting(self):
        loop = Loop(self, timing={"renew": 0.2})
        loop.expect("inventory")
        loop.attach()
        loop.expect("grid")
        loop.fake.resizing = True
        loop.send(id=2, gen=1, cmd="viewport", surface_id=ONE, columns=50, rows=30)
        loop.assert_ok(loop.result(2))
        until(lambda: loop.size_held() == (50, 30), what="viewport")
        loop.fake.screens[ONE] = "typed while resizing"
        # The new size repaints the old text too, so look for the typed one among the screens.
        until(lambda: any(
            e["t"] == "grid" and e["grid"]["row_spans"][0]["text"] == "typed while resizing" for e in loop.seen),
            timeout=10.0, what="painting")
        before = self.renewals(loop)
        time.sleep(0.6)
        self.assertIn(self.renewals(loop) - before, range(1, 6))

    def test_a_viewport_needs_an_attach_and_a_sane_size(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.send(id=1, gen=1, cmd="viewport", surface_id=ONE, columns=50, rows=30)
        self.assertEqual(loop.result(1)["error"]["code"], "not_attached")
        loop.attach(identifier=2)
        loop.send(id=3, gen=1, cmd="viewport", surface_id=ONE, columns=0, rows="x")
        self.assertEqual(loop.result(3)["error"]["code"], "invalid")
        loop.send(id=4, gen=1, cmd="viewport", surface_id=ONE, columns=5, rows=900)
        loop.assert_ok(loop.result(4))
        until(lambda: loop.size_held() == (20, 120), what="clamped viewport")

    def test_clear_viewport_stops_the_lease(self):
        loop = self.start()
        loop.send(id=3, gen=1, cmd="clear_viewport", surface_id=ONE)
        loop.assert_ok(loop.result(3))
        self.cleared(loop)
        time.sleep(0.4)
        self.assertIsNone(loop.size_held())

    def test_detach_clears_the_viewport(self):
        loop = self.start()
        loop.send(id=3, gen=1, cmd="detach", surface_id=ONE)
        self.assertIs(loop.result(3)["released"], True)
        self.cleared(loop)

    def test_a_detach_that_could_not_clear_says_so(self):
        loop = self.start()
        loop.fake.errors["mobile.terminal.viewport"] = ("internal_error", "not now")
        loop.send(id=3, gen=1, cmd="detach", surface_id=ONE)
        self.assertIs(loop.result(3)["released"], False)

    def test_attaching_again_releases_the_size_of_the_attachment_it_replaces(self):
        loop = self.start()
        held = loop.participant()
        loop.attach(identifier=3)
        until(lambda: held not in loop.fake.viewports[ONE], what="old size released")

    def test_a_viewport_left_by_a_lost_connection_is_cleared_on_the_next(self):
        fake = FakeCmux()
        left = "a" * 32
        loop = Loop(self, fake=fake)
        mine = "kevin-%s-%s" % (loop.client, left)
        fake.viewports[ONE] = {mine: (50, 30), "kevin-other-" + left: (90, 40)}
        record(fake, mine)
        loop.expect("inventory")
        loop.send(id=1, gen=1, cmd="clear_viewport", surface_id=ONE, attachment=left)
        loop.assert_ok(loop.result(1))
        self.assertEqual(fake.viewports[ONE], {"kevin-other-" + left: (90, 40)})

    def test_closing_input_clears_every_viewport(self):
        loop = self.start()
        loop.attach(TWO, identifier=3)
        loop.send(id=4, gen=1, cmd="viewport", surface_id=TWO, columns=60, rows=20)
        until(lambda: loop.size_held(TWO) == (60, 20), what="second viewport")
        loop.process.stdin.close()
        self.assertEqual(loop.wait_exit(), 0)
        self.assertEqual(loop.fake.viewports, {ONE: {}, TWO: {}})

    def signalled(self, number):
        loop = self.start()
        loop.process.send_signal(number)
        self.assertEqual(loop.wait_exit(), 0)
        self.assertEqual(loop.fake.viewports[ONE], {})

    def test_sighup_clears(self):
        self.signalled(signal.SIGHUP)

    def test_sigterm_clears(self):
        self.signalled(signal.SIGTERM)

    def test_sigint_clears(self):
        self.signalled(signal.SIGINT)

    def test_a_dead_output_pipe_clears(self):
        loop = self.start()
        loop.reading.clear()
        loop.fake.screens[ONE] = "more"
        loop.process.stdout.close()
        self.assertEqual(loop.wait_exit(), 0)
        self.assertEqual(loop.fake.viewports[ONE], {})

    def test_a_silent_app_is_taken_for_gone(self):
        loop = self.start(timing={"silence": 0.6})
        self.assertEqual(loop.wait_exit(), 0)
        self.assertEqual(loop.fake.viewports[ONE], {})

    def test_pings_keep_the_loop_alive(self):
        loop = Loop(self, timing={"silence": 0.5})
        loop.expect("inventory")
        for _ in range(8):
            loop.send(cmd="ping")
            time.sleep(0.2)
        self.assertIsNone(loop.process.poll())

    def second_phone(self, first, size):
        second = Loop(self, fake=first.fake)
        second.expect("inventory")
        second.attach()
        second.send(id=2, gen=1, cmd="viewport", surface_id=ONE, columns=size[0], rows=size[1])
        second.assert_ok(second.result(2))
        return second

    def test_the_phone_active_last_sets_the_size(self):
        first = self.start()
        second = self.second_phone(first, (90, 40))
        first.expect("viewport", surface_id=ONE, active=False, reason="taken_over")
        until(lambda: first.fake.viewports[ONE] == {second.participant(): (90, 40)}, what="second's size alone")
        first.fake.screens[ONE] = "both see this"
        for loop in (first, second):
            until(lambda: any(
                e["t"] == "grid" and e["grid"]["row_spans"][0]["text"] == "both see this" for e in loop.seen),
                what="shared output")
        first.send(id=3, gen=1, cmd="viewport", surface_id=ONE, columns=50, rows=30)
        first.assert_ok(first.result(3))
        second.expect("viewport", surface_id=ONE, active=False, reason="taken_over")
        until(lambda: first.fake.viewports[ONE] == {first.participant(): (50, 30)}, what="first's size alone")

    def test_typing_never_takes_the_size_back(self):
        first = self.start()
        second = self.second_phone(first, (90, 40))
        first.expect("viewport", surface_id=ONE, active=False, reason="taken_over")
        until(lambda: first.fake.viewports[ONE] == {second.participant(): (90, 40)}, what="second's size alone")
        for number, fields in enumerate(
                [{"cmd": "input", "text": "a"}, {"cmd": "input", "text": "a", "paste": True},
                 {"cmd": "key", "key": "enter"}, {"cmd": "settle"}], start=3):
            first.send(id=number, gen=1, surface_id=ONE, **fields)
            first.assert_ok(first.result(number))
        second.none("viewport", duration=0.5)
        self.assertEqual(first.fake.viewports[ONE], {second.participant(): (90, 40)})

    def resize(self, loop, identifier, columns=60, rows=25):
        loop.send(id=identifier, gen=1, cmd="viewport", surface_id=ONE, columns=columns, rows=rows, take=False)
        return loop.result(identifier)

    def test_the_owner_resizes_its_size(self):
        loop = self.start()
        loop.assert_ok(self.resize(loop, 3))
        until(lambda: loop.size_held() == (60, 25), what="resized")

    def test_a_resize_that_arrives_after_a_takeover_changes_nothing(self):
        first = self.start(timing={"poll": 30, "list": 30, "renew": 30})
        second = self.second_phone(first, (90, 40))
        until(lambda: second.size_held() == (90, 40), what="newer size")
        # The first has not looked, so it does not know yet.
        self.assertEqual(self.resize(first, 3)["error"]["code"], "not_owner")
        self.assertEqual(
            [e["t"] for e in first.seen if e["t"] == "viewport" or (e["t"] == "result" and e["id"] == 3)],
            ["viewport", "result"])
        time.sleep(0.3)
        self.assertEqual(first.fake.viewports[ONE], {second.participant(): (90, 40)})
        self.assertEqual(self.resize(first, 4)["error"]["code"], "not_owner")
        second.none("viewport")

    def test_a_resize_never_takes_a_size_nobody_asked_for(self):
        # No periodic check, so every request about this viewer is the resize's own.
        loop = Loop(self, timing={"renew": 30})
        loop.expect("inventory")
        loop.attach()
        loop.expect("grid")
        before = len(loop.fake.calls)
        self.assertEqual(self.resize(loop, 2)["error"]["code"], "not_owner")
        self.assertEqual(
            [m for m, p in loop.fake.calls[before:] if p.get("client_id") == loop.participant()], [])
        time.sleep(0.3)
        self.assertIsNone(loop.size_held())
        self.assertEqual(list(Path(loop.fake.state.name).glob("sized-*")), [])

    def test_a_resize_after_the_size_was_given_back_waits_for_a_take(self):
        loop = self.start()
        loop.send(id=3, gen=1, cmd="clear_viewport", surface_id=ONE)
        loop.assert_ok(loop.result(3))
        self.assertEqual(self.resize(loop, 4)["error"]["code"], "not_owner")
        time.sleep(0.3)
        self.assertIsNone(loop.size_held())
        loop.send(id=5, gen=1, cmd="viewport", surface_id=ONE, columns=60, rows=25)
        loop.assert_ok(loop.result(5))
        until(lambda: loop.size_held() == (60, 25), what="taken again")

    def test_two_phones_of_one_size_are_told_apart(self):
        first = self.start()
        second = self.second_phone(first, (50, 30))
        self.assertNotEqual(first.participant(), second.participant())
        first.expect("viewport", surface_id=ONE, active=False, reason="taken_over")
        first.process.stdin.close()
        first.wait_exit()
        time.sleep(0.2)
        self.assertEqual(second.size_held(), (50, 30))

    def test_an_older_phone_leaving_before_it_looks_leaves_the_newer_size(self):
        first = self.start(timing={"poll": 30, "list": 30, "renew": 30})
        second = self.second_phone(first, (90, 40))
        until(lambda: second.size_held() == (90, 40), what="newer size")
        first.process.stdin.close()
        self.assertEqual(first.wait_exit(), 0)
        self.assertEqual(first.fake.viewports[ONE], {second.participant(): (90, 40)})


class RestoreTests(unittest.TestCase):
    """A pane a phone sized gets its own size back, whatever became of the loop."""

    def start(self, plan=("up", "up"), lease=5.0, fake=None, **options):
        fake = fake or FakeCmux()
        fake.lease = lease
        loop = Loop(self, fake=fake, plan=plan, **options)
        loop.expect("inventory")
        loop.attach()
        loop.send(id=2, gen=1, cmd="viewport", surface_id=ONE, columns=50, rows=30)
        loop.assert_ok(loop.result(2))
        until(lambda: fake.pane_size() == (50, 30), what="sized pane")
        return loop

    def restored(self, loop, surface=ONE, timeout=4.0):
        until(lambda: loop.fake.pane_size(surface) is None, timeout=timeout, what="restored pane")

    def killed(self, loop):
        loop.process.kill()
        loop.process.wait()

    def test_a_killed_loop_leaves_no_pane_small(self):
        loop = self.start()
        self.killed(loop)
        self.restored(loop)

    def test_a_killed_loop_whose_size_has_lapsed_still_gets_the_pane_back(self):
        loop = self.start(lease=0.05, timing={"renew": 0.02, "guard": [0.4]})
        self.killed(loop)
        self.restored(loop)

    def test_the_watcher_holds_none_of_the_loops_pipes(self):
        loop = self.start(timing={"guard": [3.0]})
        self.killed(loop)
        for thread in loop.threads:
            thread.join(timeout=1.0)
            self.assertFalse(thread.is_alive(), "the app would never learn that the exec ended")

    def test_the_watcher_waits_for_a_cmux_that_does_not_answer_at_once(self):
        loop = self.start(plan=("up", "missing", "up"))
        self.killed(loop)
        self.restored(loop)

    def test_the_watcher_restores_every_pane_the_loop_still_held_and_no_other(self):
        loop = self.start()
        loop.attach(TWO, identifier=3)
        loop.send(id=4, gen=1, cmd="viewport", surface_id=TWO, columns=60, rows=20)
        until(lambda: loop.fake.pane_size(TWO) == (60, 20), what="second pane")
        loop.fake.viewports.setdefault(TWO, {})["kevin-other"] = (90, 40)
        loop.fake.renewed[(TWO, "kevin-other")] = time.monotonic() + 60
        self.killed(loop)
        self.restored(loop)
        until(lambda: loop.fake.pane_size(TWO) == (90, 40), what="the other phone's size")
        self.assertEqual(set(loop.fake.viewports[TWO]), {"kevin-other"})

    def test_a_size_that_lapsed_under_a_running_loop_is_given_back_on_detach(self):
        loop = self.start(lease=0.05, timing={"renew": 30})
        time.sleep(0.3)
        loop.send(id=3, gen=1, cmd="detach", surface_id=ONE)
        self.assertIs(loop.result(3)["released"], True)
        self.restored(loop)

    def test_a_size_from_an_earlier_exec_is_given_back_even_after_it_lapsed(self):
        fake = FakeCmux()
        left = "a" * 32
        loop = Loop(self, fake=fake)
        loop.expect("inventory")
        fake.panes[ONE] = (50, 30)
        record(fake, "kevin-%s-%s" % (loop.client, left))
        loop.send(id=1, gen=1, cmd="clear_viewport", surface_id=ONE, attachment=left)
        loop.assert_ok(loop.result(1))
        self.restored(loop)

    def test_a_pane_cmux_has_already_given_back_is_not_resized_to_an_old_size(self):
        fake = FakeCmux()
        fake.lapse_restores = True
        loop = self.start(plan=("up", "up", "up"), lease=0.05, fake=fake, timing={"renew": 30})
        time.sleep(0.3)
        fake.sized.clear()
        loop.fake.connections[0].shutdown(socket.SHUT_RDWR)
        loop.expect("connected", gen=2)
        until(lambda: fake.sized, what="restore")
        time.sleep(0.2)
        self.assertEqual({size for _, size in fake.sized}, {(80, 24)})
        self.assertIsNone(fake.pane_size())

    def test_a_lost_cmux_link_gives_the_pane_back_on_the_next(self):
        loop = self.start(plan=("up", "up", "up"), lease=0.05, timing={"renew": 30, "poll": 0.02})
        time.sleep(0.2)
        loop.fake.connections[0].shutdown(socket.SHUT_RDWR)
        loop.expect("connected", gen=2)
        self.restored(loop)

    def test_a_closing_loop_leaves_nothing_for_the_watcher(self):
        loop = self.start()
        loop.process.stdin.close()
        self.assertEqual(loop.wait_exit(), 0)
        self.assertIsNone(loop.fake.pane_size())
        clears = len(loop.fake.called("mobile.terminal.viewport"))
        time.sleep(0.6)
        self.assertEqual(len(loop.fake.called("mobile.terminal.viewport")), clears)

    def test_a_first_size_cmux_refuses_while_resizing_does_not_fail_anything(self):
        fake = FakeCmux()
        fake.refuse_first_lease = True
        loop = self.start(fake=fake)
        fake.screens[ONE] = "after the refusal"
        until(lambda: any(
            e["t"] == "grid" and e["grid"]["row_spans"][0]["text"] == "after the refusal" for e in loop.seen),
            what="painting")
        loop.none("detached", duration=0.2)


class EnvironmentTtyTests(unittest.TestCase):
    """cmux's own tty first; else the tty of the processes whose parent is outside the pane."""

    def table(self, *rows):
        return "".join(
            "%5d %5d %-8s %s%s\n" % (pid, parent, tty, command, " CMUX_SURFACE_ID=%s X=1" % owner if owner else "")
            for pid, parent, tty, command, owner in rows)

    def foreground(self, event):
        found = next(t for w in event["workspaces"] for t in w["terminals"] if t["id"] == TWO)
        return found["tty"], found["foreground_pid"], found["foreground_executable"]

    def tty_for(self, *rows, fake=None):
        loop = Loop(self, fake=fake, environment=self.table(*rows))
        inventory = loop.expect("inventory")
        return self.foreground(inventory)[0]

    def test_a_pane_cmux_knows_no_tty_for_is_found_by_its_processes_environment(self):
        loop = Loop(self, environment=self.table((205, 1, "ttys007", "claude", TWO)))
        loop.table.write_text("205 205 205 ttys007 Wed Jan 01 00:00:00 2020 /opt/homebrew/bin/claude\n", encoding="utf-8")
        until(lambda: any(
            e["t"] == "inventory" and self.foreground(e) == ("ttys007", 205, "/opt/homebrew/bin/claude")
            for e in loop.seen), what="environment tty")

    def test_malformed_tree_tty_is_excluded_from_process_selection(self):
        for invalid in (42, "ttys001,ttys002", "/dev//dev/ttys001", "other"):
            with self.subTest(invalid=invalid):
                fake = FakeCmux()
                fake.ttys.update({ONE: "/dev/ttys001", TWO: invalid})
                loop = Loop(self, fake=fake, options={"emulate_scoped_ps": True})
                inventory = loop.expect("inventory")
                self.assertIsNone(self.foreground(inventory)[0])
                self.assertEqual(inventory["workspaces"][0]["terminals"][0]["foreground_pid"], 200)
                self.assertIn("ps -t ttys001 -o\n", loop.stderr)
                self.assertNotIn("ps -axo\n", loop.stderr)

    def test_persistently_missing_tty_only_triggers_one_full_scan_in_tree_interval(self):
        fake = FakeCmux()
        fake.ttys[TWO] = "ttys007"
        loop = Loop(self, fake=fake, options={"emulate_scoped_ps": True},
                    timing={"tree": 60, "processes": 0.05})
        until(lambda: loop.stderr.count("ps -t ttys001 -o\n") >= 3, what="healthy pane scans")
        self.assertEqual(loop.stderr.count("ps -axo\n"), 1)

    def test_a_disappearing_tty_preserves_other_foregrounds_and_is_rediscovered(self):
        for from_tree in (True, False):
            with self.subTest(from_tree=from_tree):
                fake = FakeCmux()
                fake.ttys[TWO] = "ttys007" if from_tree else None
                row = "205 205 205 ttys007 Wed Jan 01 00:00:00 2020 editor\n"
                loop = Loop(self, fake=fake, options={"emulate_scoped_ps": True},
                            timing={"tree": 60, "environments": 60},
                            process_table=PROCESSES + row,
                            environment=self.table((205, 1, "ttys007", "editor", TWO)))
                self.assertEqual(self.foreground(loop.expect("inventory")), ("ttys007", 205, "editor"))
                if from_tree:
                    with fake.lock:
                        fake.ttys[TWO] = "ttys009"
                else:
                    loop.environment.write_text(self.table((207, 1, "ttys009", "editor", TWO)))
                loop.table.write_text(PROCESSES + row.replace("205", "207").replace("ttys007", "ttys009"))
                until(lambda: any(e["t"] == "inventory" and self.foreground(e) == ("ttys009", 207, "editor")
                                  for e in loop.seen), what="replacement tty")
                for e in loop.seen:
                    if e["t"] == "inventory":
                        healthy = next(t for w in e["workspaces"] for t in w["terminals"] if t["id"] == ONE)
                        self.assertEqual(healthy["foreground_pid"], 200)

    def test_a_worker_on_a_tty_of_its_own_does_not_stand_for_the_pane(self):
        self.assertEqual(self.tty_for(
            (900, 40, "ttys007", "zsh", TWO),
            (950, 900, "ttys007", "claude", TWO),
            (100, 950, "ttys009", "node worker.js", TWO)), "ttys007")

    def test_a_multiplexer_in_the_pane_does_not_stand_for_it(self):
        self.assertEqual(self.tty_for(
            (505, 40, "ttys007", "login", None),
            (510, 505, "ttys007", "tmux attach", TWO),
            (200, 1, "??", "tmux new", TWO),
            (210, 200, "ttys010", "zsh", TWO)), "ttys007")

    def test_a_process_under_one_of_the_panes_is_inside_it_however_far_down(self):
        # macOS shows no environment for some programs, such as a shell in between.
        self.assertIsNone(self.tty_for(
            (200, 1, "??", "tmux new", TWO),
            (210, 200, "ttys010", "zsh", None),
            (220, 210, "ttys010", "claude", TWO)))

    def test_a_pane_two_ttys_could_belong_to_gets_neither(self):
        self.assertIsNone(self.tty_for(
            (900, 40, "ttys007", "zsh", TWO), (100, 1, "ttys009", "node orphan.js", TWO)))

    def test_a_tty_cmux_gives_another_pane_is_not_taken(self):
        self.assertIsNone(self.tty_for((900, 40, "ttys001", "zsh", TWO)))

    def test_environments_are_read_only_while_a_pane_lacks_a_tty_and_not_every_second(self):
        loop = Loop(self, timing={"environments": 30})
        loop.expect("inventory")
        time.sleep(0.4)
        self.assertEqual(sum(line == "environments\n" for line in loop.stderr), 1)
        fake = FakeCmux()
        fake.ttys = {ONE: "ttys001", TWO: "ttys002"}
        known = Loop(self, fake=fake)
        known.expect("inventory")
        time.sleep(0.3)
        self.assertEqual(sum(line == "environments\n" for line in known.stderr), 0)

    def test_a_terminal_that_has_not_started_is_not_looked_for(self):
        fake = FakeCmux()
        fake.workspaces[0]["terminals"][1]["is_ready"] = False
        loop = Loop(self, fake=fake, timing={"environments": 0.05})
        loop.expect("inventory")
        time.sleep(0.3)
        self.assertEqual(sum(line == "environments\n" for line in loop.stderr), 0)

    def test_a_host_that_hides_environments_still_lists_terminals(self):
        loop = Loop(self, environment="refused")
        self.assertEqual(self.foreground(loop.expect("inventory")), (None, None, None))


class BackpressureTests(unittest.TestCase):
    def flooded(self):
        loop = Loop(self, timing={"silence": 0.8})
        loop.expect("inventory")
        loop.attach()
        loop.expect("grid")
        return loop

    def pinged(self, loop, seconds):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline and loop.process.poll() is None:
            try:
                loop.send(cmd="ping")
            except OSError:
                return
            time.sleep(0.2)

    def test_a_reader_that_is_slow_but_reading_is_not_taken_for_gone(self):
        loop = self.flooded()
        loop.pace = (8192, 0.05)
        loop.fake.screens[ONE] = "x" * 600000
        self.pinged(loop, 3.0)
        self.assertIsNone(loop.process.poll(), "left while its output was being read")

    def test_a_reader_that_stops_altogether_is_taken_for_gone(self):
        loop = self.flooded()
        loop.reading.clear()
        loop.fake.screens[ONE] = "x" * 600000
        # A loaded Mac takes its time to notice, and the pings end as soon as the loop closes its input.
        self.pinged(loop, 20.0)
        self.assertEqual(loop.process.wait(10), 0)

    def test_a_stalled_reader_stops_the_commands_and_loses_no_reply(self):
        loop = Loop(self)
        loop.expect("inventory")
        loop.attach()
        loop.reading.clear()
        # Must exceed OUTPUT_LIMIT (512 KiB) plus the OS pipe buffer (~64 KiB) to engage backpressure.
        total = 10000

        def flood():
            for number in range(total):
                loop.send(id=1000 + number, gen=1, cmd="input", surface_id=ONE, text="a")

        writer = threading.Thread(target=flood, daemon=True)
        writer.start()
        deadline = time.monotonic() + 30
        taken, before = 0, -1
        # A loaded Mac fills the pipe slowly, so wait for the count to stop rather than for a time.
        while taken == 0 or taken != before:
            self.assertLess(time.monotonic(), deadline, "the loop never stopped taking commands")
            before = taken
            time.sleep(0.5)
            taken = len(loop.fake.called("mobile.terminal.input"))
        self.assertLess(taken, 8000)
        loop.reading.set()
        until(
            lambda: sum(e["t"] == "result" and e["id"] >= 1000 for e in loop.seen) == total, timeout=30,
            what="every reply")
        writer.join(timeout=5)
        self.assertEqual(
            [e["id"] for e in loop.seen if e["t"] == "result" and e["id"] >= 1000],
            list(range(1000, 1000 + total)))


SAID = {"k": "said", "text": "Screened 2% slower on build-host, reverting", "at": 1796100000500}


def write_summaries(fake, panes, boot="boot-1", v=1, raw=None, wrote="now"):
    return write_helper_cmux_file(fake, "summaries.json", panes, boot=boot, v=v, raw=raw, wrote=wrote)


def write_statuses(fake, panes, boot="boot-1", v=1, raw=None, wrote="now"):
    return write_helper_cmux_file(fake, "statuses.json", panes, boot=boot, v=v, raw=raw, wrote=wrote)


def write_helper_cmux_file(fake, name, panes, boot="boot-1", v=1, raw=None, wrote="now"):
    directory = Path(fake.helper.name, "cmux")
    directory.mkdir(exist_ok=True)
    path = directory / name
    new = directory / f"new-{name}"
    document = {"v": v, "boot": boot, "panes": panes}
    if wrote is not None:
        document["wrote"] = int(time.time() * 1000) if wrote == "now" else wrote
    new.write_text(raw if raw is not None else json.dumps(document))
    new.chmod(0o600)
    os.replace(new, path)
    return path
    return path


SHELLS = """
  100   100   100 ttys001  Wed Jan 01 00:00:00 2020 -zsh
  101   101   101 ttys002  Wed Jan 01 00:00:00 2020 -/opt/homebrew/bin/fish
"""


class QuietHostTests(unittest.TestCase):
    """A Host on which nothing has happened for ten minutes. cmux announces no agent's turn, so one
    of half a second has to fall on a listing; only a Host of shells may be listed less often."""

    def start(self, fake, event_stream=True, **options):
        loop = Loop(
            self, fake=fake, timing={"list": 0.1, "silence": 10_000.0},
            options={"event_stream": event_stream, "movable_clock": True}, **options)
        loop.expect("inventory")
        self.pass_time(loop, 600)
        return loop

    def pass_time(self, loop, seconds):
        clock = loop.table.with_suffix(".clock")
        new = clock.with_suffix(".new")
        new.write_text(str(seconds), encoding="utf-8")
        os.replace(new, clock)
        listed = self.listed(loop.fake)
        # Two, as the listing due when the clock moved says nothing of the next.
        until(lambda: self.listed(loop.fake) >= listed + 2, timeout=5.0, what="a listing")

    def listed(self, fake):
        return len(fake.called("mobile.workspace.list"))

    def listings_in(self, fake, seconds):
        before = self.listed(fake)
        time.sleep(seconds)
        return self.listed(fake) - before

    def shells(self):
        fake = FakeCmux()
        fake.ttys[TWO] = "ttys002"
        return fake

    def test_a_host_of_shells_is_listed_less_until_it_is_used(self):
        fake = self.shells()
        loop = self.start(fake, process_table=SHELLS)
        self.assertLessEqual(self.listings_in(fake, 1.5), 1)
        loop.send(id=1, gen=1, cmd="attach", surface_id=ONE)
        loop.assert_ok(loop.result(1))
        self.assertGreaterEqual(self.listings_in(fake, 1.5), 5)
        self.pass_time(loop, 1200)
        self.assertGreaterEqual(self.listings_in(fake, 1.5), 5)

    def test_a_host_of_shells_without_an_event_stream_is_not_listed_less(self):
        fake = self.shells()
        self.start(fake, event_stream=False, process_table=SHELLS)
        self.assertGreaterEqual(self.listings_in(fake, 1.5), 5)

    def test_anything_but_a_login_shell_keeps_a_host_listed_often(self):
        for command in ("/opt/homebrew/bin/node", "/bin/bash", "-python"):
            with self.subTest(command=command):
                fake = self.shells()
                self.start(fake, process_table=SHELLS.replace("-zsh", command))
                self.assertGreaterEqual(self.listings_in(fake, 1.5), 5)

    def states(self, loop):
        found = [
            t["agent_state"] for e in loop.seen if e["t"] == "inventory"
            for w in e["workspaces"] for t in w["terminals"] if t["id"] == ONE]
        return [state for index, state in enumerate(found) if index == 0 or state != found[index - 1]]

    def test_a_short_turn_shown_by_a_titles_spinner_is_seen(self):
        fake = self.shells()
        pane = fake.workspaces[0]["terminals"][0]
        pane["title"] = "task"
        loop = self.start(fake, process_table=SHELLS.replace("-zsh", "/opt/homebrew/bin/claude"))
        for title in ("✳ task", "task"):
            with fake.lock:
                pane["title"] = title
            time.sleep(0.5)
        until(lambda: self.states(loop) == [None, "working", None], timeout=1.0, what="the turn")

    def test_a_short_turn_told_by_the_helper_is_seen(self):
        fake = self.shells()
        write_statuses(fake, {ONE: {"session": "s", "status": "idle"}})
        loop = self.start(fake, process_table=SHELLS)
        for status in ("working", "idle"):
            write_statuses(fake, {ONE: {"session": "s", "status": status}})
            time.sleep(0.5)
        until(lambda: self.states(loop) == [None, "working", None], timeout=1.0, what="the turn")

    @unittest.skipUnless(os.uname().sysname == "Darwin", "cmux uses macOS PTYs")
    def test_a_short_turn_inferred_from_output_is_seen(self):
        for program in ("codex", "omp"):
            with self.subTest(program=program):
                master, slave = os.openpty()
                self.addCleanup(os.close, master)
                self.addCleanup(os.close, slave)
                os.write(slave, b"x")
                os.read(master, 1)
                tty = os.path.basename(os.ttyname(slave))
                fake = self.shells()
                fake.ttys[ONE] = tty
                table = SHELLS + f"20 20 20 {tty} Wed Jan 01 00:00:00 2020 {program}"
                loop = self.start(fake, process_table=table)
                for _ in range(2):
                    os.write(slave, b"x")
                    os.read(master, 1)
                    time.sleep(0.5)
                until(lambda: self.states(loop) == [None, "working"], timeout=1.0, what="the turn")


class SummaryTests(unittest.TestCase):
    """What the Helper writes about each pane, as the loop passes it on."""

    def start(self, fake, **options):
        options.setdefault("plan", ("up", "up", "up", "up"))
        return Loop(self, fake=fake, **options)

    def summaries(self, event):
        return {
            t["id"]: t.get("summary") for w in event["workspaces"] for t in w["terminals"]}

    def test_build51_agy_summary_file_reaches_the_agents_row_wire_fixture(self):
        fixture = VECTORS["build51AgyPreviews"]
        fake = FakeCmux()
        for terminal in fake.workspaces[0]["terminals"]:
            terminal.update(agent_source="agy", agent_state="working")
        # The release helper's exact file bytes include a fixed write time. Keep them
        # intact by extending the fixture clock's freshness window for this test.
        write_summaries(fake, {}, raw=fixture["helperFile"])
        event = self.start(fake, timing={"summary_age": 10 ** 10}).expect("inventory")
        expected = fixture["inventory"]["workspaces"][0]
        workspace, = event["workspaces"]
        self.assertEqual(workspace["id"], expected["id"])
        self.assertEqual([{key: term[key] for key in ("id", "agent_source", "agent_state", "summary")}
                          for term in workspace["terminals"]], expected["terminals"])

    def test_a_terminal_carries_what_the_helper_wrote_about_it(self):
        fake = FakeCmux()
        write_summaries(fake, {ONE: dict(SAID, session="s1")})
        event = self.start(fake).expect("inventory")
        self.assertEqual(self.summaries(event), {ONE: SAID, TWO: None})
        self.assertNotIn("summary", event["workspaces"][0]["terminals"][1])

    def test_agy_helper_statuses_override_stuck_running_to_blocked_and_idle(self):
        fake = FakeCmux()
        fake.workspaces[0]["terminals"][0].update(agent_source="antigravity", agent_state="Running")
        fake.workspaces[0]["terminals"][1].update(agent_source="antigravity", agent_state="Running")
        write_statuses(fake, {
            ONE: {"session": "s1", "status": "blocked"},
            TWO: {"session": "s2", "status": "idle"},
        })
        loop = self.start(fake)
        first = loop.expect("inventory")["workspaces"][0]["terminals"]
        self.assertEqual(first[0]["agent_state"], "blocked")
        self.assertEqual(first[1]["agent_state"], "idle")

        # Answering the prompt resumes working immediately on next inventory
        write_statuses(fake, {
            ONE: {"session": "s1", "status": "working"},
            TWO: {"session": "s2", "status": "idle"},
        })
        until(lambda: any(
            e["t"] == "inventory" and e["workspaces"][0]["terminals"][0]["agent_state"] == "Running"
            for e in loop.seen), what="agy resumes working")

    def test_agy_untracked_stuck_running_downgrades_to_idle_when_helper_active(self):
        fake = FakeCmux()
        # Pane ONE is actively tracked as working by Helper; pane TWO was resumed idle
        # (omitted from older Helper statuses.json) while cmux left agent_state="Running".
        fake.workspaces[0]["terminals"][0].update(agent_source="antigravity", agent_state="Running")
        fake.workspaces[0]["terminals"][1].update(agent_source="antigravity", agent_state="Running")
        write_statuses(fake, {
            ONE: {"session": "s1", "status": "working"},
        })
        first = self.start(fake).expect("inventory")["workspaces"][0]["terminals"]
        self.assertEqual(first[0]["agent_state"], "Running")
        self.assertEqual(first[1]["agent_state"], "idle")

    def test_post_key_fast_inventory_suppresses_stale_helper_blocked_override(self):
        fake = FakeCmux()
        fake.workspaces[0]["terminals"][0].update(agent_source="claude", agent_state="blocked")
        # Stale Helper status written BEFORE the keystroke still claims blocked.
        write_statuses(fake, {ONE: {"session": "s1", "status": "blocked"}}, wrote=int((time.time() - 1.0) * 1000))
        # Very slow regular polling (30s) proves fast_list_deadlines wakes inventory on its own.
        loop = self.start(fake, timing={"list_every": 30.0})
        first = loop.expect("inventory")["workspaces"][0]["terminals"][0]
        self.assertEqual(first["agent_state"], "blocked")
        self.assertTrue(first.get("foreground_start"))
        loop.attach()
        # Agent moves to working on cmux as soon as the key is sent, while Helper file lags.
        with fake.lock:
            fake.workspaces[0]["terminals"][0]["agent_state"] = "working"
        started = time.monotonic()
        loop.send(id=2, gen=1, cmd="key", surface_id=ONE, key="enter")
        loop.assert_ok(loop.result(2))
        until(lambda: any(
            e["t"] == "inventory" and e["workspaces"][0]["terminals"][0]["agent_state"] == "working"
            for e in loop.seen), timeout=1.5, what="post-key fast inventory clears blocked despite stale Helper")
        self.assertLess(time.monotonic() - started, 1.0)

    def test_agy_stale_running_idle_override_does_not_drop_claude_needs_input(self):
        fake = FakeCmux()
        fake.workspaces[0]["terminals"][0].update(agent_source="claude_code", agent_state="Claude Code needs input")
        fake.workspaces[0]["terminals"][1].update(agent_source="antigravity", agent_state="Running")
        write_statuses(fake, {
            ONE: {"session": "s1", "status": "idle"},
            TWO: {"session": "s2", "status": "idle"},
        })
        first = self.start(fake).expect("inventory")["workspaces"][0]["terminals"]
        self.assertEqual(first[0]["agent_state"], "Claude Code needs input")
        self.assertEqual(first[1]["agent_state"], "idle")

    def test_claude_helper_statuses_promote_working_and_clear_stale_running(self):
        fake = FakeCmux()
        fake.workspaces[0]["terminals"][0].update(agent_source=None, agent_state=None)
        fake.workspaces[0]["terminals"][1].update(agent_source="claude_code", agent_state="Reading main.swift")
        write_statuses(fake, {
            ONE: {"session": "s1", "status": "working"},
            TWO: {"session": "s2", "status": "idle"},
        })
        first = self.start(fake).expect("inventory")["workspaces"][0]["terminals"]
        self.assertEqual(first[0]["agent_state"], "working")
        self.assertEqual(first[1]["agent_state"], "idle")

    @unittest.skipUnless(os.uname().sysname == "Darwin", "cmux uses macOS PTYs")
    def test_omp_age_follows_output_on_its_own_terminal_without_a_summary(self):
        master, slave = os.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        path = os.ttyname(slave)
        fake = FakeCmux()
        fake.workspaces[0]["terminals"][0]["agent_source"] = "omp"
        fake.workspaces[0]["terminals"][1]["agent_source"] = "omp"
        fake.ttys[ONE] = path
        os.write(slave, b"first")
        os.read(master, 5)
        initial = os.stat(path).st_mtime_ns // 1_000_000
        tty = os.path.basename(path)
        loop = self.start(fake, process_table=f"20 20 20 {tty} Wed Jan 01 00:00:00 2020 omp")
        first, other = loop.expect("inventory")["workspaces"][0]["terminals"]
        self.assertEqual(first.get("output_at_ms"), initial)
        self.assertNotIn("output_at_ms", other)
        self.assertNotIn("summary", first)
        os.write(slave, b"second")
        os.read(master, 6)
        latest = os.stat(path).st_mtime_ns // 1_000_000
        self.assertGreater(latest, initial)
        updated = loop.expect("inventory")["workspaces"][0]["terminals"]
        self.assertEqual(updated[0].get("output_at_ms"), latest)
        self.assertNotIn("output_at_ms", updated[1])

        birth = int(time.time())
        stamp = time.strftime("%a %b %d %H:%M:%S %Y", time.gmtime(birth))
        loop.table.write_text(f"30 30 30 {tty} {stamp} omp")
        replacement = loop.expect("inventory")["workspaces"][0]["terminals"][0]
        self.assertEqual(replacement["foreground_pid"], 30)
        self.assertNotIn("output_at_ms", replacement)
        time.sleep(max(0, birth + 1.01 - time.time()))
        os.write(slave, b"new session")
        os.read(master, 11)
        resumed = loop.expect("inventory")["workspaces"][0]["terminals"][0]
        self.assertEqual(resumed.get("output_at_ms"), os.stat(path).st_mtime_ns // 1_000_000)

    @unittest.skipUnless(os.uname().sysname == "Darwin", "cmux uses macOS PTYs")
    def test_agy_follows_output_without_a_summary(self):
        for source, command in [("antigravity", "agy"), (None, "/Users/dev/.local/bin/agy")]:
            with self.subTest(source=source, command=command):
                master, slave = os.openpty()
                try:
                    path = os.ttyname(slave)
                    fake = FakeCmux()
                    fake.workspaces[0]["terminals"][0]["agent_source"] = source
                    fake.ttys[ONE] = path
                    os.write(slave, b"prompt")
                    os.read(master, 6)
                    expected = os.stat(path).st_mtime_ns // 1_000_000
                    tty = os.path.basename(path)
                    loop = self.start(fake, process_table=f"20 20 20 {tty} Wed Jan 01 00:00:00 2020 {command}")
                    first = loop.expect("inventory")["workspaces"][0]["terminals"][0]
                    self.assertEqual(first.get("output_at_ms"), expected)
                    self.assertNotIn("summary", first)
                finally:
                    os.close(master)
                    os.close(slave)

    def test_the_shape_is_the_shared_vector(self):
        expected = next(e["line"] for e in VECTORS["events"] if e["name"] == "inventoryWithSummaries")
        fake = FakeCmux()
        summaries = {
            t["id"]: {"session": "s", **t["summary"]}
            for w in expected["workspaces"] for t in w["terminals"] if "summary" in t}
        write_summaries(fake, summaries)
        fake.workspaces = [loop_workspace(expected)]
        event = self.start(fake).expect("inventory")
        found = {t["id"]: t for w in event["workspaces"] for t in w["terminals"]}
        for workspace in expected["workspaces"]:
            for terminal in workspace["terminals"]:
                self.assertEqual(found[terminal["id"]].get("summary"), terminal.get("summary"), terminal["id"])

    def test_nothing_is_read_or_asked_without_a_file(self):
        fake = FakeCmux()
        loop = self.start(fake)
        loop.expect("inventory")
        time.sleep(0.4)
        self.assertEqual(fake.called("events.stream"), [])

    def test_a_file_that_cannot_be_trusted_gives_every_terminal_none(self):
        big = json.dumps({"v": 1, "boot": "boot-1", "panes": {ONE: dict(SAID, session="s")}, "pad": "x" * 262144})
        cases = {
            "another version": lambda f: write_summaries(f, {ONE: dict(SAID, session="s")}, v=2),
            "another boot": lambda f: write_summaries(f, {ONE: dict(SAID, session="s")}, boot="boot-0"),
            "not json": lambda f: write_summaries(f, {}, raw="{nope"),
            "not an object": lambda f: write_summaries(f, {}, raw="[]"),
            "over its cap": lambda f: write_summaries(f, {}, raw=big),
            "a directory": lambda f: Path(f.helper.name, "cmux", "summaries.json").mkdir(parents=True),
            "a link": lambda f: (
                write_summaries(f, {ONE: dict(SAID, session="s")}, boot="boot-1"),
                Path(f.helper.name, "cmux", "real.json").write_text(
                    Path(f.helper.name, "cmux", "summaries.json").read_text()),
                Path(f.helper.name, "cmux", "summaries.json").unlink(),
                Path(f.helper.name, "cmux", "summaries.json").symlink_to(Path(f.helper.name, "cmux", "real.json"))),
        }
        for name, make in cases.items():
            fake = FakeCmux()
            make(fake)
            loop = self.start(fake)
            event = loop.expect("inventory")
            time.sleep(0.4)
            self.assertEqual(self.summaries(event), {ONE: None, TWO: None}, name)
            self.assertFalse(any("summary" in e.get("workspaces", [{}])[0]["terminals"][0]
                                 for e in loop.seen if e["t"] == "inventory"), name)

    def test_an_entry_that_cannot_be_trusted_is_left_out_alone(self):
        bad = {
            "kind": dict(SAID, k="thought"), "newline": dict(SAID, text="a\nb"), "control": dict(SAID, text="a\u0007b"),
            "bidi": dict(SAID, text="a\u202eb"), "long": dict(SAID, text="x" * 701), "empty": dict(SAID, text=""),
            "time": dict(SAID, at="soon"), "negative": dict(SAID, at=-1), "none": None, "text": dict(SAID, text=5),
            "fraction": dict(SAID, at=1.5), "flag": dict(SAID, at=True),
        }
        for name, entry in bad.items():
            fake = FakeCmux()
            write_summaries(fake, {ONE: dict(SAID, session="s"), TWO: entry})
            event = self.start(fake).expect("inventory")
            self.assertEqual(self.summaries(event), {ONE: SAID, TWO: None}, name)

    def test_a_pane_that_is_not_listed_is_not_sent(self):
        fake = FakeCmux()
        write_summaries(fake, {ONE: dict(SAID, session="s"), NEW: dict(SAID, session="s")})
        self.assertNotIn(NEW, json.dumps(self.start(fake).expect("inventory")))

    def test_a_boot_cmux_will_not_give_means_no_summaries_until_it_does(self):
        fake = FakeCmux()
        fake.errors["events.stream"] = ("method_not_found", "Unknown method")
        write_summaries(fake, {ONE: dict(SAID, session="s")})
        loop = self.start(fake)
        self.assertEqual(self.summaries(loop.expect("inventory")), {ONE: None, TWO: None})
        del fake.errors["events.stream"]
        until(lambda: any(
            e["t"] == "inventory" and self.summaries(e)[ONE] == SAID for e in loop.seen), what="summary")

    def test_a_new_boot_drops_what_the_old_one_wrote(self):
        fake = FakeCmux()
        write_summaries(fake, {ONE: dict(SAID, session="s")})
        loop = self.start(fake, plan=("up", "up", "up", "up", "up", "up"))
        loop.expect("inventory")
        fake.boot = "boot-2"
        fake.connections[0].shutdown(socket.SHUT_RDWR)
        loop.expect("connected", gen=2)
        later = loop.expect("inventory")
        time.sleep(0.4)
        self.assertEqual(self.summaries(later), {ONE: None, TWO: None})

    def test_a_change_alone_is_sent_once_in_a_while(self):
        fake = FakeCmux()
        write_summaries(fake, {ONE: dict(SAID, session="s")})
        loop = self.start(fake)
        loop.expect("inventory")
        started = time.monotonic()
        for number in range(12):
            write_summaries(fake, {ONE: dict(SAID, text="edit %d" % number, session="s")})
            time.sleep(0.1)
        time.sleep(0.8)
        sent = [e for e in loop.seen if e["t"] == "inventory"][1:]
        self.assertGreaterEqual(len(sent), 2)
        self.assertLessEqual(len(sent), 4, [self.summaries(e)[ONE] for e in sent])
        self.assertEqual(self.summaries(sent[-1])[ONE]["text"], "edit 11")
        self.assertLess(time.monotonic() - started, 4)

    def test_any_other_change_is_not_held_back_by_a_summary(self):
        fake = FakeCmux()
        write_summaries(fake, {ONE: dict(SAID, session="s")})
        loop = self.start(fake, timing={"summary_gap": 5.0})
        loop.expect("inventory")
        write_summaries(fake, {ONE: dict(SAID, text="again", session="s")})
        until(lambda: any(
            e["t"] == "inventory" and self.summaries(e)[ONE]["text"] == "again" for e in loop.seen), what="first change")
        write_summaries(fake, {ONE: dict(SAID, text="and again", session="s")})
        with fake.lock:
            fake.workspaces[0]["terminals"][0]["agent_state"] = "Running"
        until(lambda: any(
            e["t"] == "inventory" and e["workspaces"][0]["terminals"][0]["agent_state"] == "Running"
            for e in loop.seen), timeout=1.5, what="the other change")

    def test_titles_alone_are_held_and_a_state_change_takes_them_along(self):
        fake = FakeCmux()
        loop = self.start(fake, timing={"summary_gap": 30.0})
        loop.expect("inventory")
        pane = fake.workspaces[0]["terminals"][0]

        def titles():
            return [e["workspaces"][0]["terminals"][0]["title"] for e in loop.seen if e["t"] == "inventory"]

        with fake.lock:
            pane["title"] = "first"
        until(lambda: titles()[-1] == "first", what="the first title")
        for number in range(5):
            with fake.lock:
                pane["title"] = f"step {number}"
            time.sleep(0.1)
        self.assertEqual(titles(), ["one", "first"])
        with fake.lock:
            pane.update(title="asking", agent_state="blocked")
        until(lambda: titles()[-1] == "asking", timeout=1.0, what="the blocked pane's title")

    def latest(self, loop):
        return self.summaries([e for e in loop.seen if e["t"] == "inventory"][-1])

    def test_a_new_program_in_a_pane_does_not_show_the_last_ones_line(self):
        fake = FakeCmux()
        write_summaries(fake, {ONE: dict(SAID, session="s1")})
        loop = self.start(fake, timing={"summary_gap": 30.0})
        self.assertEqual(self.summaries(loop.expect("inventory"))[ONE], SAID)
        # The foreground of ttys001 was 200; now another process leads it.
        loop.table.write_text(
            "  100   100   300 ttys001  Wed Jan 01 00:00:00 2020 -zsh\n  300   300   300 ttys001  Wed Jan 01 00:00:00 2020 /opt/homebrew/bin/claude\n", encoding="utf-8")
        until(lambda: self.latest(loop)[ONE] is None, timeout=3.0, what="the old line withdrawn")
        # The Helper keeping its file is not news about the new program.
        write_summaries(fake, {ONE: dict(SAID, session="s1")})
        time.sleep(0.5)
        self.assertIsNone(self.latest(loop)[ONE])
        # Other words on the same record do not release it.
        write_summaries(fake, {ONE: dict(SAID, text="reworded", session="s1")})
        time.sleep(0.5)
        self.assertIsNone(self.latest(loop)[ONE])
        write_summaries(fake, {ONE: dict(SAID, text="new program", at=SAID["at"] + 1, session="s2")})
        until(lambda: (self.latest(loop)[ONE] or {}).get("text") == "new program", timeout=3.0, what="the new line")

    def test_a_program_that_stays_in_its_pane_keeps_its_line_through_the_helpers_rewrites(self):
        fake = FakeCmux()
        write_summaries(fake, {ONE: dict(SAID, session="s1")})
        loop = self.start(fake, timing={"summary_gap": 30.0})
        self.assertEqual(self.summaries(loop.expect("inventory"))[ONE], SAID)
        for _ in range(4):
            write_summaries(fake, {ONE: dict(SAID, session="s1")})
            time.sleep(0.15)
        self.assertEqual(self.latest(loop)[ONE], SAID)
        self.assertEqual(len([e for e in loop.seen if e["t"] == "inventory"]), 1)

    def test_a_file_the_helper_is_not_keeping_is_not_believed(self):
        stale = int(time.time() * 1000) - 200_000
        ahead = int(time.time() * 1000) + 10_000
        for name, wrote in (("old", stale), ("ahead", ahead), ("missing", None), ("text", "now?"), ("float", 1.5e12)):
            fake = FakeCmux()
            write_summaries(fake, {ONE: dict(SAID, session="s")}, wrote=wrote)
            loop = self.start(fake)
            event = loop.expect("inventory")
            time.sleep(0.3)
            self.assertEqual(self.summaries(event), {ONE: None, TWO: None}, name)
            self.assertIsNone(self.latest(loop)[ONE], name)

    def test_a_file_that_goes_unkept_while_the_loop_runs_is_withdrawn_at_once(self):
        fake = FakeCmux()
        write_summaries(fake, {ONE: dict(SAID, session="s")})
        loop = self.start(fake, timing={"summary_age": 1.0, "summary_gap": 30.0})
        self.assertEqual(self.summaries(loop.expect("inventory"))[ONE], SAID)
        # A change alone has just been sent, so another would wait half a minute.
        write_summaries(fake, {ONE: dict(SAID, text="again", session="s")})
        until(lambda: (self.latest(loop)[ONE] or {}).get("text") == "again", what="the change")
        until(lambda: self.latest(loop)[ONE] is None, timeout=4.0, what="withdrawal")

    def test_a_timestamp_or_a_document_that_cannot_be_read_costs_only_itself(self):
        huge = '{"v":1,"boot":"boot-1","wrote":%d,"panes":{"%s":{"k":"said","text":"a","at":%s},"%s":{"k":"said","text":"b","at":5}}}'
        now = int(time.time() * 1000)
        for name, at in (("huge", "9" * 400), ("float", "1e999"), ("fraction", "1.5"), ("big", str(10 ** 15))):
            fake = FakeCmux()
            write_summaries(fake, {}, raw=huge % (now, ONE, at, TWO))
            event = self.start(fake).expect("inventory")
            self.assertEqual(self.summaries(event), {ONE: None, TWO: {"k": "said", "text": "b", "at": 5}}, name)
        fake = FakeCmux()
        write_summaries(fake, {}, raw="[" * 200000 + "]" * 200000)
        loop = self.start(fake)
        self.assertEqual(self.summaries(loop.expect("inventory")), {ONE: None, TWO: None})
        loop.fake.workspaces[0]["terminals"][0]["agent_state"] = "Running"
        until(lambda: any(
            e["t"] == "inventory" and e["workspaces"][0]["terminals"][0]["agent_state"] == "Running"
            for e in loop.seen), what="ordinary inventory still working")

    def test_a_heartbeat_that_cannot_be_compared_withdraws_the_summaries_and_costs_nothing_else(self):
        for name, wrote in (("huge", "9" * 400), ("beyond", str(10 ** 15)), ("negative", "-5")):
            fake = FakeCmux()
            raw = '{"v":1,"boot":"boot-1","wrote":%s,"panes":{"%s":{"k":"said","text":"a","at":5}}}' % (wrote, ONE)
            write_summaries(fake, {}, raw=raw)
            loop = self.start(fake)
            self.assertEqual(self.summaries(loop.expect("inventory")), {ONE: None, TWO: None}, name)
            with fake.lock:
                fake.workspaces[0]["terminals"][0]["agent_state"] = "Running"
            until(lambda: any(
                e["t"] == "inventory" and e["workspaces"][0]["terminals"][0]["agent_state"] == "Running"
                for e in loop.seen), what="ordinary inventory still working after " + name)

    def test_a_boot_answer_that_cannot_be_parsed_means_no_boot(self):
        namespace = {"__name__": "cmux_host_loop"}
        exec(compile(program(), "cmux_host_loop", "exec"), namespace)
        for line in (b"[" * 50000 + b"\n", b"not json\n", b'{"type":"ack","boot_id":5}\n', b'{"type":"ack"}\n'):
            ours, theirs = socket.socketpair()
            self.addCleanup(ours.close)
            self.addCleanup(theirs.close)
            # A long line fills the pipe, so it goes from a thread that peek_boot's read frees.
            threading.Thread(target=ours.sendall, args=(line,), daemon=True).start()
            self.assertIsNone(namespace["peek_boot"](lambda: (theirs, "/x"), 1.0), line[:20])

    def test_a_file_that_is_removed_is_withdrawn_at_once(self):
        fake = FakeCmux()
        path = write_summaries(fake, {ONE: dict(SAID, session="s")})
        loop = self.start(fake, timing={"summary_gap": 30.0})
        self.assertEqual(self.summaries(loop.expect("inventory"))[ONE], SAID)
        write_summaries(fake, {ONE: dict(SAID, text="again", session="s")})
        until(lambda: self.summaries(
            [e for e in loop.seen if e["t"] == "inventory"][-1])[ONE]["text"] == "again", what="the change")
        path.unlink()
        until(lambda: self.summaries(
            [e for e in loop.seen if e["t"] == "inventory"][-1])[ONE] is None, timeout=2.0, what="withdrawal")

    def test_the_helper_keeps_its_files_where_the_app_installs_it(self):
        namespace = {"__name__": "cmux_host_loop"}
        exec(compile(program(), "cmux_host_loop", "exec"), namespace)
        directory = namespace["helper_directory"]
        self.assertEqual(
            directory({"HOME": "/Users/a"}, "darwin"), "/Users/a/Library/Application Support/kevin/host-helper")
        self.assertEqual(directory({"HOME": "/home/a"}, "linux"), "/home/a/.local/share/kevin/host-helper")
        self.assertEqual(
            directory({"HOME": "/home/a", "XDG_DATA_HOME": "/data"}, "linux"), "/data/kevin/host-helper")
        self.assertEqual(
            directory({"HOME": "/home/a", "XDG_DATA_HOME": "relative"}, "linux"), "/home/a/.local/share/kevin/host-helper")


def loop_workspace(expected):
    """The fake's own listing of the terminals a vector names."""
    terminals = [
        terminal(t["id"], t["title"], **{k: t[k] for k in ("agent_source", "agent_state") if k in t})
        for w in expected["workspaces"] for t in w["terminals"]]
    return workspace(expected["workspaces"][0]["id"], terminals)


class ProbeTests(unittest.TestCase):
    def test_the_real_connector_says_why_a_path_cannot_be_used(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "program.py"
            source.write_text(program(), encoding="utf-8")
            path = Path(directory) / ("long-" * 30)
            path.write_text("")
            completed = subprocess.run(
                [SYSTEM_PYTHON, "-I", str(source), "probe", "kevin"],
                env={"HOME": directory, "CMUX_SOCKET_PATH": str(path)}, capture_output=True, timeout=10)
        event = json.loads(completed.stdout)
        self.assertEqual(event["reason"], "socket_error", event)
        self.assertIn("path too long", event["detail"])

    def test_a_probe_answers_once_and_exits(self):
        loop = Loop(self, mode="probe")
        loop.expect("connected")
        self.assertEqual(loop.wait_exit(), 0)
        self.assertEqual({name for name, _ in loop.fake.calls}, {"mobile.workspace.list", "system.tree"})

    def test_a_probe_of_a_stopped_cmux_says_so(self):
        loop = Loop(self, plan=(), mode="probe")
        loop.expect("unavailable", reason="not_running")
        self.assertEqual(loop.wait_exit(), 0)

    def test_the_real_connector_reports_a_missing_socket(self):
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "program.py"
            source.write_text(program(), encoding="utf-8")
            completed = subprocess.run(
                [SYSTEM_PYTHON, "-I", str(source), "probe", "kevin"],
                env={"HOME": directory, "CMUX_SOCKET_PATH": directory + "/none.sock"},
                capture_output=True, timeout=10)
        event = json.loads(completed.stdout)
        self.assertEqual((event["t"], event["reason"]), ("unavailable", "not_running"), completed.stderr)
        self.assertIn(directory + "/none.sock", event["detail"])


DRIVER = """
import Foundation

// CmuxWire.swift compares inventory rows through the app's own type, which no script needs.
enum CmuxOrganization {
    static func effectiveStatus<Row>(for _: Row) -> Bool { true }
}

let arguments = CommandLine.arguments
let mode: CmuxHostLoop.Mode = arguments[1] == "probe" ? .probe : .loop
let candidates = Array(arguments.dropFirst(3))
FileHandle.standardOutput.write(
    Data(
        CmuxHostLoop.script(mode, client: "shell-test", systemPython: arguments[2], otherPythons: candidates).utf8))
"""


@unittest.skipUnless(shutil.which("swiftc"), "needs swiftc")
class ShellTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory()
        root = Path(cls.directory.name)
        (root / "main.swift").write_text(DRIVER)
        cls.driver = root / "driver"
        completed = subprocess.run(
            ["swiftc", "-swift-version", "6", "-module-cache-path", str(root / "modules"),
             str(SOURCES / "CmuxWire.swift"), str(SOURCES / "CmuxHostLoop.swift"), str(PROGRAM_FILE),
             str(root / "main.swift"), "-o", str(cls.driver)],
            capture_output=True, text=True)
        if completed.returncode != 0:
            raise AssertionError(completed.stderr)

    @classmethod
    def tearDownClass(cls):
        cls.directory.cleanup()

    def script(self, mode, system, *others):
        return subprocess.run([str(self.driver), mode, system, *others], capture_output=True, check=True).stdout

    def environment(self):
        return {"HOME": self.directory.name, "PATH": "/nonexistent",
                "CMUX_SOCKET_PATH": self.directory.name + "/none.sock"}

    def run_shell(self, shell, script):
        return subprocess.run(
            [shell, "-s"], input=script, capture_output=True, timeout=15, env=self.environment())

    def test_a_host_without_python_says_so(self):
        for shell in ("/bin/sh", "/bin/bash", "/bin/dash"):
            completed = self.run_shell(shell, self.script("loop", "/nonexistent/python3"))
            self.assertEqual(
                json.loads(completed.stdout), {"t": "unavailable", "reason": "python_missing"}, completed.stderr)

    def test_the_program_reads_what_is_written_after_its_first_line(self):
        command = json.dumps({"id": 9, "gen": 1, "cmd": "attach", "surface_id": ONE}).encode() + b"\n"
        for shell in ("/bin/sh", "/bin/bash", "/bin/dash"):
            process = subprocess.Popen(
                [shell, "-s"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                env=self.environment())
            watchdog = threading.Timer(15, process.kill)
            watchdog.start()
            try:
                process.stdin.write(self.script("loop", SYSTEM_PYTHON))
                process.stdin.flush()
                first = process.stdout.readline()
                self.assertTrue(first, shell)
                self.assertEqual(json.loads(first)["t"], "unavailable", shell)
                rest, stderr = process.communicate(command)
            finally:
                watchdog.cancel()
            events = [json.loads(line) for line in rest.splitlines()]
            self.assertEqual(
                [e["error"]["code"] for e in events if e["t"] == "result"], ["disconnected"], stderr)
            self.assertEqual(process.returncode, 0, stderr)

    def test_a_python_without_developer_tools_is_not_run(self):
        root = Path(self.directory.name)
        shim = root / "shim"
        shim.write_text("#!/bin/sh\necho ran-the-shim\n")
        shim.chmod(0o755)
        script = self.script("probe", str(shim)).replace(b"/usr/bin/xcode-select", b"/usr/bin/false")
        completed = self.run_shell("/bin/sh", script)
        self.assertEqual(json.loads(completed.stdout)["reason"], "python_missing")


if __name__ == "__main__":
    unittest.main()
