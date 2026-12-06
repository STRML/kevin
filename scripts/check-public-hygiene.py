#!/usr/bin/env python3
"""Scan git diffs and untracked files before pushing to a public repo.

Flags em-dashes, local home paths, private tailnet hostnames, and any optional
patterns passed via --extra-regex or the KEVIN_HYGIENE_EXTRA_REGEX env var.
"""
from __future__ import annotations

import argparse
import os
import re
import subprocess
import sys

DEFAULT_PATTERN = (
    "("
    + "/Us" + "ers/"
    + "|/ho" + "me/"
    + r"|tail[0-9a-f]+\.ts\.net"
    + ")"
)
SKIP_PREFIXES = (".tmp/",)
SKIP_EXACT = {".kevin-head", "scripts/check-public-hygiene.py"}


def compile_pattern(extra: str) -> re.Pattern[str]:
    parts = [DEFAULT_PATTERN]
    if extra:
        parts.append(f"(?:{extra})")
    return re.compile("|".join(parts), re.I)


def scan_repo(repo: str, pattern: re.Pattern[str], include_staged: bool) -> list[str]:
    hits: list[str] = []
    diff_cmds = [["git", "-C", repo, "diff", "--unified=0"]]
    if include_staged:
        diff_cmds.append(["git", "-C", repo, "diff", "--cached", "--unified=0"])

    for cmd in diff_cmds:
        diff = subprocess.check_output(cmd, text=True, errors="replace")
        cur_file = ""
        for line in diff.splitlines():
            if line.startswith("+++ b/"):
                cur_file = line[6:]
            elif line.startswith("+") and not line.startswith("+++"):
                text = line[1:]
                if "\u2014" in text:
                    hits.append(f"EM-DASH {cur_file}: {text[:120]}")
                if cur_file != "project.yml" and pattern.search(text):
                    hits.append(f"LOCAL   {cur_file}: {text[:120]}")

    new_files = subprocess.check_output(
        ["git", "-C", repo, "ls-files", "--others", "--exclude-standard"],
        text=True,
    ).splitlines()
    for rel in new_files:
        if rel in SKIP_EXACT or rel.startswith(SKIP_PREFIXES):
            continue
        full = os.path.join(repo, rel)
        if not os.path.isfile(full):
            continue
        with open(full, "r", errors="replace") as f:
            for idx, text in enumerate(f, 1):
                if "\u2014" in text:
                    hits.append(f"EM-DASH {rel}:{idx}: {text.strip()[:120]}")
                if pattern.search(text):
                    hits.append(f"LOCAL   {rel}:{idx}: {text.strip()[:120]}")

    return hits


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument(
        "repo",
        nargs="?",
        default=os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
        help="Path to the git working tree (defaults to this repo root).",
    )
    ap.add_argument(
        "--extra-regex",
        default=os.environ.get("KEVIN_HYGIENE_EXTRA_REGEX", ""),
        help="Additional case-insensitive regex to flag (or set KEVIN_HYGIENE_EXTRA_REGEX).",
    )
    ap.add_argument(
        "--staged",
        action="store_true",
        help="Also scan staged changes (git diff --cached).",
    )
    args = ap.parse_args()
    pattern = compile_pattern(args.extra_regex)
    hits = scan_repo(args.repo, pattern, args.staged)
    print(f"HITS: {len(hits)}")
    for hit in hits[:40]:
        print(hit)
    return 1 if hits else 0


if __name__ == "__main__":
    sys.exit(main())
