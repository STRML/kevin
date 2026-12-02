#!/usr/bin/env python3
"""Exercise the stall report symbolicator against a stand-in atos."""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import stat
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).with_name("symbolicate-diagnostic.py")
SPEC = importlib.util.spec_from_file_location("symbolicate_diagnostic", SCRIPT)
if SPEC is None or SPEC.loader is None:
    raise RuntimeError("Cannot load the symbolicator")
TOOL = importlib.util.module_from_spec(SPEC)
sys.modules[SPEC.name] = TOOL
SPEC.loader.exec_module(TOOL)

UUID = "5F57FF16-784A-43C8-B106-17E75FB125AA"


def frame(pc: int, uuid: str | None = UUID, base: int = 0x1000, image: str = "Kevin") -> dict:
    result = {"pc": hex(pc), "image": image, "base": hex(base), "offset": pc - base}
    if uuid:
        result["uuid"] = uuid
    return result


class SymbolicateDiagnosticTests(unittest.TestCase):
    def setUp(self) -> None:
        directory = tempfile.TemporaryDirectory(prefix="heeler-symbolicate-")
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.atos = self.root / "atos"
        self.atos.write_text(
            "#!/bin/sh\n"
            'while [ "$1" != "--" ]; do shift; done; shift\n'
            'for address in "$@"; do echo "function_at_$address (in Kevin) (File.swift:7)"; done\n'
        )
        self.atos.chmod(self.atos.stat().st_mode | stat.S_IXUSR)
        self.images = {UUID: (self.root / "Kevin", "arm64")}

    def test_the_top_frame_is_looked_up_as_it_is_and_the_others_a_byte_before_their_return(self) -> None:
        lines = TOOL.symbolicate([frame(0x1100), frame(0x1200)], self.images, str(self.atos))
        self.assertEqual(
            lines,
            [
                "Kevin function_at_0x1100 (in Kevin) (File.swift:7)",
                "Kevin function_at_0x11ff (in Kevin) (File.swift:7)",
            ],
        )

    def test_a_frame_of_an_image_with_no_dsym_keeps_what_the_device_knew_of_it(self) -> None:
        system = frame(0x2000, uuid="11111111-2222-3333-4444-555555555555", image="libsystem_kernel.dylib")
        system["symbol"] = "__semwait_signal+8"
        lines = TOOL.symbolicate([system, frame(0x1100, uuid=None)], self.images, str(self.atos))
        self.assertEqual(lines[0], "libsystem_kernel.dylib __semwait_signal+8 (no dSYM)")
        self.assertEqual(lines[1], "Kevin +256 (no dSYM)")

    def test_an_atos_that_answers_too_little_leaves_the_addresses(self) -> None:
        broken = self.root / "broken"
        broken.write_text("#!/bin/sh\nexit 1\n")
        broken.chmod(broken.stat().st_mode | stat.S_IXUSR)
        lines = TOOL.symbolicate([frame(0x1100)], self.images, str(broken))
        self.assertEqual(lines, ["Kevin 0x1100"])

    def test_the_archive_is_the_one_cut_for_the_reports_build(self) -> None:
        (self.root / "Kevin-49.xcarchive" / "dSYMs").mkdir(parents=True)
        self.assertEqual(TOOL.archive_dsyms(self.root, "49"), self.root / "Kevin-49.xcarchive" / "dSYMs")
        self.assertIsNone(TOOL.archive_dsyms(self.root, "50"))

    def test_the_report_reads_as_a_summary_over_its_stacks(self) -> None:
        report = {
            "kind": "watchdog",
            "diagnostic": {
                "stalledSeconds": 2.5,
                "context": "Agents",
                "surface": "Chat",
                "program": "agy",
                "app": {"version": "1.2", "build": "49"},
                "firstStack": {"frames": [frame(0x1100)]},
                "topStack": {"count": 7, "frames": [frame(0x1100), frame(0x1200)]},
                "recentSpans": [{"name": "chat.apply", "ms": 12.5}, {"name": "open.stage"}],
            },
        }
        text = TOOL.render(json.loads(json.dumps(report)), self.images, str(self.atos))
        self.assertIn("watchdog stalled 2.5 s in Agents", text)
        self.assertIn("build 1.2 (49) surface Chat program agy", text)
        self.assertIn("Most seen (7 samples)", text)
        self.assertIn("function_at_0x11ff", text)
        self.assertIn("chat.apply 12.5 ms", text)


if __name__ == "__main__":
    unittest.main()
