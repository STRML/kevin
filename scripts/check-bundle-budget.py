#!/usr/bin/env python3
"""Fail when a Release Kevin.app grows past its size budget."""

from __future__ import annotations

import argparse
import struct
import sys
import zipfile
from pathlib import Path

from testflight import ReleaseError, macho_uuids

RUNTIME = "Frameworks/HeelerOverlayRuntime.framework/HeelerOverlayRuntime"
RUNTIME_EXPORT = "_heeler_overlay_install_runtime"
IPA_EXECUTABLE = "Payload/Kevin.app/Kevin"
MAX_RUNTIME_SYMBOLS = 5_000

# Bytes: an unsigned Release archive plus 5%. Lower them when a build shrinks.
APP_CEILING = 113_202_000
# Compressed Payload/ only: Symbols/ depends on the export options.
IPA_PAYLOAD_CEILING = 54_852_000
FILE_CEILINGS = {
    "Kevin": 64_317_000,
    RUNTIME: 29_925_000,
    "Assets.car": 11_021_000,
}
# Binary in the app, and its dSYM in the archive.
DSYMS = {
    "Kevin": "Kevin.app.dSYM/Contents/Resources/DWARF/Kevin",
    RUNTIME: "HeelerOverlayRuntime.framework.dSYM/Contents/Resources/DWARF/HeelerOverlayRuntime",
}

MH_MAGIC_64 = 0xFEEDFACF
LC_SYMTAB = 0x2
N_STAB, N_PEXT, N_TYPE, N_EXT, N_SECT = 0xE0, 0x10, 0x0E, 0x01, 0x0E


def load_commands(data: bytes, path: Path) -> dict[int, int]:
    """Offset of each load command in a thin 64-bit Mach-O, by command number."""
    if len(data) < 32 or struct.unpack_from("<I", data)[0] != MH_MAGIC_64:
        raise ValueError(f"{path}: not a thin 64-bit Mach-O")
    commands, offset = {}, 32
    for _ in range(struct.unpack_from("<I", data, 16)[0]):
        command, size = struct.unpack_from("<II", data, offset)
        if size < 8:
            raise ValueError(f"{path}: load command of {size} bytes")
        commands[command] = offset
        offset += size
    return commands


def symbols(path: Path) -> tuple[int, set[str]]:
    """The symbol table's entry count and the names it exports."""
    data = path.read_bytes()
    offset = load_commands(data, path).get(LC_SYMTAB)
    if offset is None:
        return 0, set()
    symoff, count, stroff, strsize = struct.unpack_from("<IIII", data, offset + 8)
    strings = data[stroff : stroff + strsize]
    if len(strings) != strsize:
        raise ValueError(f"{path}: string table runs past the end of the file")
    exported = set()
    for index in range(count):
        name, kind = struct.unpack_from("<IB", data, symoff + index * 16)
        if kind & N_EXT and kind & N_TYPE == N_SECT and not kind & (N_STAB | N_PEXT):
            exported.add(strings[name : strings.index(b"\0", name)].decode())
    return count, exported


def over(label: str, size: int, ceiling: int) -> list[str]:
    print(f"{label}: {size:,} of {ceiling:,} bytes")
    return [f"{label} is {size - ceiling:,} bytes over budget"] if size > ceiling else []


def check_app(app: Path) -> list[str]:
    total = sum(
        f.stat().st_size for f in app.rglob("*") if f.is_file() and not f.is_symlink()
    )
    failures = over("Kevin.app", total, APP_CEILING)
    for name, ceiling in FILE_CEILINGS.items():
        if (app / name).is_file():
            failures += over(name, (app / name).stat().st_size, ceiling)
        else:
            failures.append(f"{name} is missing")
    if (app / RUNTIME).is_file():
        count, exported = symbols(app / RUNTIME)
        print(f"overlay runtime symbols: {count:,}")
        if count >= MAX_RUNTIME_SYMBOLS:
            failures.append(f"overlay runtime has {count:,} symbols; it was not stripped")
        if RUNTIME_EXPORT not in exported:
            failures.append(f"overlay runtime does not export {RUNTIME_EXPORT}")
    return failures


def check_ipa(path: Path) -> list[str]:
    with zipfile.ZipFile(path) as ipa:
        payload = [i for i in ipa.infolist() if i.filename.startswith("Payload/")]
    if IPA_EXECUTABLE not in {i.filename for i in payload}:
        return [f"IPA has no {IPA_EXECUTABLE}"]
    return over("IPA Payload", sum(i.compress_size for i in payload), IPA_PAYLOAD_CEILING)


def check_dsyms(app: Path, archive: Path) -> list[str]:
    failures = []
    for binary, dsym in DSYMS.items():
        path = archive / "dSYMs" / dsym
        if not path.is_file():
            failures.append(f"dSYM for {binary} is missing")
        elif (app / binary).is_file() and macho_uuids(path) != macho_uuids(app / binary):
            failures.append(f"dSYM for {binary} is from another build")
    return failures


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    parser.add_argument("--ipa", type=Path)
    parser.add_argument("--archive", type=Path, help="also require matching dSYMs")
    args = parser.parse_args(argv)
    failures = []
    try:
        failures += check_app(args.app)
        if args.ipa:
            failures += check_ipa(args.ipa)
        if args.archive:
            failures += check_dsyms(args.app, args.archive)
    except (OSError, ValueError, ReleaseError, struct.error, zipfile.BadZipFile) as error:
        failures.append(str(error))
    for failure in failures:
        print(f"error: {failure}", file=sys.stderr)
    return 1 if failures else 0


if __name__ == "__main__":
    raise SystemExit(main())
