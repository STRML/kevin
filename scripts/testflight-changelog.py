#!/usr/bin/env python3
"""Builds concise TestFlight 'What to Test' notes from CHANGELOG.md with a GitHub link."""

from __future__ import annotations

import pathlib
import re
import subprocess
import sys
import unicodedata

CHANGELOG_URL = "https://github.com/STRML/kevin/blob/main/CHANGELOG.md"
MAX_CHARS = 3900


def sanitize_for_asc(text: str) -> str:
    """Strip emoji, dingbats/symbols (e.g. U+2713), variation selectors, and
    private-use characters rejected by App Store Connect's whatsNew validator."""
    cleaned: list[str] = []
    for ch in text:
        cp = ord(ch)
        cat = unicodedata.category(ch)
        if cat in ("So", "Co", "Cs"):
            continue
        if 0xFE00 <= cp <= 0xFE0F or 0xE0100 <= cp <= 0xE01EF or cp == 0x200D:
            continue
        cleaned.append(ch)
    return re.sub(r" {2,}", " ", "".join(cleaned))


def read_unreleased_bullets(changelog_path: pathlib.Path) -> list[str]:
    if not changelog_path.is_file():
        return []
    text = changelog_path.read_text(encoding="utf-8")
    in_unreleased = False
    bullets: list[str] = []
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if re.match(r"^##\s+\[Unreleased\]", line, re.IGNORECASE):
            in_unreleased = True
            continue
        if in_unreleased and line.startswith("## "):
            break
        if in_unreleased and line.startswith("- "):
            # Strip markdown backticks and bold markers for crisp TestFlight plain text.
            clean = line[2:].strip()
            clean = clean.replace("`", "")
            clean = re.sub(r"\*\*([^*]+)\*\*", r"\1", clean)
            bullets.append(f"• {clean}")
    # Newest entries are appended to the end of each [Unreleased] section.
    bullets.reverse()
    return bullets


def recent_commit_subjects(limit: int = 8) -> list[str]:
    try:
        tags = subprocess.check_output(
            ["git", "tag", "--list", "testflight-*", "--sort=-v:refname"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).splitlines()
        rev_range = f"{tags[0]}..HEAD" if tags else f"HEAD~{limit}..HEAD"
        if tags:
            # If HEAD itself is already tagged with tags[0], compare against the previous tag.
            head_sha = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
            tag_sha = subprocess.check_output(["git", "rev-list", "-n", "1", tags[0]], text=True).strip()
            if head_sha == tag_sha and len(tags) > 1:
                rev_range = f"{tags[1]}..HEAD"
        out = subprocess.check_output(
            ["git", "log", rev_range, "--pretty=format:%s", f"-n{limit}"],
            text=True,
            stderr=subprocess.DEVNULL,
        )
        return [f"• {line.strip()}" for line in out.splitlines() if line.strip()]
    except Exception:
        return []


def build_notes(repo_root: pathlib.Path) -> str:
    footer = f"\n\nFull changelog:\n{CHANGELOG_URL}"
    commits = recent_commit_subjects(limit=8)
    unreleased = read_unreleased_bullets(repo_root / "CHANGELOG.md")

    sections: list[str] = []
    if commits:
        sections.append("Recent changes:\n" + "\n".join(commits))
    if unreleased:
        sections.append("In this release:\n" + "\n".join(unreleased))
    body = "\n\n".join(sections).strip()
    if not body:
        body = "Latest Kevin build."

    budget = MAX_CHARS - len(footer)
    if len(body) > budget:
        trimmed_lines: list[str] = []
        used = 0
        for line in body.splitlines():
            needed = len(line) + (1 if trimmed_lines else 0)
            if used + needed > budget - 4:
                break
            trimmed_lines.append(line)
            used += needed
        body = "\n".join(trimmed_lines).rstrip() + "\n..."
    return sanitize_for_asc(body + footer)


def main() -> int:
    repo_root = pathlib.Path(__file__).resolve().parent.parent
    sys.stdout.write(build_notes(repo_root))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
