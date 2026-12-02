#!/usr/bin/env python3
"""Measure what a cmux DEV app exposes for native scrolling: scrollback depth and cost, and frame sequences.

    /usr/bin/python3 scripts/cmux-scrollback-probe.py history --socket /tmp/cmux-debug-<tag>.sock
    /usr/bin/python3 scripts/cmux-scrollback-probe.py frames --socket ... --surface <uuid> --out frames.jsonl
    /usr/bin/python3 scripts/cmux-scrollback-probe.py frames --socket ... --surface <uuid> --wheel 60 --confirm-fixture

Run it on the Mac from a process the DEV app admits. Only Python's standard library.

history  Creates one unfocused workspace named heeler-spike-scrollback-*, prints 30,000 numbered lines in its
         shell, and asks for replays with max_scrollback_rows of 0, 240, 1000, 5000 and 20000. Per ask it prints
         the requested and the returned scrollback_rows, round trip ms, JSON bytes, history_rows,
         row_space_revision, whether the scrollback numbers are contiguous, and the seam: the last scrollback
         number plus one against the first numbered row of the live viewport. Then it prints 50 lines and checks
         history_rows grew by those, and prints 600 lines between two replays to record the index, the revision
         and the gap between what the first replay held and what the next 240-row replay holds. Closes the
         workspace.
frames   Samples replays (anchor "screen") of the surface you name and writes one JSON line per frame that
         differs in any way: geometry, screen, history_rows, row_space_revision, any revision field, or the
         raw row_spans, not only the text. A baseline frame is written before the first wheel. --wheel N sends N
         SGR wheel events and needs --confirm-fixture: use it only on a dedicated DEV pane you created for this
         (the program redraws, and a real session scrolls). The file holds that pane's screen text, so keep it
         private.

Timings in `frames` are a serial loop: one replay, then at most one wheel input per turn. `replay_ms` and
`input_ms` are the calls' own round trips; `wheel_at_ms` is when each wheel was actually sent, so the real wheel
cadence is read from the `wheel` lines, not from --gap-ms. A wheel input call returning is not a redraw: the
capture runs on for --settle-ms (default 1500) after the last wheel, and the summary says how many frames
arrived after it, and flags a run where none did.
"""

from __future__ import annotations

import argparse
import json
import os
import socket
import sys
import tempfile
import time
import unicodedata
import uuid
from pathlib import Path

SOCKET_PREFIX = "cmux-debug"
PREFIX = "heeler-spike-scrollback-"
FORMAT = "cmux.render-grid.v1"
REVISION_KEYS = ("history_rows", "row_space_revision", "render_revision", "terminal_theme_revision")
# An idle pane changes only these two between replays, so they are recorded and never make a frame.
VOLATILE_KEYS = ("render_revision", "terminal_theme_revision")
WIRE_KEYS = (
    "surface_id", "anchor", "render_epoch", "full", "styles", "modes", "terminal_theme", "terminal_foreground",
    "terminal_background", "terminal_cursor_color")


class Cmux:
    def __init__(self, path):
        self.sock = socket.socket(socket.AF_UNIX)
        self.sock.settimeout(20)
        self.sock.connect(path)
        self.buffer = b""
        self.next_id = 0

    def call(self, method, params):
        self.next_id += 1
        line = json.dumps({"id": self.next_id, "method": method, "params": params}) + "\n"
        self.sock.sendall(line.encode())
        while b"\n" not in self.buffer:
            chunk = self.sock.recv(1 << 20)
            if not chunk:
                raise OSError("cmux closed the connection")
            self.buffer += chunk
        raw, _, self.buffer = self.buffer.partition(b"\n")
        reply = json.loads(raw)
        if not reply.get("ok"):
            raise RuntimeError("%s: %s" % (method, reply.get("error")))
        return reply["result"], len(raw)

    def close(self):
        self.sock.close()


def find_grid(node):
    if isinstance(node, dict):
        if node.get("format") == FORMAT:
            return node
        for value in node.values():
            found = find_grid(value)
            if found:
                return found
    elif isinstance(node, list):
        for value in node:
            found = find_grid(value)
            if found:
                return found
    return None


def char_width(char):
    if unicodedata.combining(char) or unicodedata.category(char) in ("Mn", "Me", "Cf"):
        return 0
    return 2 if unicodedata.east_asian_width(char) in ("W", "F") else 1


def span_width(span):
    return span.get("cell_width") or sum(char_width(char) for char in span["text"])


def rows_of(spans, count):
    """One string per row. Each span starts at its cell column, so a wide or combining glyph before it does
    not shift it: padding is counted in cells, never in Python characters."""
    lines = [""] * count
    edge = [0] * count
    for span in sorted(spans or [], key=lambda item: (item["row"], item["column"])):
        row = span["row"]
        if 0 <= row < count:
            lines[row] += " " * max(0, span["column"] - edge[row]) + span["text"]
            edge[row] = max(edge[row], span["column"]) + span_width(span)
    return lines


def replay(cmux, surface, scrollback):
    started = time.perf_counter()
    result, size = cmux.call("mobile.terminal.replay", {
        "surface_id": surface, "anchor": "screen", "max_scrollback_rows": scrollback})
    return find_grid(result), (time.perf_counter() - started) * 1000, size


def numbers(lines):
    found = []
    for line in lines:
        text = line.strip()
        found.append(int(text[4:]) if text.startswith("row ") and text[4:].isdigit() else None)
    return found


def contiguous(values):
    known = [value for value in values if value is not None]
    return bool(known) and len(known) == len(values) and all(b == a + 1 for a, b in zip(known, known[1:]))


def first_known(values):
    return next((value for value in values if value is not None), None)


def last_known(values):
    return next((value for value in reversed(values) if value is not None), None)


def describe(grid):
    history = numbers(rows_of(grid.get("scrollback_spans"), grid.get("scrollback_rows", 0)))
    live = numbers(rows_of(grid.get("row_spans"), grid.get("rows", 0)))
    return {
        "returned": grid.get("scrollback_rows", 0), "history_rows": grid.get("history_rows"),
        "row_space_revision": grid.get("row_space_revision"), "contiguous": contiguous(history),
        "first": first_known(history), "last": last_known(history), "live_first": first_known(live)}


def seam(info):
    if info["last"] is None or info["live_first"] is None:
        return "n/a"
    return "ok" if info["last"] + 1 == info["live_first"] else "BROKEN %s->%s" % (info["last"], info["live_first"])


def send(cmux, surface, text):
    cmux.call("mobile.terminal.input", {"surface_id": surface, "text": text})


def history(cmux, home):
    created, _ = cmux.call("workspace.create", {
        "title": PREFIX + uuid.uuid4().hex[:6], "cwd": home, "focus": False, "eager_load_terminal": True})
    workspace, surface = created["workspace_id"], created["surface_id"]
    try:
        time.sleep(1.5)
        send(cmux, surface, "clear; seq -f 'row %g' 1 30000\r")
        time.sleep(4)
        print("asked  returned  ms      json_bytes  history_rows  row_space  contiguous  first..last  seam")
        for ask in (0, 240, 1000, 5000, 20000):
            grid, ms, size = replay(cmux, surface, ask)
            if grid is None:
                print("%-6d no grid in the reply" % ask)
                continue
            info = describe(grid)
            print("%-6d %-9d %-7.1f %-11d %-13s %-10s %-11s %s..%s  %s" % (
                ask, info["returned"], ms, size, info["history_rows"], info["row_space_revision"],
                info["contiguous"], info["first"], info["last"], seam(info)))
        before = describe(replay(cmux, surface, 5000)[0])
        send(cmux, surface, "seq -f 'row %g' 30001 30050\r")
        time.sleep(1.5)
        after = describe(replay(cmux, surface, 5000)[0])
        print("50 more lines: history_rows %s -> %s (grew %s, expect 50 or 51), row_space %s -> %s, newest %s, seam %s" % (
            before["history_rows"], after["history_rows"], (after["history_rows"] or 0) - (before["history_rows"] or 0),
            before["row_space_revision"], after["row_space_revision"], after["last"], seam(after)))
        send(cmux, surface, "seq -f 'row %g' 30051 30650\r")
        time.sleep(2)
        later = describe(replay(cmux, surface, 240)[0])
        missed = (later["first"] or 0) - (after["last"] or 0) - 1
        print("600 lines between replays: history_rows %s -> %s (grew %s), row_space %s -> %s; a 240-row replay then "
              "starts at %s, %s rows past the older replay's newest (a gap the store must reload on, since it is over "
              "240)" % (
                  after["history_rows"], later["history_rows"], (later["history_rows"] or 0) - (after["history_rows"] or 0),
                  after["row_space_revision"], later["row_space_revision"], later["first"], missed))
    finally:
        cmux.call("workspace.close", {"workspace_id": workspace, "force": True})
        print("closed workspace %s" % workspace)


def signature(grid):
    fields = {key: grid.get(key) for key in REVISION_KEYS if key not in VOLATILE_KEYS}
    fields.update({key: grid.get(key) for key in WIRE_KEYS})
    fields.update(columns=grid.get("columns"), rows=grid.get("rows"), active_screen=grid.get("active_screen"),
                  cursor=grid.get("cursor"), row_spans=grid.get("row_spans"))
    return json.dumps(fields, sort_keys=True)


def frames(cmux, args):
    last = None
    wheel = 0
    count = 0
    baseline = False
    next_wheel = None
    last_wheel = None
    after_last_wheel = 0
    started = time.perf_counter()
    with Path(args.out).open("w", encoding="utf-8") as file:
        while True:
            now = time.perf_counter()
            settling = last_wheel is not None and now - last_wheel < args.settle_ms / 1000
            if now - started >= args.seconds and not settling:
                break
            input_ms = None
            if baseline and wheel < args.wheel and now >= next_wheel:
                code = 64 if args.direction == "up" else 65
                sent = time.perf_counter()
                send(cmux, args.surface, "\x1b[<%d;%d;%dM" % (code, args.column, args.row))
                input_ms = (time.perf_counter() - sent) * 1000
                wheel += 1
                last_wheel = sent
                after_last_wheel = 0
                next_wheel = time.perf_counter() + args.gap_ms / 1000
                file.write(json.dumps({
                    "kind": "wheel", "n": wheel, "wheel_at_ms": round((sent - started) * 1000, 1),
                    "input_ms": round(input_ms, 1)}) + "\n")
            grid, ms, _ = replay(cmux, args.surface, 0)
            if grid is None:
                continue
            seen = signature(grid)
            if seen == last:
                continue
            last = seen
            count += 1
            if last_wheel is not None:
                after_last_wheel += 1
            file.write(json.dumps({
                "kind": "frame", "baseline": not baseline, "at_ms": round((time.perf_counter() - started) * 1000, 1),
                "replay_ms": round(ms, 1), "wheels_sent": wheel, "columns": grid.get("columns"),
                "rows": grid.get("rows"), "active_screen": grid.get("active_screen"),
                "revisions": {key: grid.get(key) for key in REVISION_KEYS}, "cursor": grid.get("cursor"),
                "wire": {key: grid.get(key) for key in WIRE_KEYS},
                "text": rows_of(grid.get("row_spans"), grid.get("rows", 0)),
                "row_spans": grid.get("row_spans")}) + "\n")
            if not baseline:
                baseline = True
                next_wheel = time.perf_counter() + 0.3
        partial = not baseline or wheel < args.wheel
        file.write(json.dumps({
            "kind": "summary", "frames": count, "wheels_sent": wheel, "wheels_requested": args.wheel,
            "baseline": baseline, "partial": partial, "frames_after_last_wheel": after_last_wheel,
            "last_wheel_age_ms": None if last_wheel is None else round((time.perf_counter() - last_wheel) * 1000, 1),
            "redraw_unobserved_after_last_wheel": last_wheel is not None and after_last_wheel == 0}) + "\n")
    print("%d frames, %d of %d wheel input calls sent, %d frame(s) seen after the last wheel, written to %s%s" % (
        count, wheel, args.wheel, after_last_wheel, args.out, " (PARTIAL)" if partial else ""))
    if last_wheel is not None and after_last_wheel == 0:
        print("no redraw was seen after the last wheel input: it may have drawn after the capture ended", file=sys.stderr)
    if partial:
        print("partial run: %s" % (
            "no baseline frame was seen" if not baseline else "fewer wheel events than requested"), file=sys.stderr)
    return 1 if partial else 0


def dev_socket(path):
    resolved = os.path.realpath(path)
    return path if os.path.basename(path).startswith(SOCKET_PREFIX) and os.path.basename(
        resolved).startswith(SOCKET_PREFIX) else None


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("mode", choices=("history", "frames"))
    parser.add_argument("--socket", required=True)
    parser.add_argument("--surface")
    parser.add_argument("--out", default="cmux-frames.jsonl")
    parser.add_argument("--seconds", type=float, default=20)
    parser.add_argument("--wheel", type=int, default=0)
    parser.add_argument("--confirm-fixture", action="store_true")
    parser.add_argument("--direction", choices=("up", "down"), default="up")
    parser.add_argument("--gap-ms", type=float, default=16)
    parser.add_argument("--settle-ms", type=float, default=1500)
    parser.add_argument("--column", type=int, default=10)
    parser.add_argument("--row", type=int, default=10)
    args = parser.parse_args(argv)
    path = dev_socket(args.socket)
    if path is None:
        print("Refused: only a socket named %s* is a DEV app's." % SOCKET_PREFIX, file=sys.stderr)
        return 2
    if args.mode == "frames" and not args.surface:
        print("frames needs --surface <uuid>", file=sys.stderr)
        return 2
    if args.wheel and not args.confirm_fixture:
        print("--wheel scrolls a pane: pass --confirm-fixture to say it is a DEV pane made for this.", file=sys.stderr)
        return 2
    cmux = Cmux(path)
    try:
        if args.mode == "history":
            with tempfile.TemporaryDirectory(prefix=PREFIX) as home:
                history(cmux, home)
        else:
            return frames(cmux, args)
    finally:
        cmux.close()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
