#!/usr/bin/env python3
"""Measure what a cmux DEV app exposes for native scrolling: scrollback depth and cost, and frame sequences.

    /usr/bin/python3 scripts/cmux-scrollback-probe.py history --socket /tmp/cmux-debug-<tag>.sock
    /usr/bin/python3 scripts/cmux-scrollback-probe.py frames --socket ... --surface <uuid> --out frames.jsonl

Run it on the Mac from a process the DEV app admits. Only Python's standard library.

history  Creates one unfocused workspace named heeler-spike-scrollback-*, prints 30,000 numbered lines in
         its shell, asks for replays with max_scrollback_rows of 0, 240, 1000, 5000 and 20000, and prints for
         each: round trip ms, JSON bytes, scrollback_rows, history_rows, row_space_revision, and whether the
         scrollback rows are the numbers expected. It prints 50 more lines and checks that history_rows grew by
         exactly those and that the newest rows continue the old ones. Closes the workspace.
frames   Samples replays (anchor "screen") of a surface you name while you scroll it by hand on the phone or the
         Mac, or while --wheel N sends N SGR wheel events (direction --direction up|down, one every --gap-ms).
         Writes one JSON line per changed frame: time, columns, rows, active_screen, the text of each row,
         history_rows and row_space_revision. Run it against a pane of Claude Code or Antigravity that you own.
         It reads and sends wheel events only. --out receives the pane's screen text, so keep that file private.
"""

from __future__ import annotations

import argparse
import json
import os
import socket
import sys
import time
import uuid
from pathlib import Path

SOCKET_PREFIX = "cmux-debug"
PREFIX = "heeler-spike-scrollback-"
FORMAT = "cmux.render-grid.v1"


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


def rows_of(spans, count):
    lines = [""] * count
    for span in sorted(spans or [], key=lambda item: (item["row"], item["column"])):
        if 0 <= span["row"] < count:
            lines[span["row"]] += " " * max(0, span["column"] - len(lines[span["row"]])) + span["text"]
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


def history(cmux, home):
    created, _ = cmux.call("workspace.create", {
        "title": PREFIX + uuid.uuid4().hex[:6], "cwd": home, "focus": False, "eager_load_terminal": True})
    workspace, surface = created["workspace_id"], created["surface_id"]
    try:
        time.sleep(1.5)
        send(cmux, surface, "clear; seq -f 'row %g' 1 30000\r")
        time.sleep(4)
        print("scrollback_rows  ms     json_bytes  history_rows  row_space  contiguous  first..last")
        for ask in (0, 240, 1000, 5000, 20000):
            grid, ms, size = replay(cmux, surface, ask)
            if grid is None:
                print("%-15d no grid in the reply" % ask)
                continue
            rows = rows_of(grid.get("scrollback_spans"), grid.get("scrollback_rows", 0))
            nums = numbers(rows)
            print("%-15d %-6.1f %-11d %-13s %-10s %-11s %s..%s" % (
                grid.get("scrollback_rows", 0), ms, size, grid.get("history_rows"),
                grid.get("row_space_revision"), contiguous(nums), nums[0] if nums else None,
                nums[-1] if nums else None))
        before, _, _ = replay(cmux, surface, 5000)
        send(cmux, surface, "seq -f 'row %g' 30001 30050\r")
        time.sleep(1.5)
        after, _, _ = replay(cmux, surface, 5000)
        grew = (after.get("history_rows") or 0) - (before.get("history_rows") or 0)
        tail = numbers(rows_of(after.get("scrollback_spans"), after.get("scrollback_rows", 0)))
        print("after 50 more lines: history_rows grew by %s (expect 50 or 51), row_space %s -> %s, newest rows %s" % (
            grew, before.get("row_space_revision"), after.get("row_space_revision"), tail[-3:]))
    finally:
        cmux.call("workspace.close", {"workspace_id": workspace, "force": True})
        print("closed workspace %s" % workspace)


def send(cmux, surface, text):
    cmux.call("mobile.terminal.input", {"surface_id": surface, "text": text})


def frames(cmux, args):
    last = None
    out = Path(args.out)
    wheel = 0
    next_wheel = time.perf_counter()
    started = time.perf_counter()
    count = 0
    with out.open("w", encoding="utf-8") as file:
        while time.perf_counter() - started < args.seconds:
            now = time.perf_counter()
            if wheel < args.wheel and now >= next_wheel:
                code = 64 if args.direction == "up" else 65
                send(cmux, args.surface, "\x1b[<%d;%d;%dM" % (code, args.column, args.row))
                wheel += 1
                next_wheel = now + args.gap_ms / 1000
            grid, ms, _ = replay(cmux, args.surface, 0)
            if grid is None:
                continue
            rows = rows_of(grid.get("row_spans"), grid.get("rows", 0))
            if rows != last:
                last = rows
                count += 1
                file.write(json.dumps({
                    "t_ms": round((time.perf_counter() - started) * 1000, 1), "replay_ms": round(ms, 1),
                    "wheels_sent": wheel, "columns": grid.get("columns"), "rows": grid.get("rows"),
                    "active_screen": grid.get("active_screen"), "history_rows": grid.get("history_rows"),
                    "row_space_revision": grid.get("row_space_revision"), "text": rows}) + "\n")
    print("%d changed frames, %d wheel events, written to %s" % (count, wheel, out))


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
    parser.add_argument("--direction", choices=("up", "down"), default="up")
    parser.add_argument("--gap-ms", type=float, default=16)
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
    cmux = Cmux(path)
    try:
        if args.mode == "history":
            import tempfile
            with tempfile.TemporaryDirectory(prefix=PREFIX) as home:
                history(cmux, home)
        else:
            frames(cmux, args)
    finally:
        cmux.close()
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
