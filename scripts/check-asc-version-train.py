#!/usr/bin/env python3
"""Fail fast before archiving or uploading when MARKETING_VERSION targets a closed ASC train.

Once an App Store version is approved/released, Apple closes that CFBundleShortVersionString
train permanently for ALL new uploads (including internal TestFlight builds) and rejects
uploads asynchronously with ITMS-90186 and ITMS-90062. `asc builds next-build-number` does
not warn when a train is closed.
"""

from __future__ import annotations

import argparse
import json
from pathlib import Path
import plistlib
import re
import subprocess
import sys
import zipfile


CLOSED_TRAIN_STATES = frozenset(
    {
        "READY_FOR_DISTRIBUTION",
        "READY_FOR_SALE",
        "PENDING_DEVELOPER_RELEASE",
        "PENDING_APPLE_RELEASE",
        "PROCESSING_FOR_APP_STORE",
        "PROCESSING_FOR_DISTRIBUTION",
        "PREORDER_READY_FOR_SALE",
        "REPLACED_WITH_NEW_VERSION",
        "DEVELOPER_REMOVED_FROM_SALE",
        "REMOVED_FROM_SALE",
    }
)

MARKETING_VERSION_RE = re.compile(
    r'^\s*MARKETING_VERSION\s*:\s*["\']?([^"\'#\s]+)["\']?\s*(?:#.*)?$'
)


def parse_version(raw: str) -> tuple[int, ...]:
    value = raw.strip()
    if not value:
        raise ValueError("version string is empty")
    parts = value.split(".")
    try:
        nums = tuple(int(p) for p in parts)
    except ValueError as exc:
        raise ValueError(f"invalid numeric version {raw!r}") from exc
    if any(n < 0 for n in nums):
        raise ValueError(f"negative component in version {raw!r}")
    return nums


def normalize_version(version: tuple[int, ...]) -> tuple[int, ...]:
    """Normalize trailing zeros so 1.0 and 1.0.0 compare equal, matching Apple's check."""
    trimmed = list(version)
    while len(trimmed) > 1 and trimmed[-1] == 0:
        trimmed.pop()
    return tuple(trimmed)


def compare_versions(a: str, b: str) -> int:
    na = normalize_version(parse_version(a))
    nb = normalize_version(parse_version(b))
    if na < nb:
        return -1
    if na > nb:
        return 1
    return 0


def suggest_next_version(closed_version: str) -> str:
    parts = list(parse_version(closed_version))
    if len(parts) == 1:
        parts.extend([0, 1])
    elif len(parts) == 2:
        parts.append(1)
    else:
        parts[-1] += 1
    return ".".join(str(p) for p in parts)


def read_marketing_version_from_project_yml(path: Path) -> str:
    if not path.is_file():
        raise ValueError(f"project file not found: {path}")
    found: list[str] = []
    for line in path.read_text(encoding="utf-8").splitlines():
        match = MARKETING_VERSION_RE.match(line)
        if match:
            found.append(match.group(1))
    if not found:
        raise ValueError(f"no MARKETING_VERSION entries found in {path}")
    unique = sorted(set(found))
    if len(unique) > 1:
        raise ValueError(
            f"inconsistent MARKETING_VERSION values in {path}: {', '.join(unique)}"
        )
    return unique[0]


def read_short_version_from_ipa(ipa_path: Path) -> str:
    if not ipa_path.is_file():
        raise ValueError(f"IPA not found: {ipa_path}")
    with zipfile.ZipFile(ipa_path, "r") as archive:
        names = archive.namelist()
        app_plists = [
            n
            for n in names
            if re.fullmatch(r"Payload/[^/]+\.app/Info\.plist", n)
        ]
        if len(app_plists) != 1:
            raise ValueError(
                f"expected 1 app Info.plist in {ipa_path}, found {len(app_plists)}"
            )
        app_info = plistlib.loads(archive.read(app_plists[0]))
        app_version = str(app_info.get("CFBundleShortVersionString", "")).strip()
        if not app_version:
            raise ValueError(f"CFBundleShortVersionString missing in {app_plists[0]}")
        app_build = str(app_info.get("CFBundleVersion", "")).strip()

        embedded_patterns = (
            r"Payload/[^/]+\.app/PlugIns/[^/]+\.appex/Info\.plist",
            r"Payload/[^/]+\.app/Watch/[^/]+\.app/Info\.plist",
            r"Payload/[^/]+\.app/Watch/[^/]+\.app/PlugIns/[^/]+\.appex/Info\.plist",
        )
        embedded_plists = sorted(
            n
            for n in names
            if any(re.fullmatch(pattern, n) for pattern in embedded_patterns)
        )
        for ext_plist in embedded_plists:
            ext_info = plistlib.loads(archive.read(ext_plist))
            ext_version = str(ext_info.get("CFBundleShortVersionString", "")).strip()
            if ext_version and ext_version != app_version:
                raise ValueError(
                    f"version mismatch in {ipa_path}: app is {app_version}, "
                    f"{ext_plist} is {ext_version}"
                )
            ext_build = str(ext_info.get("CFBundleVersion", "")).strip()
            if app_build and ext_build != app_build:
                raise ValueError(
                    f"build mismatch in {ipa_path}: app is {app_build}, "
                    f"{ext_plist} is {ext_build or '<missing>'}"
                )
        return app_version


def fetch_asc_versions(app_id: str, platform: str) -> dict:
    cmd = [
        "asc",
        "versions",
        "list",
        "--app",
        app_id,
        "--platform",
        platform,
        "--paginate",
        "--output",
        "json",
    ]
    completed = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        check=False,
    )
    if completed.returncode != 0:
        detail = (completed.stderr or completed.stdout).strip()
        raise RuntimeError(f"asc versions list failed (exit {completed.returncode}): {detail}")
    try:
        return json.loads(completed.stdout)
    except json.JSONDecodeError as exc:
        raise RuntimeError(f"invalid JSON from asc versions list: {exc}") from exc


def highest_closed_version(payload: dict, platform: str) -> tuple[str, str] | None:
    best: tuple[str, str] | None = None
    for item in payload.get("data", []):
        attrs = item.get("attributes") or {}
        item_platform = str(attrs.get("platform") or "").upper()
        if item_platform and item_platform != platform.upper():
            continue
        states = [
            str(attrs.get("appVersionState") or "").upper(),
            str(attrs.get("appStoreState") or "").upper(),
        ]
        closed_state = next((s for s in states if s in CLOSED_TRAIN_STATES), None)
        if not closed_state:
            continue
        version_str = str(attrs.get("versionString") or "").strip()
        if not version_str:
            continue
        if best is None or compare_versions(version_str, best[0]) > 0:
            best = (version_str, closed_state)
    return best


def check_version_train(
    candidate_version: str,
    versions_payload: dict,
    platform: str = "IOS",
) -> tuple[bool, str]:
    parse_version(candidate_version)
    closed = highest_closed_version(versions_payload, platform)
    if closed is None:
        return (
            True,
            f"PASS: version {candidate_version} is open for upload (no closed {platform} App Store versions found).",
        )
    closed_version, closed_state = closed
    if compare_versions(candidate_version, closed_version) <= 0:
        suggested = suggest_next_version(closed_version)
        return (
            False,
            (
                f"FAIL: version {candidate_version} is on or below closed {platform} train "
                f"{closed_version} ({closed_state}).\n"
                f"Apple rejects uploads on closed trains with ITMS-90186 / ITMS-90062 "
                f"(including internal TestFlight builds).\n"
                f"Bump MARKETING_VERSION in project.yml (all targets) to at least {suggested} "
                f"or pass VERSION={suggested} before archiving."
            ),
        )
    return (
        True,
        (
            f"PASS: version {candidate_version} is open for upload "
            f"(highest closed {platform} App Store version: {closed_version} [{closed_state}])."
        ),
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="Verify target MARKETING_VERSION is above every closed App Store Connect version train."
    )
    parser.add_argument("--app", help="Numeric App Store Connect app ID (required unless --versions-json is used)")
    parser.add_argument("--platform", default="IOS", help="ASC platform (default: IOS)")
    parser.add_argument("--version", help="Explicit target CFBundleShortVersionString / MARKETING_VERSION")
    parser.add_argument("--ipa", type=Path, help="Inspect CFBundleShortVersionString inside an exported .ipa")
    parser.add_argument(
        "--project-yml",
        type=Path,
        default=Path(__file__).resolve().parent.parent / "project.yml",
        help="Path to XcodeGen project.yml when neither --ipa nor --version is given",
    )
    parser.add_argument(
        "--versions-json",
        type=Path,
        help="Read asc versions list JSON from a file instead of calling asc (for tests)",
    )
    args = parser.parse_args(argv)

    try:
        if args.ipa is not None:
            candidate = read_short_version_from_ipa(args.ipa)
        elif args.version:
            candidate = args.version.strip()
        else:
            candidate = read_marketing_version_from_project_yml(args.project_yml)

        if args.versions_json is not None:
            payload = json.loads(args.versions_json.read_text(encoding="utf-8"))
        else:
            if not args.app:
                parser.error("--app is required when --versions-json is not provided")
            payload = fetch_asc_versions(args.app, args.platform)

        ok, message = check_version_train(candidate, payload, platform=args.platform)
    except Exception as exc:
        print(f"FAIL: {exc}", file=sys.stderr)
        return 1

    stream = sys.stdout if ok else sys.stderr
    print(message, file=stream)
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
