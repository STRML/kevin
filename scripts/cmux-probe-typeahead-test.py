#!/usr/bin/env python3
"""Check scripts/cmux-probe-typeahead.py against a fake cmux.

The probe types into a real cmux when someone runs it, so what is checked here is that it types
only into the workspace it created, always closes it, and reports what the pane showed. Uses only
Python's standard library; nothing here reaches a cmux of yours.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import socket
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, ROOT / "scripts" / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


KEYS_TEST = load("probe_keys_test", "cmux-probe-keys-test.py")
HOST_TEST = load("host_loop_test", "cmux-host-loop-test.py")
PROBE = load("probe_typeahead", "cmux-probe-typeahead.py")
MINE = KEYS_TEST.MINE
MINE_WORKSPACE = KEYS_TEST.MINE_WORKSPACE


class EchoPane(KEYS_TEST.FakePane):
    """A pane whose reader echoes what it is typed, after `lag` replays that still show the old line."""

    def __init__(self, lag=0, **kwargs):
        super().__init__(**kwargs)
        self.line = ""
        self.lag = lag
        self.pending = []

    def reply(self, method, params):
        if method == "mobile.terminal.input" and params.get("text") not in (None, *self.broken):
            self.calls.append((method, params))
            self.line += params["text"]
            self.pending = [self.lag, "> " + self.line]
            return {"ok": True, "result": {}}
        if method == "mobile.terminal.replay" and self.pending:
            if self.pending[0] > 0:
                self.pending[0] -= 1
            else:
                self.rows = ["READY", self.pending[1]]
                self.pending = []
        return super().reply(method, params)


class ProbeTypeaheadTests(unittest.TestCase):
    def run_probe(self, pane, argv=("echo",)):
        ours, theirs = socket.socketpair()
        self.addCleanup(ours.close)
        self.addCleanup(theirs.close)
        pane.serve(ours)
        output = io.StringIO()
        with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            status = PROBE.main(
                list(argv), connect=lambda: (theirs, "/fake"),
                timing={"ready": 0.5, "shown": 0.1, "poll": 0.001})
        return status, output.getvalue()

    def test_types_the_text_a_character_at_a_time_in_its_own_workspace_and_closes_it(self):
        pane = EchoPane()
        status, output = self.run_probe(pane)
        self.assertEqual(status, 0, output)
        typed = [p["text"] for m, p in pane.calls if m == "mobile.terminal.input"]
        self.assertEqual("".join(typed), PROBE.TYPED)
        self.assertTrue(all(len(text) == 1 for text in typed))
        targets = {
            value for _, params in pane.calls for key, value in params.items()
            if key in ("surface_id", "workspace_id")}
        self.assertLessEqual(targets, {MINE, MINE_WORKSPACE})
        created = next(p for m, p in pane.calls if m == "workspace.create")
        self.assertTrue(created["title"].startswith("heeler-spike-typeahead-"))
        self.assertFalse(created["focus"])
        self.assertEqual(pane.calls[-1], ("workspace.close", {"workspace_id": MINE_WORKSPACE, "force": True}))

    def test_reports_one_row_for_each_character_and_a_median(self):
        status, output = self.run_probe(EchoPane(lag=3))
        self.assertEqual(status, 0, output)
        for character in PROBE.TYPED:
            self.assertIn("| `%s` |" % character, output)
        self.assertIn("Median:", output)
        self.assertIn("over 10 of 10 characters", output)

    def test_a_character_that_never_shows_fails_the_run_and_still_closes_the_workspace(self):
        pane = EchoPane(lag=10 ** 9)
        status, output = self.run_probe(pane)
        self.assertEqual(status, 1, output)
        self.assertIn("| never |", output)
        self.assertEqual(pane.calls[-1][0], "workspace.close")

    def test_an_unknown_scenario_types_nothing(self):
        pane = EchoPane()
        status, output = self.run_probe(pane, argv=("ink",))
        self.assertEqual(status, 2, output)
        self.assertEqual(pane.calls, [])

    def test_leaves_a_workspace_that_is_not_named_as_its_own(self):
        pane = EchoPane(created_title="my work")
        status, output = self.run_probe(pane)
        self.assertEqual(status, 1, output)
        self.assertEqual([m for m, _ in pane.calls], ["workspace.create", "mobile.workspace.list"])

    def test_closes_the_workspace_when_the_reader_never_starts(self):
        pane = EchoPane(ready=False)
        status, output = self.run_probe(pane)
        self.assertEqual(status, 1, output)
        self.assertEqual([m for m, _ in pane.calls if m.endswith("input")], [])
        self.assertEqual(pane.calls[-1][0], "workspace.close")


class EchoFake(HOST_TEST.FakeCmux):
    """A cmux whose pane echoes what is typed into it, unless `mute`."""

    def __init__(self, mute=False):
        super().__init__()
        self.mute = mute
        self.screens[HOST_TEST.ONE] = "> "

    def _mobile_terminal_input(self, params):
        with self.lock:
            if not self.mute and params["surface_id"] in self.screens:
                self.screens[params["surface_id"]] += params["text"]
        return super()._mobile_terminal_input(params)


class ProbeHostLoopTests(unittest.TestCase):
    GENERATION = 424242424242

    def real_loop(self, fake):
        """The probe's own HostLoop wrapper, driving the Host loop program over the fake cmux, with a
        generation the loop picked and that is not 1."""
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        source = Path(directory.name) / "program.py"
        source.write_text(HOST_TEST.program(), encoding="utf-8")
        (Path(directory.name) / "program.py.ps").write_text(HOST_TEST.PROCESSES, encoding="utf-8")
        (Path(directory.name) / "program.py.env").write_text("", encoding="utf-8")
        ours, theirs = socket.socketpair()
        fake.serve(ours)
        self.addCleanup(theirs.close)
        fake.discarded = True
        self.addCleanup(fake.discard)
        options = {"state_dir": fake.state.name, "helper_dir": fake.helper.name, "first_generation": self.GENERATION}
        timing = dict(HOST_TEST.TIMING, poll=0.02)
        loop = PROBE.HostLoop(
            [HOST_TEST.SYSTEM_PYTHON, "-I", "-u", "-c", HOST_TEST.BOOTSTRAP, str(source), json.dumps([theirs.fileno()]),
             json.dumps(timing), json.dumps(options), "loop", PROBE.CLIENT],
            pass_fds=[theirs.fileno()])
        self.addCleanup(loop.stop)
        return loop

    def measure(self, loop):
        return PROBE.measure_host_echo(loop, HOST_TEST.ONE, {"ready": 5.0, "shown": 0.6, "poll": 0.001})

    def test_the_real_wrapper_attaches_and_types_with_the_generation_the_loop_chose(self):
        loop = self.real_loop(EchoFake())
        results = self.measure(loop)
        self.assertGreater(loop.generation, self.GENERATION)
        self.assertNotEqual(loop.generation, 1)
        self.assertEqual(len(results), len(PROBE.TYPED))
        self.assertTrue(all(shown is not None for _, shown in results), results)

    def test_a_pane_that_never_shows_the_character_is_never(self):
        results = self.measure(self.real_loop(EchoFake(mute=True)))
        self.assertTrue(all(shown is None for _, shown in results), results)

    def test_the_run_prints_the_baseline_table_and_fails_when_a_character_never_shows(self):
        output = io.StringIO()
        with contextlib.redirect_stdout(output):
            PROBE.report([(1.0, 2.0), (1.0, None)], *PROBE.BASELINE)
        self.assertIn("a screen numbered above the reply's after_seq", output.getvalue())
        self.assertIn("| never |", output.getvalue())


class ScriptedLoop:
    """A loop that replays events with arrival times, to test what the measurement counts."""

    def __init__(self, script):
        self.script = script
        self.seen: list = []
        self.clock = 0.0
        self.generation = 7

    def mark(self):
        return len(self.seen)

    def start(self, surface, timeout):
        self.seen.append((0.0, {"t": "grid", "surface_id": surface, "seq": 1, "grid": row("> ")}))

    def wait(self, matches, timeout, since=0):
        for arrival, event in self.seen[since:]:
            if matches(event):
                return arrival, event
        raise TimeoutError("no matching event")

    def send(self, **command):
        self.seen.extend(self.script(command, len(self.seen)))

    def stop(self):
        pass


def row(text):
    return {"row_spans": [{"row": 0, "column": 0, "text": text}]}


class MeasurementCountingTests(unittest.TestCase):
    TIMING = {"ready": 1.0, "shown": 0.05, "poll": 0.001}

    def run_measurement(self, grids, fence):
        """One character at a time: the reply carries `fence`; `grids` are (dt, seq) screens showing it."""
        def script(command, _):
            number = command["id"] - 1
            text = "> " + PROBE.TYPED[:number]
            now = time.monotonic()
            reply = {"t": "result", "id": command["id"], "ok": True, "after_seq": fence}
            events = [(now + dt, {"t": "grid", "surface_id": "S", "seq": seq, "grid": row(text)}) for dt, seq in grids]
            events.append((now + 0.010, reply))
            return sorted(events, key=lambda item: item[0])
        return PROBE.measure_host_echo(ScriptedLoop(script), "S", self.TIMING)

    def test_a_screen_that_arrived_before_the_reply_counts_when_it_is_above_the_fence(self):
        results = self.run_measurement([(0.004, 3)], fence=2)
        self.assertTrue(all(shown is not None and shown < replied for replied, shown in results), results)

    def test_a_screen_numbered_at_the_fence_never_counts(self):
        results = self.run_measurement([(0.004, 2), (0.020, 1)], fence=2)
        self.assertTrue(all(shown is None for _, shown in results), results)

    def test_a_screen_after_the_reply_counts_from_its_own_arrival(self):
        results = self.run_measurement([(0.030, 3)], fence=2)
        self.assertTrue(all(shown is not None and shown > replied for replied, shown in results), results)


if __name__ == "__main__":
    unittest.main()
