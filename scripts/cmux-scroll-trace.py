#!/usr/bin/env python3
"""Writes the scroll traces in plugin/test-vectors/cmux-scroll-traces/, or checks that they are current.

Usage: cmux-scroll-trace.py [--check]

A trace is JSON lines a phone-side player replays in order, by its `at` (milliseconds on the
trace's own clock): what the host loop would have sent for a gesture, and what the app sent.
These are SYNTHETIC. They follow the shapes in the DEV measurements of Claude Code 2.1.334 at
52x37 (scrollmeasure.log): about two wheel events in three move a row, a first paint after idle
can take 730 ms, the last five rows are a fixed footer. Replace them with recorded ones when a
capture exists; the format stays.

Line kinds (every line has "t"):
  header  {format: "cmux-scroll-trace-v1", name, description, columns, rows, footer_rows,
           uplink_ms, downlink_ms}: the link's delays, 0 unless a trace is about them
  wheel   {at, wheel_seq, sent, dispatched, direction, column, row, reply}
          `wheel_seq` only numbers the trace's wheels; the wire carries no such number.
          `sent` is when the app wrote the command, `dispatched` when the loop sent it on to cmux
          (sent + uplink), `at` when the reply reached the app. `reply` is
          {"delivery": "sent"|"queued", "after_seq": n} or {"error": {"code": ...}}.
          `after_seq` is how many grids the loop had emitted when it dispatched the wheel. The same
          reply fields (delivery, after_seq) are what legacy `scroll` answers.
  grid    {at, emitted, seq, grid}: the loop's `grid` event for the attachment. `emitted` is when
          the loop sent it, `at` when it reached the app (emitted + downlink). `seq` counts only
          grids emitted (an unchanged screen emits none), from 1. `grid` is a cmux.render-grid.v1 frame.
  mark    {at, name}: something the app does ("cancel", "lift", "tap"), not the host.
A grid emitted before a wheel was dispatched can reach the app after the app sent it: its seq is
then at most the wheel's after_seq, so it cannot show that wheel.
"""

import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
OUTPUT = ROOT / "plugin/test-vectors/cmux-scroll-traces"
COLUMNS, ROWS, FOOTER = 52, 37, 5
SCROLLING = ROWS - FOOTER
RULE = "─" * COLUMNS
FOOTER_LINES = [RULE, "❯ ", RULE, "  ⏵⏵ auto mode on · esc to interrupt", ""]


def lines(count, repeated=0):
    """A transcript; `repeated` identical separator rows follow its first ten lines."""
    body = ["line %03d: the quick brown fox %d" % (number, number * 7 % 13) for number in range(count)]
    return body[:10] + ["---"] * repeated + body[10:]


def frame(transcript, top):
    window = transcript[top:top + SCROLLING]
    window += [""] * (SCROLLING - len(window))
    spans = [
        {"row": row, "column": 0, "cell_width": len(text), "style_id": 0, "text": text}
        for row, text in enumerate(window + FOOTER_LINES) if text
    ]
    return {
        "format": "cmux.render-grid.v1", "active_screen": "alternate", "columns": COLUMNS, "rows": ROWS,
        "anchor": "screen", "full": True, "styles": [{"id": 0}], "row_spans": spans,
        "modes": [{"code": 1000, "ansi": False, "on": True}, {"code": 1006, "ansi": False, "on": True}],
    }


class Trace:
    """Events collected out of order; `lines` puts them in time, numbers the grids that differ from
    the one before as the loop would, and says on each wheel how many it had emitted when sent."""

    def __init__(self, name, description, transcript, top, uplink=0, downlink=0):
        self.header = {
            "t": "header", "format": "cmux-scroll-trace-v1", "name": name, "description": description,
            "columns": COLUMNS, "rows": ROWS, "footer_rows": FOOTER, "uplink_ms": uplink, "downlink_ms": downlink}
        self.uplink, self.downlink = uplink, downlink
        self.transcript, self.top = transcript, top
        self.grids, self.wheels, self.marks = [], [], []
        self.paint(0)

    def paint(self, emitted, top=None, transcript=None):
        grid = frame(transcript or self.transcript, self.top if top is None else top)
        self.grids.append((emitted, grid))

    def dispatched(self, sent):
        return sent + self.uplink

    def wheel(self, number, sent, direction, reply_after=40, delivery="sent", error=None):
        dispatched = self.dispatched(sent)
        self.wheels.append({
            "t": "wheel", "at": dispatched + reply_after + self.downlink, "wheel_seq": number, "sent": sent,
            "dispatched": dispatched, "direction": direction, "column": 20, "row": 10,
            "reply": {"error": {"code": error}} if error else {"delivery": delivery}})

    def clamp(self, top):
        return max(0, min(len(self.transcript) - SCROLLING, top))

    def mark(self, at, name):
        self.marks.append({"t": "mark", "at": at, "name": name})

    def lines(self):
        grids, shown, seq = [], None, 0
        for emitted, grid in sorted(self.grids, key=lambda entry: entry[0]):
            text = json.dumps(grid, sort_keys=True)
            if text != shown:
                shown, seq = text, seq + 1
                grids.append({"t": "grid", "at": emitted + self.downlink, "emitted": emitted, "seq": seq, "grid": grid})
        for wheel in self.wheels:
            if "delivery" in wheel["reply"]:
                wheel["reply"]["after_seq"] = sum(1 for grid in grids if grid["emitted"] <= wheel["dispatched"])
        events = sorted(grids + self.wheels + self.marks, key=lambda event: (event["at"], event["t"]))
        return [json.dumps(entry, ensure_ascii=False, sort_keys=True) for entry in [self.header] + events]


def drive(trace, directions, pace=30, paint_after=80, first_paint=None, moves=(True, True, False), start=0):
    """Wheels `pace` ms apart. The program takes them in order, `paint_after` ms after each is sent
    (the first `first_paint` ms), at least 10 ms apart; two in three move a row and repaint."""
    top, applied = trace.top, 0
    for number, direction in enumerate(directions, start=1):
        sent = start + (number - 1) * pace
        trace.wheel(number, sent, direction)
        latency = first_paint if (first_paint and number == 1) else paint_after
        applied = max(trace.dispatched(sent) + latency, applied + 10)
        if moves[(number - 1) % len(moves)]:
            top = trace.clamp(top + (-1 if direction == "up" else 1))
            trace.paint(applied, top)
    trace.top = top


def plain():
    trace = Trace("plain", "Twelve wheels up, two in three move a row, 80 ms paint.", lines(180), 120)
    drive(trace, ["up"] * 12)
    return trace


def duplicate_rows():
    trace = Trace(
        "duplicate-rows", "Ten identical rows at the top of the window: a shift of 0 and 1 tie on them.",
        lines(180, repeated=12), 8)
    drive(trace, ["down"] * 8)
    return trace


def first_paint_730():
    trace = Trace("first-paint-730", "The first wheel after idle paints 730 ms later.", lines(180), 100)
    drive(trace, ["up"] * 6, first_paint=730)
    return trace


def unrelated_redraw():
    trace = Trace("unrelated-redraw", "A wheel is acked, then the program redraws everything.", lines(180), 100)
    drive(trace, ["up"] * 3)
    trace.wheel(4, 100, "up")
    trace.paint(150, 40, lines(180)[::-1])
    return trace


def omitted_frames():
    trace = Trace("omitted-frames", "Two wheels move rows but only the last frame is emitted.", lines(180), 100)
    trace.wheel(1, 0, "up")
    trace.wheel(2, 30, "up")
    trace.paint(110, 98)
    return trace


def late_paint_after_cancel():
    trace = Trace("late-paint-after-cancel", "The app cancels; the last dispatched wheel paints later.", lines(180), 100)
    trace.wheel(1, 0, "up")
    trace.paint(80, 99)
    trace.wheel(2, 40, "up")
    trace.mark(90, "cancel")
    trace.paint(200, 98)
    return trace


def queued():
    trace = Trace("queued", "cmux queues the second wheel: no movement is promised and no more are sent.", lines(180), 100)
    trace.wheel(1, 0, "up")
    trace.paint(70, 99)
    trace.wheel(2, 40, "up", delivery="queued")
    return trace


def pre_dispatch_grid_late():
    trace = Trace(
        "pre-dispatch-grid-late",
        "A grid emitted before the wheel was dispatched reaches the app after it sent the wheel.",
        lines(180), 100, uplink=40, downlink=60)
    trace.wheel(1, 0, "up")
    trace.paint(20, 101)
    trace.paint(120, 99)
    return trace


def zero_overscan_reverse():
    trace = Trace("zero-overscan-reverse", "Up, up, then down, down: reversals with every wheel unobserved.", lines(180), 100)
    drive(trace, ["up", "up", "down", "down"], pace=20, paint_after=60, moves=(True,))
    trace.mark(200, "lift")
    return trace


def quiet_pane():
    trace = Trace("quiet-pane", "At the top of the transcript: wheels are sent and nothing moves.", lines(180), 0)
    drive(trace, ["up"] * 6, moves=(False,))
    return trace


TRACES = [plain, duplicate_rows, first_paint_730, unrelated_redraw, omitted_frames, late_paint_after_cancel,
          queued, pre_dispatch_grid_late, zero_overscan_reverse, quiet_pane]


def build():
    return {function.__name__.replace("_", "-") + ".jsonl": "\n".join(function().lines()) + "\n" for function in TRACES}


def main(argv):
    wanted = build()
    if "--check" in argv:
        stale = [name for name, text in wanted.items() if not (OUTPUT / name).exists() or (OUTPUT / name).read_text() != text]
        extra = [path.name for path in OUTPUT.glob("*.jsonl") if path.name not in wanted] if OUTPUT.exists() else []
        if stale or extra:
            print("stale:", stale, "unknown:", extra)
            return 1
        return 0
    OUTPUT.mkdir(parents=True, exist_ok=True)
    for name, text in wanted.items():
        (OUTPUT / name).write_text(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
