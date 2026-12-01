#!/usr/bin/env python3
"""Check scripts/cmux-probe-keys.py against a fake cmux.

The probe types into a real cmux when someone runs it, so what is checked here is
that it types only into the workspace it created and always closes it. Uses only
Python's standard library; nothing here reaches a cmux of yours.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import socket
import tempfile
import threading
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MINE_WORKSPACE = "EEEEEEEE-EEEE-4EEE-8EEE-EEEEEEEEEEEE"
MINE = "55555555-5555-4555-8555-555555555555"
THEIRS = "11111111-1111-4111-8111-111111111111"


def load():
    spec = importlib.util.spec_from_file_location("probe", ROOT / "scripts/cmux-probe-keys.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class FakePane:
    def __init__(self, ready=True, created_title=None, broken=()):
        self.broken = broken
        self.ready = ready
        self.created_title = created_title
        self.calls = []
        self.title = None
        self.rows = ["READY"] if ready else []
        self.count = 0
        self.revision = 0
        self.cut: set = set()

    def serve(self, connection):
        threading.Thread(target=self._serve, args=(connection,), daemon=True).start()

    def _serve(self, connection):
        buffer = b""
        while True:
            try:
                data = connection.recv(65536)
            except OSError:
                return
            if not data:
                return
            buffer += data
            while b"\n" in buffer:
                line, buffer = buffer.split(b"\n", 1)
                request = json.loads(line)
                reply = self.reply(request["method"], request["params"])
                reply["id"] = request["id"]
                connection.sendall(json.dumps(reply).encode() + b"\n")

    def received(self, data: bytes):
        self.count += 1
        self.rows.append("RX %d %s" % (self.count, data.hex()))

    def reply(self, method, params):
        self.calls.append((method, params))
        if method == "workspace.create":
            self.title = self.created_title or params["title"]
            return {"ok": True, "result": {"workspace_id": MINE_WORKSPACE, "surface_id": MINE}}
        if method == "mobile.workspace.list":
            return {"ok": True, "result": {"groups": [], "workspaces": [
                {"id": MINE_WORKSPACE, "title": self.title, "terminals": [{"id": MINE}]}]}}
        if method in self.broken:
            return {"ok": False, "error": {"code": "method_not_found", "message": "Unknown method"}}
        if method == "system.tree":
            surfaces = [{"id": MINE, "tty": "ttys009"}]
            return {"ok": True, "result": {"windows": [{"workspaces": [{"panes": [{"surfaces": surfaces}]}]}]}}
        if method == "mobile.terminal.replay":
            self.revision += 1
            size_state = {"participants": [{"device_name": "Someone's Mac", "device_id": "abc"}]}
            grid = {"columns": 80, "rows": 24, "render_revision": self.revision,
                    "row_space_revision": self.revision, "row_spans": [
                {"row": n, "column": 0, "text": text} for n, text in enumerate(self.rows)]}
            return {"ok": True, "result": {"render_grid": grid, "size_state": size_state}}
        if method == "terminal.participant.disconnect":
            self.cut.add(params["participant_id"])
        if method == "mobile.terminal.viewport" and "mobile:" + params["client_id"] in self.cut:
            return {"ok": False, "error": {"code": "detached", "message": "Disconnected"}}
        if method in ("mobile.terminal.input", "mobile.terminal.paste"):
            if "text" not in params:
                return {"ok": False, "error": {"code": "invalid_params", "message": "Missing text"}}
            if params["text"] in self.broken:
                pass
            elif params["text"] in ("~kitty~", "~seq~", "~alt~", "~wide~"):
                self.rows.append(params["text"].strip("~").upper())
            else:
                self.received(params["text"].replace("\n", "\r").encode())
        if method == "surface.send_key":
            self.received(b"\r")
        return {"ok": True, "result": {}}


class ProbeKeysTests(unittest.TestCase):
    def run_probe(self, pane, argv=()):
        ours, theirs = socket.socketpair()
        self.addCleanup(ours.close)
        self.addCleanup(theirs.close)
        pane.serve(ours)
        output = io.StringIO()
        with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            status = load().main(
                list(argv), connect=lambda: (theirs, "/fake"),
                processes=lambda: "9 9 9 ttys009 /usr/bin/python3\n",
                environments=lambda: "9 1 ttys009 python3 CMUX_SURFACE_ID=%s\n" % MINE,
                timing={"settle": 0.05, "ready": 0.5, "expiry": 0.05, "linger": (0.05, 0.1, 0.15)})
        return status, output.getvalue()

    def targets(self, pane):
        return {
            value for _, params in pane.calls for key, value in params.items()
            if key in ("surface_id", "workspace_id")}

    def test_measures_every_key_in_its_own_workspace_and_closes_it(self):
        pane = FakePane()
        status, output = self.run_probe(pane)
        self.assertEqual(status, 0, output)
        self.assertLessEqual(self.targets(pane), {MINE, MINE_WORKSPACE})
        created = next(p for m, p in pane.calls if m == "workspace.create")
        self.assertTrue(created["title"].startswith("heeler-spike-"))
        self.assertFalse(created["focus"])
        self.assertEqual(pane.calls[-1], ("workspace.close", {"workspace_id": MINE_WORKSPACE, "force": True}))
        keys = {p["key"] for m, p in pane.calls if m == "surface.send_key"}
        self.assertTrue({"enter", "escape", "tab", "up", "ctrl+c", "shift+enter"} <= keys, keys)
        self.assertIn("| input `x\\r` ", output)
        self.assertIn("| send_key `shift+enter` |", output)
        self.assertIn("780d", output)

    def test_types_escape_sequences_where_an_escape_key_would_show(self):
        # A legacy keyboard reader gets the same bytes from a sequence and from Escape plus its text.
        status, output = self.run_probe(FakePane())
        self.assertEqual(status, 0, output)
        kitty = output.split("### Kitty keyboard flags 1")[1].split("###")[0]
        for sent in ("\\x1b[A", "\\x1b[Z", "\\x1b[15~", "\\x1bOP", "\\x1b.", "\\x1f"):
            self.assertIn("| input `%s` |" % sent, kitty)

    def test_names_what_differs_between_replays_of_an_idle_pane(self):
        status, output = self.run_probe(FakePane())
        self.assertEqual(status, 0, output)
        self.assertIn("Fields that differ: render_revision, row_space_revision\n", output)
        self.assertIn("not ignored by the loop: row_space_revision\n", output)

    def test_names_the_foreground_process_of_its_pane(self):
        status, output = self.run_probe(FakePane())
        self.assertEqual(status, 0, output)
        self.assertIn("tty ttys009, foreground pid 9 /usr/bin/python3", output)
        self.assertIn("environment tty ttys009", output)

    def test_measures_whether_a_lapsed_size_is_given_back(self):
        pane = FakePane()
        status, output = self.run_probe(pane)
        self.assertEqual(status, 0, output)
        steps = ["0.05s later, untouched", "0.1s later, untouched", "0.15s later, untouched",
                 "after a bare clear", "after the loop's restore"]
        positions = [output.index("| %s |" % step) for step in steps]
        self.assertEqual(positions, sorted(positions))
        self.assertEqual(
            [p["clear"] for m, p in pane.calls
             if m == "mobile.terminal.viewport" and p["client_id"] == "heeler-spike-probe" and "clear" in p],
            [True, True])

    def test_measures_what_a_disconnect_of_its_own_viewer_stops(self):
        pane = FakePane()
        status, output = self.run_probe(pane)
        self.assertEqual(status, 0, output)
        disconnected = [p["participant_id"] for m, p in pane.calls if m == "terminal.participant.disconnect"]
        self.assertEqual(
            disconnected, ["mobile:heeler-spike-probe-cut", "mobile:heeler-spike-probe-cut-unsized"])
        self.assertIn("| viewport, no size | refused: detached |", output)
        self.assertIn("| clear | refused: detached |", output)
        self.assertLessEqual(self.targets(pane), {MINE, MINE_WORKSPACE})

    def test_saves_replays_of_its_own_pane_when_asked(self):
        pane = FakePane()
        with tempfile.TemporaryDirectory() as directory:
            status, output = self.run_probe(pane, ["--fixtures", directory])
            self.assertEqual(status, 0, output)
            saved = {path.name: json.loads(path.read_text()) for path in Path(directory).iterdir()}
        self.assertEqual(
            set(saved),
            {"cmux-replay-%s.json" % n for n in ("scrollback", "scrollback-screen", "alternate", "wide")})
        self.assertTrue(all("render_grid" in reply for reply in saved.values()))
        self.assertNotIn("Someone", json.dumps(saved))
        self.assertLessEqual(self.targets(pane), {MINE, MINE_WORKSPACE})

    def test_a_section_that_fails_costs_no_other(self):
        pane = FakePane(broken=("system.tree", "~seq~"))
        with tempfile.TemporaryDirectory() as directory:
            status, output = self.run_probe(pane, ["--fixtures", directory])
            self.assertEqual(
                {p.name for p in Path(directory).iterdir()},
                {"cmux-replay-alternate.json", "cmux-replay-wide.json"}, output)
        self.assertEqual(status, 1, output)
        for expected in ("| send_key `enter` |", "Fields that differ", "foreground process failed",
                         "never printed SEQ", "### Viewport lease", "Replay: "):
            self.assertIn(expected, output)
        self.assertLess(output.index("| send_key `enter` |"), output.index("Fields that differ"))
        self.assertEqual(pane.calls[-1][0], "workspace.close")

    def test_closes_the_workspace_when_the_reader_never_starts(self):
        pane = FakePane(ready=False)
        status, output = self.run_probe(pane)
        self.assertEqual(status, 1, output)
        self.assertEqual([m for m, _ in pane.calls if m.endswith("input") or m == "surface.send_key"], [])
        self.assertEqual(pane.calls[-1][0], "workspace.close")

    def test_leaves_a_workspace_that_is_not_named_as_its_own(self):
        pane = FakePane(created_title="my work")
        status, output = self.run_probe(pane)
        self.assertEqual(status, 1, output)
        self.assertEqual([m for m, _ in pane.calls], ["workspace.create", "mobile.workspace.list"])


if __name__ == "__main__":
    unittest.main()
