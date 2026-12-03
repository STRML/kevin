#!/usr/bin/env python3
"""Symbolicate the stacks in a Kevin stall report against the dSYMs of its build.

A stall report is the JSON a TestFlight build writes when its main thread stops
answering (Settings > Diagnostics, copied to ~/Library/Logs/Kevin/diagnostics on a
connected Mac). Each frame names its image, the image's UUID and load address.
This looks each UUID up in the dSYMs of the archive that report's build number
names (.ci/Kevin-<build>.xcarchive/dSYMs) and runs atos on it.

    scripts/symbolicate-diagnostic.py REPORT.json [--dsyms DIR] [--archives DIR]
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parent.parent
UUID_LINE = re.compile(r"^UUID: ([0-9A-Fa-f-]{36}) \((\w+)\) (.+)$")


def dwarf_files(dsyms: Path) -> dict[str, tuple[Path, str]]:
    """Every image a dSYM folder can symbolicate, by UUID: its DWARF file and architecture."""
    found: dict[str, tuple[Path, str]] = {}
    for bundle in sorted(dsyms.glob("*.dSYM")):
        result = subprocess.run(
            ["dwarfdump", "--uuid", str(bundle)], capture_output=True, text=True, check=False
        )
        for line in result.stdout.splitlines():
            match = UUID_LINE.match(line.strip())
            if match:
                found[match.group(1).upper()] = (Path(match.group(3)), match.group(2))
    return found


def archive_dsyms(archives: Path, build: str) -> Path | None:
    """The dSYMs of the archive cut for a build number."""
    for name in (f"Kevin-{build}.xcarchive", f"Heeler-{build}.xcarchive"):
        candidate = archives / name / "dSYMs"
        if candidate.is_dir():
            return candidate
    return None


def frame_stacks(diagnostic: dict) -> list[tuple[str, list[dict]]]:
    stacks = []
    for key, label in (("topStack", "Most seen"), ("firstStack", "First")):
        frames = (diagnostic.get(key) or {}).get("frames") or []
        if not frames:
            continue
        count = diagnostic[key].get("count")
        stacks.append((f"{label} ({count} samples)" if count else label, frames))
    return stacks


def atos(atos_command: str, dwarf: Path, arch: str, base: str, addresses: list[str]) -> list[str]:
    result = subprocess.run(
        [atos_command, "-arch", arch, "-o", str(dwarf), "-l", base, "--", *addresses],
        capture_output=True,
        text=True,
        check=False,
    )
    lines = result.stdout.splitlines()
    return lines if len(lines) == len(addresses) else addresses


def lookup_address(frame: dict, index: int) -> str:
    """A return address is one past the call; the call is the byte before it."""
    pc = int(frame["pc"], 16)
    return hex(pc if index == 0 else pc - 1)


def symbolicate(frames: list[dict], images: dict[str, tuple[Path, str]], atos_command: str) -> list[str]:
    lines = ["" for _ in frames]
    by_image: dict[str, list[int]] = {}
    for index, frame in enumerate(frames):
        uuid = (frame.get("uuid") or "").upper()
        if uuid in images:
            by_image.setdefault(uuid, []).append(index)
        else:
            offset = frame.get("offset")
            symbol = frame.get("symbol") or (f"+{offset}" if offset is not None else frame.get("pc", "?"))
            lines[index] = f"{frame.get('image', '?')} {symbol} (no dSYM)"
    for uuid, indexes in by_image.items():
        dwarf, arch = images[uuid]
        base = frames[indexes[0]]["base"]
        addresses = [lookup_address(frames[i], i) for i in indexes]
        for index, line in zip(indexes, atos(atos_command, dwarf, arch, base, addresses)):
            lines[index] = f"{frames[index].get('image', '?')} {line}"
    return lines


def render(report: dict, images: dict[str, tuple[Path, str]], atos_command: str) -> str:
    diagnostic = report["diagnostic"]
    app = diagnostic.get("app") or {}
    out = [
        f"{report.get('kind', '?')} stalled {diagnostic.get('stalledSeconds', 0):.1f} s"
        f" in {diagnostic.get('context') or '?'}",
        f"build {app.get('version', '?')} ({app.get('build', '?')}) "
        f"surface {diagnostic.get('surface') or '-'} program {diagnostic.get('program') or '-'} "
        f"footprint {diagnostic.get('footprintMB', '?')} MB",
        f"transcript {diagnostic.get('transcript', {})}",
    ]
    for title, frames in frame_stacks(diagnostic):
        out.append("")
        out.append(title)
        out.extend(f"  {i:>3}  {line}" for i, line in enumerate(symbolicate(frames, images, atos_command)))
    spans = diagnostic.get("recentSpans") or []
    if spans:
        out.append("")
        out.append("Recent spans, oldest first")
        out.extend(f"  {span['name']}" + (f" {span['ms']} ms" if "ms" in span else "") for span in spans)
    return "\n".join(out)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("report", type=Path)
    parser.add_argument("--dsyms", type=Path, help="a dSYMs folder, instead of the archive for the report's build")
    parser.add_argument("--archives", type=Path, default=ROOT / ".ci", help="where Kevin-<build>.xcarchive lives")
    parser.add_argument("--atos", default="atos")
    args = parser.parse_args()

    report = json.loads(args.report.read_text())
    if not isinstance(report.get("diagnostic"), dict):
        print(f"{args.report} is not a Kevin diagnostic report", file=sys.stderr)
        return 2
    build = str((report["diagnostic"].get("app") or {}).get("build", ""))
    dsyms = args.dsyms or archive_dsyms(args.archives, build)
    if dsyms is None:
        print(f"no dSYMs for build {build or '?'} under {args.archives}; pass --dsyms", file=sys.stderr)
    images = dwarf_files(dsyms) if dsyms else {}
    print(render(report, images, args.atos))
    return 0


if __name__ == "__main__":
    sys.exit(main())
