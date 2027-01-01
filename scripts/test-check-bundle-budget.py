#!/usr/bin/env python3
"""Exercise the bundle budget against small synthetic app archives."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import struct
import tempfile
import unittest
import zipfile
from pathlib import Path
from unittest import mock

SCRIPT = Path(__file__).with_name("check-bundle-budget.py")
SPEC = importlib.util.spec_from_file_location("check_bundle_budget", SCRIPT)
assert SPEC is not None and SPEC.loader is not None
budget = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(budget)

EXPORTED, LOCAL, PRIVATE_EXTERN, UNDEFINED, ABSOLUTE = 0x0F, 0x0E, 0x1F, 0x01, 0x03
CPU_TYPE_ARM64, MH_EXECUTE, LC_UUID = 0x0100000C, 2, 0x1B


def mach_o(symbols: list[tuple[str, int]], uuid: bytes = b"u" * 16) -> bytes:
    strings, entries = b"\0", b""
    for name, kind in symbols:
        entries += struct.pack("<IBBHQ", len(strings), kind, 1, 0, 0)
        strings += name.encode() + b"\0"
    symoff = 32 + 24 + 24
    header = struct.pack("<8I", budget.MH_MAGIC_64, CPU_TYPE_ARM64, 0, MH_EXECUTE, 2, 48, 0, 0)
    symtab = struct.pack(
        "<6I", budget.LC_SYMTAB, 24, symoff, len(symbols), symoff + len(entries), len(strings)
    )
    return header + symtab + struct.pack("<II", LC_UUID, 24) + uuid + entries + strings


class BudgetTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="heeler-budget-")
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        self.app, self.archive, self.ipa = root / "Kevin.app", root / "a.xcarchive", root / "k.ipa"
        self.runtime = mach_o([(budget.RUNTIME_EXPORT, EXPORTED)])
        self.write(self.app / "Kevin", mach_o([]))
        self.write(self.app / budget.RUNTIME, self.runtime)
        self.write(self.app / "Assets.car", b"car")
        self.write_ipa(b"ipa")
        for binary, dsym in budget.DSYMS.items():
            self.write(self.archive / "dSYMs" / dsym, (self.app / binary).read_bytes())
        for name, value in (
            ("APP_CEILING", 10_000),
            ("IPA_PAYLOAD_CEILING", 3),
            ("FILE_CEILINGS", {"Kevin": 1_000, budget.RUNTIME: 1_000_000, "Assets.car": 3}),
        ):
            patch = mock.patch.object(budget, name, value)
            patch.start()
            self.addCleanup(patch.stop)

    def write(self, path: Path, data: bytes):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

    def write_ipa(self, payload: bytes, name: str = budget.IPA_EXECUTABLE):
        with zipfile.ZipFile(self.ipa, "w") as ipa:
            ipa.writestr(name, payload)
            ipa.writestr("Symbols/a.symbols", b"not counted")

    def run_check(self) -> tuple[int, str]:
        errors = io.StringIO()
        argv = ["--app", str(self.app), "--ipa", str(self.ipa), "--archive", str(self.archive)]
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(errors):
            status = budget.main(argv)
        return status, errors.getvalue()

    def assert_fails(self, message: str):
        status, errors = self.run_check()
        self.assertEqual(status, 1)
        self.assertIn(message, errors)

    def test_passes_at_the_ceilings(self):
        self.assertEqual(self.run_check(), (0, ""))

    def test_fails_one_byte_over_a_file_ceiling(self):
        self.write(self.app / "Assets.car", b"cars")
        self.assert_fails("Assets.car is 1 bytes over budget")

    def test_fails_when_the_whole_app_grows(self):
        self.write(self.app / "new-resource", b"x" * 10_000)
        self.assert_fails("Kevin.app is")

    def test_fails_when_the_ipa_grows(self):
        self.write_ipa(b"ipa!")
        self.assert_fails("IPA Payload is 1 bytes over budget")

    def test_fails_on_an_ipa_without_the_app_executable(self):
        for name in ("Symbols/b.symbols", "Payload/Kevin.app/Info.plist"):
            with self.subTest(name=name):
                self.write_ipa(b"ipa", name)
                self.assert_fails("IPA has no Payload/Kevin.app/Kevin")

    def test_keeps_app_failures_when_the_ipa_cannot_be_read(self):
        self.write(self.app / "Assets.car", b"cars")
        self.write(self.ipa, b"not a zip")
        self.assert_fails("Assets.car is 1 bytes over budget")
        self.assert_fails("not a zip file")

    def test_fails_when_a_budgeted_file_is_missing(self):
        (self.app / "Assets.car").unlink()
        self.assert_fails("Assets.car is missing")

    def test_fails_when_the_runtime_is_not_stripped(self):
        extra = [("local", LOCAL)] * (budget.MAX_RUNTIME_SYMBOLS - 1)
        self.write(self.app / budget.RUNTIME, mach_o([(budget.RUNTIME_EXPORT, EXPORTED), *extra]))
        self.assert_fails("it was not stripped")

    def test_fails_unless_the_entry_point_is_exported(self):
        for kind in (LOCAL, PRIVATE_EXTERN, UNDEFINED, ABSOLUTE):
            with self.subTest(kind=kind):
                self.write(self.app / budget.RUNTIME, mach_o([(budget.RUNTIME_EXPORT, kind)]))
                self.assert_fails("does not export")

    def test_fails_without_a_dsym(self):
        (self.archive / "dSYMs" / budget.DSYMS["Kevin"]).unlink()
        self.assert_fails("dSYM for Kevin is missing")

    def test_fails_on_a_dsym_from_another_build(self):
        self.write(self.archive / "dSYMs" / budget.DSYMS["Kevin"], mach_o([], uuid=b"v" * 16))
        self.assert_fails("dSYM for Kevin is from another build")

    def test_fails_when_binary_and_dsym_are_cut_off_before_the_uuid(self):
        cut = struct.pack("<8I", budget.MH_MAGIC_64, CPU_TYPE_ARM64, 0, MH_EXECUTE, 1, 24, 0, 0)
        cut += struct.pack("<II", LC_UUID, 24)
        self.write(self.app / "Kevin", cut)
        self.write(self.archive / "dSYMs" / budget.DSYMS["Kevin"], cut)
        self.assert_fails("dwarfdump")

    def test_fails_on_a_binary_it_cannot_read(self):
        self.write(self.app / budget.RUNTIME, bytes(64))
        self.assert_fails("not a thin 64-bit Mach-O")

    def test_fails_on_malformed_load_commands_and_string_tables(self):
        # Byte offsets in mach_o(): the first command's cmdsize, then LC_SYMTAB's strsize.
        for offset, value, message in (
            (36, 0, "load command of 0 bytes"),
            (52, 1_000_000, "string table runs past the end"),
            (52, 1, "subsection not found"),
        ):
            with self.subTest(message=message):
                broken = bytearray(self.runtime)
                struct.pack_into("<I", broken, offset, value)
                self.write(self.app / budget.RUNTIME, bytes(broken))
                self.assert_fails(message)


if __name__ == "__main__":
    unittest.main()
