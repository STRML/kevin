#!/usr/bin/env python3
"""Measure what a program in a cmux pane receives for each way of typing.

Run it on the Mac, from a process cmux admits:

    /usr/bin/python3 scripts/cmux-probe-keys.py

It creates one unfocused workspace named heeler-spike-keys-*, runs a raw-mode
byte reader in it, types into that pane only, closes the workspace, and prints
Markdown for docs/research/cmux-socket-observations.md. It reports the bytes each
way of typing delivers, which grid fields change on an idle pane, the pane's tty
and foreground process, how a phone-sized viewport lapses, and what disconnecting
that viewer on the Mac then refuses. `--fixtures DIR`
also saves replays of that pane: scrollback, alternate screen and wide text.

`--program` prints the host loop's program instead, for the sshd check:

    scripts/cmux-probe-keys.py --program | ssh <host> /usr/bin/python3 -I - probe kevin

Uses only Python's standard library.
"""

from __future__ import annotations

import json
import re
import shlex
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PROGRAM_FILE = ROOT / "Sources/Heeler/Transport/Cmux/CmuxHostLoop+Script.swift"
PREFIX = "heeler-spike-"
CLIENT = "heeler-spike-probe"
KITTY = "~kitty~"
TIMING = {"settle": 0.7, "ready": 15.0, "expiry": 7.0, "linger": (5.0, 15.0, 30.0)}
RECEIVED = re.compile(r"RX (\d+) ([0-9a-f]+)")

READER = r'''
import os, termios, tty
saved = termios.tcgetattr(0)
tty.setraw(0)
os.write(1, b"\x1b[?2004hREADY\r\n")
count = 0
try:
    while True:
        data = os.read(0, 4096)
        if not data:
            break
        if data == b"~kitty~":
            os.write(1, b"\x1b[>1uKITTY\r\n")
            continue
        if data == b"~seq~":
            os.write(1, b"".join(b"%d\r\n" % n for n in range(1, 301)) + b"SEQ\r\n")
            continue
        if data == b"~alt~":
            os.write(1, b"\x1b[?1049h\x1b[2J\x1b[HALT\r\n~\r\n~\r\n")
            continue
        if data == b"~wide~":
            text = "\u6f22\u5b57 \U0001f469\u200d\U0001f4bb e\u0301 WIDE"
            os.write(1, b"\x1b[?1049l\r\n" + text.encode() + b"\r\n")
            continue
        for start in range(0, len(data), 16):
            count += 1
            os.write(1, ("RX %d %s\r\n" % (count, data[start:start + 16].hex())).encode())
finally:
    termios.tcsetattr(0, termios.TCSADRAIN, saved)
'''

TEXTS = [
    "a", "\r", "x\r", "x\r", "x\r", "x\r", "x\r", "\n", "\r\n", "\t", "\x1b", "\x1b[A", "\x1b[Z",
    "\x7f", "\x03", "\x12", "é漢👩‍💻é", "one\ntwo", "\x1b[200~one\ntwo\x1b[201~",
]
PASTES = ["one\ntwo", "é漢👩‍💻"]
MODIFIED_KEYS = [
    "ctrl+c", "ctrl+d", "ctrl+r", "ctrl+u", "ctrl+\\", "ctrl+enter", "shift+left", "ctrl+shift+up", "alt+e",
    "alt+backspace",
]
# Typed with the kitty keyboard on, where an Escape key press reads differently from the byte.
ESCAPED = [
    "\x1b", "\x1b[A", "\x1b[1;5H", "\x1b[Z", "\x1b[2~", "\x1b[15~", "\x1bOP", "\x1b.", "\x1f", "\x1e",
]
KITTY_KEYS = ["enter", "shift+enter", "alt+enter", "ctrl+enter", "escape", "tab", "shift+tab", "ctrl+c"]


def program() -> str:
    text = PROGRAM_FILE.read_text(encoding="utf-8")
    start = text.index('#"""\n') + len('#"""\n')
    return text[start:text.index('\n"""#', start)] + "\n"


class Pane:
    def __init__(self, host, cmux, surface, timing):
        self.host = host
        self.cmux = cmux
        self.surface = surface
        self.timing = timing

    def replay(self, **extra):
        return self.cmux.call("mobile.terminal.replay", dict(surface_id=self.surface, **extra))

    def screen(self) -> str:
        grid = self.replay().get("render_grid") or {}
        rows: dict = {}
        for span in sorted(grid.get("row_spans") or [], key=lambda s: (s["row"], s["column"])):
            rows[span["row"]] = rows.get(span["row"], "") + span["text"]
        return "\n".join(rows[row] for row in sorted(rows))

    def chunks(self) -> dict:
        return {int(number): data for number, data in RECEIVED.findall(self.screen())}

    def wait_for(self, word: str) -> bool:
        deadline = time.monotonic() + self.timing["ready"]
        while time.monotonic() < deadline:
            if word in self.screen():
                return True
            time.sleep(0.1)
        return False

    def measure(self, method, params) -> str:
        before = max(self.chunks(), default=0)
        try:
            self.cmux.call(method, dict(surface_id=self.surface, **params))
        except self.host["Failure"] as error:
            return "refused: %s %s" % (error.code, error.message)
        time.sleep(self.timing["settle"])
        after = self.chunks()
        return "".join(after[n] for n in sorted(after) if n > before) or "nothing"


def shown(text: str) -> str:
    return repr(text)[1:-1]


def typed(text):
    return ("input `%s`" % shown(text), "mobile.terminal.input", {"text": text})


def pressed(key):
    return ("send_key `%s`" % key, "surface.send_key", {"key": key})


def measure_keys(pane) -> bool:
    cases = [typed(text) for text in TEXTS]
    cases += [
        ("paste `%s`" % shown(text), "mobile.terminal.paste", {"text": text, "submit_key": "none"})
        for text in PASTES]
    cases.append(("input `{bytes}`", "mobile.terminal.input", {"bytes": "Aw=="}))
    cases += [pressed(key) for key in list(pane.host["KEYS"].values()) + MODIFIED_KEYS]
    cases += [typed(text) for text in pane.host["TYPED_KEYS"].values()]
    table(pane, "Bracketed paste on, legacy keyboard", cases)

    pane.cmux.call("mobile.terminal.input", {"surface_id": pane.surface, "text": KITTY})
    if not pane.wait_for("KITTY"):
        print("The kitty keyboard pass did not start.")
        return False
    cases = [pressed(key) for key in KITTY_KEYS] + [typed(text) for text in ["\r"] + ESCAPED]
    table(pane, "Kitty keyboard flags 1", cases)
    return True


def table(pane, title, cases):
    """Printed row by row, so a failure keeps what was measured."""
    print("\n### %s\n" % title)
    print("| sent | program received (hex) |")
    print("|---|---|")
    for sent, method, params in cases:
        print("| %s | %s |" % (sent.replace("|", "\\|"), pane.measure(method, params)))


def sizing(result) -> str:
    grid = result.get("render_grid") or {}
    state = result.get("size_state")
    participants = [(p.get("id"), p.get("viewport")) for p in (state or {}).get("participants") or []]
    mode = ((state or {}).get("policy") or {}).get("mode")
    return "%sx%s, size_state %s, policy %s, %s" % (
        grid.get("columns"), grid.get("rows"), "present" if state else "absent", mode, participants)


def measure_idle(pane):
    grids = []
    for _ in range(10):
        grids.append(pane.replay().get("render_grid") or {})
        time.sleep(0.1)
    keys = sorted({key for grid in grids for key in grid})
    differ = [key for key in keys if any(grid.get(key) != grids[0].get(key) for grid in grids)]
    extra = [key for key in differ if key not in pane.host["CAPTURE_COUNTERS"]]
    print("\nIdle pane, 10 replays. Fields that differ: %s" % (", ".join(differ) or "none"))
    print("Of those, not ignored by the loop: %s" % (", ".join(extra) or "none"))


def measure_foreground(pane, processes, environments):
    tty = pane.host["ttys_of"](pane.cmux.call("system.tree", {"all_windows": True})).get(pane.surface)
    pid, command = pane.host["foreground_by_tty"](processes()).get(tty, (None, None))
    print("\nsystem.tree tty %s, foreground pid %s %s" % (tty, pid, command))
    found = pane.host["ttys_by_environment"](environments()).get(pane.surface)
    pid, command = pane.host["foreground_by_tty"](processes()).get(found, (None, None))
    print("environment tty %s, foreground pid %s %s" % (found, pid, command))


def save_fixtures(pane, directory) -> bool:
    cases = [
        ("~seq~", "SEQ", {"scrollback": {}, "scrollback-screen": {"anchor": "screen"}}),
        ("~alt~", "ALT", {"alternate": {}}),
        ("~wide~", "WIDE", {"wide": {}}),
    ]
    complete = True
    for command, word, saved in cases:
        pane.cmux.call("mobile.terminal.input", {"surface_id": pane.surface, "text": command})
        if not pane.wait_for(word):
            print("The reader never printed %s." % word, file=sys.stderr)
            complete = False
            continue
        for name, params in saved.items():
            path = Path(directory) / ("cmux-replay-%s.json" % name)
            # size_state names the devices watching the pane.
            reply = {key: value for key, value in pane.replay(**params).items() if key != "size_state"}
            path.write_text(json.dumps(reply, ensure_ascii=False, indent=1), encoding="utf-8")
            print("Saved %s" % path)
    return complete


def measure_viewport(pane):
    rows = [("before", sizing(pane.replay()))]
    lease = dict(client_id=CLIENT, viewport_columns=50, viewport_rows=20)
    try:
        pane.replay(**lease)
    except pane.host["Failure"] as error:
        rows.append(("replay with viewport", "refused: %s" % error.code))
    time.sleep(pane.timing["settle"])
    rows.append(("plain replay after a viewport replay", sizing(pane.replay())))
    time.sleep(pane.timing["expiry"])
    rows.append(("after %ss without renewal" % pane.timing["expiry"], sizing(pane.replay())))
    # Whether cmux gives the pane back by itself, and how late.
    waited = 0.0
    for later in pane.timing["linger"]:
        time.sleep(later - waited)
        waited = later
        rows.append(("%gs later, untouched" % later, sizing(pane.replay())))
    pane.cmux.call("mobile.terminal.viewport", {"surface_id": pane.surface, "client_id": CLIENT, "clear": True})
    time.sleep(pane.timing["settle"])
    rows.append(("after a bare clear", sizing(pane.replay())))
    pane.host["restore"](pane.cmux.call, pane.surface, CLIENT)
    time.sleep(pane.timing["settle"])
    rows.append(("after the loop's restore", sizing(pane.replay())))
    print("\n### Viewport lease\n\n| step | grid |\n|---|---|")
    for step, found in rows:
        print("| %s | %s |" % (step, found))


def measure_disconnect(pane):
    """Disconnects a viewer of its own, as the Mac's user would, and asks what still answers."""
    client = CLIENT + "-cut"
    sized = dict(client_id=client, viewport_columns=50, viewport_rows=20)
    steps = [
        ("size it", "mobile.terminal.replay", sized),
        ("disconnect it", "terminal.participant.disconnect", {"participant_id": "mobile:" + client}),
        ("viewport, no size", "mobile.terminal.viewport", {"client_id": client}),
        ("replay with its size", "mobile.terminal.replay", sized),
        ("input from it", "mobile.terminal.input", {"client_id": client, "text": "a"}),
        ("clear", "mobile.terminal.viewport", {"client_id": client, "clear": True}),
        ("viewport after the clear", "mobile.terminal.viewport", {"client_id": client}),
        ("disconnect a name that never sized", "terminal.participant.disconnect",
         {"participant_id": "mobile:" + client + "-unsized"}),
        ("a plain replay", "mobile.terminal.replay", {}),
    ]
    print("\n### Disconnect on the Mac\n\n| step | answer |\n|---|---|")
    for step, method, params in steps:
        try:
            reply = pane.cmux.call(method, dict(surface_id=pane.surface, **params))
        except pane.host["Failure"] as error:
            found = "refused: %s" % error.code
        else:
            found = "ok, " + sizing(reply) if "render_grid" in reply else "ok"
        print("| %s | %s |" % (step, found))
        time.sleep(pane.timing["settle"])


def measure_replay(pane):
    started = time.monotonic()
    size = 0
    for _ in range(30):
        size = len(json.dumps(pane.replay()))
    print("\nReplay: %.1f ms each over 30 calls, %d bytes of JSON." % (
        (time.monotonic() - started) / 30 * 1000, size))


def owned(cmux, workspace, surface) -> bool:
    for entry in cmux.call("mobile.workspace.list", {}).get("workspaces") or []:
        if entry.get("id") == workspace:
            return str(entry.get("title", "")).startswith(PREFIX) and any(
                t.get("id") == surface for t in entry.get("terminals") or [])
    return False


def main(argv, connect=None, timing=None, processes=None, environments=None) -> int:
    if argv == ["--program"]:
        sys.stdout.write(program())
        return 0
    fixtures = argv[1] if len(argv) == 2 and argv[0] == "--fixtures" else None
    if argv and fixtures is None:
        print(__doc__, file=sys.stderr)
        return 2
    timing = dict(TIMING, **(timing or {}))
    host: dict = {"__name__": "cmux_host_loop"}
    exec(compile(program(), "cmux_host_loop", "exec"), host)
    connection, path = (connect or host["connect_socket"])()
    cmux = host["Cmux"](connection, 10.0)
    with tempfile.TemporaryDirectory(prefix=PREFIX) as directory:
        reader = Path(directory) / "reader.py"
        reader.write_text(READER, encoding="utf-8")
        created = cmux.call("workspace.create", {
            "title": PREFIX + "keys-" + uuid.uuid4().hex[:6],
            "cwd": directory,
            "initial_command": "/usr/bin/python3 -I " + shlex.quote(str(reader)),
            "focus": False,
            "eager_load_terminal": True,
        })
        workspace, surface = created["workspace_id"], created["surface_id"]
        if not owned(cmux, workspace, surface):
            print(
                "Workspace %s does not list as the one just created. Nothing typed, nothing closed." % workspace,
                file=sys.stderr)
            return 1
        try:
            pane = Pane(host, cmux, surface, timing)
            if not pane.wait_for("READY"):
                print("The reader never said READY in the new pane.", file=sys.stderr)
                return 1
            print("Measured through %s." % path)
            sections = [
                ("keys", lambda: measure_keys(pane)),
                ("idle pane", lambda: measure_idle(pane)),
                ("foreground process", lambda: measure_foreground(
                    pane, processes or host["list_processes"], environments or host["list_environments"])),
                ("fixtures", lambda: save_fixtures(pane, fixtures) if fixtures else True),
                ("viewport", lambda: measure_viewport(pane)),
                ("disconnect", lambda: measure_disconnect(pane)),
                ("replay timing", lambda: measure_replay(pane)),
            ]
            failures = (
                host["Failure"], host["Lost"], host["Unavailable"], OSError, subprocess.SubprocessError)
            complete = True
            for name, section in sections:
                try:
                    complete = section() is not False and complete
                except failures as error:
                    print("\nThe %s failed: %s" % (name, error))
                    complete = False
            return 0 if complete else 1
        finally:
            cmux.call("workspace.close", {"workspace_id": workspace, "force": True})


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
