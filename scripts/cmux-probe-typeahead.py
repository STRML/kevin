#!/usr/bin/env python3
"""Sample, on the Mac, how soon cmux's own replay shows a typed character.

    /usr/bin/python3 scripts/cmux-probe-typeahead.py echo

This is a development sample and not the accepted baseline. It calls cmux directly, not through the
Host loop, so it does not read `after_seq` or check a screen's `seq` against it, and its replay
polling begins only after the `input` call has returned. The accepted key-to-first-screen number
needs the real Host loop and its fence; this script says nothing about that.

`echo` creates one unfocused workspace named heeler-spike-typeahead-*, runs a raw-mode reader that
echoes every byte it gets, types ten characters into that pane only, closes the workspace, and
prints Markdown: for each character, the time from sending it to the `input` reply, and to the
first replay (polled after the reply) that shows it.

`echo-host` is the accepted baseline: it runs the real Host loop as the app does, attaches, types
the same ten characters as `input` commands, reads each reply's `after_seq`, and times the first
`grid` event whose `seq` is above it and shows the text.

Uses only Python's standard library, and only a DEV cmux socket.
"""

from __future__ import annotations

import importlib.util
import json
import queue
import shlex
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TIMING = {"ready": 15.0, "shown": 5.0, "poll": 0.01}
TYPED = "predictive"
SCENARIOS = ("echo", "echo-host")
CLIENT = "heeler-spike-typeahead"

READER = r'''
import os, termios, tty
saved = termios.tcgetattr(0)
tty.setraw(0)
os.write(1, b"READY\r\n> ")
try:
    while True:
        data = os.read(0, 4096)
        if not data:
            break
        os.write(1, data)
finally:
    termios.tcsetattr(0, termios.TCSADRAIN, saved)
'''


def keys_probe():
    spec = importlib.util.spec_from_file_location("probe_keys", ROOT / "scripts/cmux-probe-keys.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def rows_of(reply) -> list:
    grid = reply.get("render_grid") or {}
    rows: dict = {}
    for span in sorted(grid.get("row_spans") or [], key=lambda s: (s["row"], s["column"])):
        rows[span["row"]] = rows.get(span["row"], "") + span["text"]
    return [rows[row] for row in sorted(rows)]


def shows(reply, text: str) -> bool:
    return any(row.rstrip().endswith("> " + text) for row in rows_of(reply))


def measure_echo(cmux, surface, timing) -> list:
    """One (input reply ms, first screen showing it ms) pair per character, in order."""
    results = []
    for count in range(1, len(TYPED) + 1):
        sent = time.monotonic()
        cmux.call("mobile.terminal.input", {"surface_id": surface, "text": TYPED[count - 1]})
        replied = time.monotonic()
        deadline = replied + timing["shown"]
        shown = None
        while time.monotonic() < deadline:
            reply = cmux.call("mobile.terminal.replay", {"surface_id": surface})
            if shows(reply, TYPED[:count]):
                shown = time.monotonic()
                break
            time.sleep(timing["poll"])
        results.append(((replied - sent) * 1000, None if shown is None else (shown - sent) * 1000))
    return results


class HostLoop:
    """The Host loop's program, run as the app runs it: JSON lines in, JSON lines out.

    The reader thread keeps every event and stamps it as it arrives, so nothing is dropped by being
    asked for in another order, and a reading's time is the line's own, not the consumer's."""

    def __init__(self, argv, pass_fds=()):
        self.process = subprocess.Popen(
            argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, pass_fds=pass_fds)
        self.seen: list = []
        self.changed = threading.Condition()
        self.attachments: dict = {}
        self.generation = None
        threading.Thread(target=self._read, daemon=True).start()

    @classmethod
    def running(cls, program: str):
        return cls(["/usr/bin/python3", "-I", "-u", "-c", program, "loop", CLIENT])

    def _read(self):
        for line in self.process.stdout:
            arrival = time.monotonic()
            try:
                event = json.loads(line)
            except ValueError:
                continue
            with self.changed:
                self.seen.append((arrival, event))
                self.changed.notify_all()

    def mark(self) -> int:
        """Where the next event will be: events from here on are the ones after this call."""
        with self.changed:
            return len(self.seen)

    def wait(self, matches, timeout, since=0):
        """The first event at or after `since` that `matches`, with when it arrived."""
        deadline = time.monotonic() + timeout
        position = since
        with self.changed:
            while True:
                while position < len(self.seen):
                    arrival, event = self.seen[position]
                    position += 1
                    if matches(event):
                        return arrival, event
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise TimeoutError("no matching event")
                self.changed.wait(remaining)

    def send(self, **command):
        command.setdefault("gen", self.generation)
        command.setdefault("deadline", time.clock_gettime(time.CLOCK_MONOTONIC) + 30)
        surface = command.get("surface_id")
        if command.get("cmd") in ("input", "key", "detach"):
            command.setdefault("attachment", self.attachments.get(surface, "0" * 32))
        self.process.stdin.write(json.dumps(command, ensure_ascii=False).encode() + b"\n")
        self.process.stdin.flush()

    def start(self, surface, timeout):
        """Reads the generation the loop chose for this connection, then attaches."""
        _, connected = self.wait(lambda e: e.get("t") == "connected", timeout)
        self.generation = connected["gen"]
        self.send(id=1, cmd="attach", surface_id=surface)
        _, reply = self.wait(lambda e: e.get("t") == "result" and e.get("id") == 1, timeout)
        if not reply.get("ok"):
            raise TimeoutError("attach refused: %s" % reply)
        self.attachments[surface] = reply["attachment"]

    def stop(self):
        if self.process.poll() is None:
            self.process.kill()
        self.process.wait()
        for stream in (self.process.stdin, self.process.stdout):
            try:
                stream.close()
            except OSError:
                pass


def eligible_grid(event, surface, fence, text) -> bool:
    """A screen can show a typed character only if it is numbered above the reply's fence."""
    return (event.get("t") == "grid" and event.get("surface_id") == surface and event.get("seq", 0) > fence
            and shows({"render_grid": event["grid"]}, text))


def measure_host_echo(loop, surface, timing) -> list:
    """One (input reply ms, first eligible screen showing it ms) pair per character. A screen that
    arrived before the reply counts when it is numbered above the fence; one numbered at or below
    never does. Arrival times are the reader's."""
    loop.start(surface, timing["ready"])
    loop.wait(lambda e: e.get("t") == "grid" and e.get("surface_id") == surface, timing["ready"])
    results = []
    for count in range(1, len(TYPED) + 1):
        since = loop.mark()
        sent = time.monotonic()
        loop.send(id=count + 1, cmd="input", surface_id=surface, text=TYPED[count - 1])
        replied, reply = loop.wait(
            lambda e: e.get("t") == "result" and e.get("id") == count + 1, timing["shown"] + 5, since)
        fence = reply.get("after_seq")
        shown = None
        if fence is not None:
            try:
                shown, _ = loop.wait(
                    lambda e: eligible_grid(e, surface, fence, TYPED[:count]), timing["shown"], since)
            except TimeoutError:
                shown = None
        results.append(((replied - sent) * 1000, None if shown is None else (shown - sent) * 1000))
    return results


def report(results, title, column) -> bool:
    print("\n### %s\n" % title)
    print("| char | input reply (ms) | %s (ms) |" % column)
    print("|---|---|---|")
    for index, (replied, shown) in enumerate(results):
        print("| `%s` | %.1f | %s |" % (TYPED[index], replied, "never" if shown is None else "%.1f" % shown))
    seen = [shown for _, shown in results if shown is not None]
    if seen:
        print("\nMedian: %.1f ms over %d of %d characters." % (statistics.median(seen), len(seen), len(results)))
    return len(seen) == len(results)


SAMPLE = ("Echo, cmux replay sample (not through the Host loop, no after_seq)",
          "first replay showing it, polled after the reply")
BASELINE = ("Echo through the Host loop (a screen numbered above the reply's after_seq)",
            "first newer screen showing it")


def main(argv, connect=None, timing=None, loop_factory=None) -> int:
    if len(argv) != 1 or argv[0] not in SCENARIOS:
        print(__doc__, file=sys.stderr)
        return 2
    keys = keys_probe()
    timing = dict(TIMING, **(timing or {}))
    host: dict = {"__name__": "cmux_host_loop"}
    exec(compile(keys.program(), "cmux_host_loop", "exec"), host)
    connection, path = (connect or host["connect_socket"])()
    cmux = host["Cmux"](connection, 10.0)
    with tempfile.TemporaryDirectory(prefix=keys.PREFIX) as directory:
        reader = Path(directory) / "reader.py"
        reader.write_text(READER, encoding="utf-8")
        created = cmux.call("workspace.create", {
            "title": keys.PREFIX + "typeahead-" + uuid.uuid4().hex[:6],
            "cwd": directory,
            "initial_command": "/usr/bin/python3 -I " + shlex.quote(str(reader)),
            "focus": False,
            "eager_load_terminal": True,
        })
        workspace, surface = created["workspace_id"], created["surface_id"]
        if not keys.owned(cmux, workspace, surface):
            print(
                "Workspace %s does not list as the one just created. Nothing typed, nothing closed." % workspace,
                file=sys.stderr)
            return 1
        try:
            pane = keys.Pane(host, cmux, surface, {"ready": timing["ready"]})
            if not pane.wait_for("READY"):
                print("The reader never said READY in the new pane.", file=sys.stderr)
                return 1
            print("Measured through %s." % path)
            failures = (host["Failure"], host["Lost"], host["Unavailable"], OSError, subprocess.SubprocessError)
            try:
                if argv[0] == "echo":
                    return 0 if report(measure_echo(cmux, surface, timing), *SAMPLE) else 1
                loop = (loop_factory or (lambda: HostLoop.running(keys.program())))()
                try:
                    return 0 if report(measure_host_echo(loop, surface, timing), *BASELINE) else 1
                finally:
                    loop.stop()
            except failures + (TimeoutError,) as error:
                print("\nThe %s measurement failed: %s" % (argv[0], error))
                return 1
        finally:
            cmux.call("workspace.close", {"workspace_id": workspace, "force": True})


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
