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

Uses only Python's standard library, and only a DEV cmux socket.
"""

from __future__ import annotations

import importlib.util
import shlex
import statistics
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
TIMING = {"ready": 15.0, "shown": 5.0, "poll": 0.01}
TYPED = "predictive"
SCENARIOS = ("echo",)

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


def report(results) -> bool:
    print("\n### Echo, cmux replay sample (not through the Host loop, no after_seq)\n")
    print("| char | input reply (ms) | first replay showing it, polled after the reply (ms) |")
    print("|---|---|---|")
    for index, (replied, shown) in enumerate(results):
        print("| `%s` | %.1f | %s |" % (TYPED[index], replied, "never" if shown is None else "%.1f" % shown))
    seen = [shown for _, shown in results if shown is not None]
    if seen:
        print("\nMedian to the first replay showing it: %.1f ms over %d of %d characters." % (
            statistics.median(seen), len(seen), len(results)))
    return len(seen) == len(results)


def main(argv, connect=None, timing=None) -> int:
    if argv not in (["echo"],):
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
                return 0 if report(measure_echo(cmux, surface, timing)) else 1
            except failures as error:
                print("\nThe echo measurement failed: %s" % error)
                return 1
        finally:
            cmux.call("workspace.close", {"workspace_id": workspace, "force": True})


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
