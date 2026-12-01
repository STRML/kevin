#!/usr/bin/env python3
"""Writes cmux-grid-synthetic.json: render_grid frames in cmux's wire format
(`cmux.render-grid.v1`) for every case the shell capture does not reach.

Usage: cmux-grid-synthetic.py cmux-grid-shell.json cmux-grid-synthetic.json

These frames are SYNTHETIC. They follow the field layout of the real capture in
cmux-grid-shell.json (the theme and mode list are copied from it), but cmux did
not produce them, so cell widths for emoji, combining marks and CJK are what
Unicode says, not what cmux reported. Replace them with a capture from a
`heeler-spike-*` workspace when one can be taken.
"""

import copy
import json
import sys
import unicodedata

SHELL = json.load(open(sys.argv[1]))
TEMPLATE = next(r["render_grid"] for r in SHELL if "render_grid" in r)
SURFACE = "11111111-2222-3333-4444-555555555555"
EPOCH = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"

FLAGS = ["bold", "faint", "italic", "underline", "blink", "inverse", "invisible", "strikethrough", "overline"]


def style(sid, fg=None, bg=None, flags=(), legacy=False):
    out = {"id": sid, **{flag: flag in flags for flag in FLAGS}}
    for key, value in (("foreground", fg), ("background", bg)):
        if value is None:
            if not legacy:
                out[f"{key}_source"] = "default"
            continue
        if isinstance(value, int):
            out[key] = "#808080"
            if not legacy:
                out[f"{key}_source"] = "palette"
                out[f"{key}_palette_index"] = value
        else:
            out[key] = value
            if not legacy:
                out[f"{key}_source"] = "rgb"
    return out


STYLES = [
    style(0),
    style(1, flags=["bold"]),
    style(2, flags=["faint"]),
    style(3, flags=["italic"]),
    style(4, flags=["underline"]),
    style(5, flags=["blink"]),
    style(6, flags=["inverse"]),
    style(7, flags=["invisible"]),
    style(8, flags=["strikethrough"]),
    style(9, flags=["overline"]),
    style(10, fg=1),
    style(11, bg=200),
    style(12, fg="#FF8000", bg="#000040"),
    style(13, fg=4, flags=["bold", "italic", "underline"]),
    style(14, fg="#33AA55", legacy=True),
    style(15, fg=9, bg=17, flags=["inverse"]),
]


def width(text):
    total = 0
    for ch in text:
        if unicodedata.category(ch) in ("Mn", "Me", "Cf") or ch in "‍️":
            continue
        if ch >= "\U0001f1e6" and ch <= "\U0001f1ff":
            total += 1
        elif ch >= "\U0001f300" and ch <= "\U0001faff":
            total += 2
        elif unicodedata.east_asian_width(ch) in ("W", "F"):
            total += 2
        else:
            total += 1
    return total


EMOJI_WIDTHS = {"\U0001f600": 2, "\U0001f468‍\U0001f469‍\U0001f467": 2, "❤️": 2, "\U0001f1fa\U0001f1f8": 2}


def span(row, column, text, sid=0, cells=None):
    cells = cells if cells is not None else sum(EMOJI_WIDTHS.get(c, 0) for c in [text]) or width(text)
    return {"row": row, "column": column, "text": text, "style_id": sid, "cell_width": cells}


def frame(name, columns, rows, spans, cursor=None, modes=None, scrollback=(), alternate=False, styles=None):
    grid = copy.deepcopy(TEMPLATE)
    grid.update(
        {
            "surface_id": SURFACE,
            "render_epoch": EPOCH,
            "columns": columns,
            "rows": rows,
            "styles": styles or STYLES,
            "row_spans": spans,
            "scrollback_spans": [s for line, items in enumerate(scrollback) for s in [dict(i, row=line) for i in items]],
            "scrollback_rows": len(scrollback),
            "history_rows": len(scrollback),
            "row_space_revision": 1,
            "active_screen": "alternate" if alternate else "primary",
            "cursor": cursor or {"row": 0, "column": 0, "visible": True, "style": "block", "blinking": True},
        }
    )
    if modes:
        by_key = {(m["code"], m["ansi"]): m for m in grid["modes"]}
        for code, on in modes.items():
            by_key[(code, False)]["on"] = on
        grid["modes"] = list(by_key.values())
    return {"name": name, "synthetic": True, "render_grid": grid}


def cursor(shape, blinking, visible=True, row=1, column=3):
    return {"row": row, "column": column, "visible": visible, "style": shape, "blinking": blinking}


def build():
    out = []
    labels = ["plain", "bold", "faint", "italic", "underline", "blink", "inverse", "invisible", "strike", "overline",
              "palette1", "bg200", "truecolor", "combo", "legacyhex", "inverse-pal"]
    out.append(frame("styles", 40, len(labels), [span(i, 2, label, i) for i, label in enumerate(labels)]))

    wide = [
        [span(0, 0, "中文字", 0, 6), span(0, 7, "ab", 1)],
        [span(1, 0, "ａｂｃ", 2, 6), span(1, 6, "한글", 0, 4)],
        [span(2, 0, "éä", 0, 2), span(2, 3, "ñ", 4, 1)],
        [span(3, 0, "\U0001f600", 0, 2), span(3, 2, "x", 0, 1), span(3, 4, "\U0001f468‍\U0001f469‍\U0001f467", 3, 2)],
        [span(4, 0, "❤️", 0, 2), span(4, 3, "\U0001f1fa\U0001f1f8", 0, 2), span(4, 6, "\U000f0035", 12, 2)],
        [span(5, 16, "中文字符", 0, 8), span(5, 24, "x", 0, 1)],
        [span(6, 38, "中", 0, 2)],
    ]
    out.append(frame("wide", 40, 8, [s for line in wide for s in line], cursor("block", False, True, 3, 4)))

    for shape in ("block", "bar", "underline", "block_hollow"):
        for blinking in (True, False):
            out.append(frame(f"cursor-{shape}-{'blink' if blinking else 'steady'}", 20, 4,
                             [span(1, 0, "cursor", 0, 6)], cursor(shape, blinking)))
    out.append(frame("cursor-hidden", 20, 4, [span(1, 0, "cursor", 0, 6)], cursor("block", True, False)))

    out.append(frame("modes-mouse-paste", 30, 4, [span(0, 0, "modes", 0, 5)],
                     modes={1000: True, 1006: True, 2004: True, 1: True, 7: False}))
    out.append(frame("modes-reset", 30, 4, [span(0, 0, "modes", 0, 5)]))

    shell = [[span(i, 0, f"line{i}", 0, 5 + len(str(i)) - 1)] for i in range(5)]
    history = [[span(0, 0, f"old{i}", 1, 4)] for i in range(5)]
    primary = [s for line in shell for s in line]
    out.append(frame("primary-with-history", 24, 6, primary, scrollback=history))
    tui = [span(0, 0, "[ tui header ]", 6, 14), span(2, 4, "item", 0, 4), span(5, 0, "status", 4, 6)]
    out.append(frame("alternate-no-history", 24, 6, tui, alternate=True))
    out.append(frame("alternate-with-history", 24, 6, tui, alternate=True, scrollback=history))
    out.append(frame("primary-again", 24, 6, primary, scrollback=history))

    scrolled = [[span(i, 0, f"line{i + 2}", 0, 5 + len(str(i + 2)) - 1)] for i in range(5)]
    grown = history + [[span(0, 0, "line0", 0, 5)], [span(0, 0, "line1", 0, 5)]]
    out.append(frame("primary-scrolled-two", 24, 6, [s for line in scrolled for s in line], scrollback=grown))
    out.append(frame("resized", 18, 5, [span(0, 0, "resized", 0, 7)], scrollback=history))
    return out


json.dump(build(), open(sys.argv[2], "w"), separators=(",", ":"), sort_keys=True)
print(len(build()), "frames")
