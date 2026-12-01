#!/usr/bin/env python3
"""Turns a raw cmux capture into cmux-grid-shell.json.

Usage: cmux-grid-sanitize.py CAPTURE.json OUTPUT.json

CAPTURE.json is a list of {"request": ..., "response": ...} pairs recorded from
the cmux socket. The output keeps every `mobile.terminal.replay` result that has
a render_grid, plus the first replay that has none, with identifiers replaced
and every printable ASCII character in the screen text replaced by `x`. Cell
widths, styles, modes, cursor, themes and non-ASCII glyphs are untouched, so the
fixture exercises the same paint without carrying what was on the screen.
"""

import json
import re
import sys

SURFACE = "11111111-2222-3333-4444-555555555555"
WORKSPACE = "66666666-7777-8888-9999-000000000000"
EPOCH = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
UUID = re.compile(r"[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}")


def scrub_text(text):
    return "".join("x" if "!" <= c <= "~" else c for c in text)


def scrub_spans(spans):
    for span in spans:
        span["text"] = scrub_text(span["text"])


def scrub_result(result):
    result = json.loads(UUID.sub(SURFACE, json.dumps(result)))
    result["surface_id"] = SURFACE
    result["workspace_id"] = WORKSPACE
    result.pop("self_participant_id", None)
    result.pop("size_state", None)
    grid = result.get("render_grid")
    if grid:
        grid["surface_id"] = SURFACE
        grid["render_epoch"] = EPOCH
        scrub_spans(grid["row_spans"])
        scrub_spans(grid.get("scrollback_spans", []))
    return result


def main():
    capture = json.load(open(sys.argv[1]))
    results = []
    gridless_kept = False
    for pair in capture:
        if pair["request"]["method"] != "mobile.terminal.replay":
            continue
        result = pair["response"].get("result")
        if not result:
            continue
        if "render_grid" not in result:
            if gridless_kept:
                continue
            gridless_kept = True
        results.append(scrub_result(result))
    json.dump(results, open(sys.argv[2], "w"), separators=(",", ":"), sort_keys=True)
    print(f"{len(results)} replay results, {sum('render_grid' in r for r in results)} with a grid")


main()
