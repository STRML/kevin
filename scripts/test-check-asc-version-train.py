#!/usr/bin/env python3
"""Tests for scripts/check-asc-version-train.py."""

from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest
import zipfile


SCRIPT = Path(__file__).resolve().parent / "check-asc-version-train.py"
SPEC = importlib.util.spec_from_file_location("check_asc_version_train", SCRIPT)
assert SPEC and SPEC.loader
MOD = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(MOD)


def make_versions_payload(entries: list[tuple[str, str, str, str]]) -> dict:
    return {
        "data": [
            {
                "type": "appStoreVersions",
                "id": f"id-{idx}",
                "attributes": {
                    "versionString": ver,
                    "appVersionState": app_ver_state,
                    "appStoreState": app_store_state,
                    "platform": platform,
                },
            }
            for idx, (ver, app_ver_state, app_store_state, platform) in enumerate(entries)
        ]
    }


class CheckAscVersionTrainTests(unittest.TestCase):
    def test_rejects_same_version_as_closed_train(self) -> None:
        payload = make_versions_payload(
            [
                ("1.0.1", "READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "IOS"),
                ("1.0", "READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "IOS"),
            ]
        )
        ok, msg = MOD.check_version_train("1.0.1", payload)
        self.assertFalse(ok)
        self.assertIn("ITMS-90186", msg)
        self.assertIn("ITMS-90062", msg)
        self.assertIn("1.0.2", msg)

    def test_rejects_older_or_equivalent_trailing_zero_version(self) -> None:
        payload = make_versions_payload(
            [("1.0", "READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "IOS")]
        )
        ok_eq, msg_eq = MOD.check_version_train("1.0.0", payload)
        self.assertFalse(ok_eq)
        self.assertIn("1.0.1", msg_eq)

        payload_higher = make_versions_payload(
            [("1.0.10", "PENDING_DEVELOPER_RELEASE", "PENDING_DEVELOPER_RELEASE", "IOS")]
        )
        ok_lower, msg_lower = MOD.check_version_train("1.0.2", payload_higher)
        self.assertFalse(ok_lower)
        self.assertIn("1.0.11", msg_lower)

    def test_allows_version_above_highest_closed_even_when_prepare_version_exists(self) -> None:
        payload = make_versions_payload(
            [
                ("1.0.2", "PREPARE_FOR_SUBMISSION", "PREPARE_FOR_SUBMISSION", "IOS"),
                ("1.0.1", "READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "IOS"),
                ("1.0", "READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "IOS"),
            ]
        )
        ok, msg = MOD.check_version_train("1.0.2", payload)
        self.assertTrue(ok)
        self.assertIn("PASS: version 1.0.2", msg)
        self.assertIn("1.0.1", msg)

    def test_ignores_other_platform_closed_versions(self) -> None:
        payload = make_versions_payload(
            [("2.0.0", "READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "MAC_OS")]
        )
        ok, msg = MOD.check_version_train("1.0.0", payload, platform="IOS")
        self.assertTrue(ok)
        self.assertIn("no closed IOS", msg)

    def test_reads_project_yml_and_detects_target_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            yml = Path(tmp) / "project.yml"
            yml.write_text(
                '        MARKETING_VERSION: "1.0.2"\n'
                '        MARKETING_VERSION: "1.0.2"\n',
                encoding="utf-8",
            )
            self.assertEqual(MOD.read_marketing_version_from_project_yml(yml), "1.0.2")

            yml.write_text(
                '        MARKETING_VERSION: "1.0.2"\n'
                '        MARKETING_VERSION: "1.0.1"\n',
                encoding="utf-8",
            )
            with self.assertRaisesRegex(ValueError, "inconsistent MARKETING_VERSION"):
                MOD.read_marketing_version_from_project_yml(yml)

    def test_reads_ipa_and_detects_extension_mismatch(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            ipa = Path(tmp) / "Kevin.ipa"
            with zipfile.ZipFile(ipa, "w") as zf:
                zf.writestr(
                    "Payload/Kevin.app/Info.plist",
                    plistlib.dumps({"CFBundleShortVersionString": "1.0.2"}),
                )
                zf.writestr(
                    "Payload/Kevin.app/PlugIns/Widgets.appex/Info.plist",
                    plistlib.dumps({"CFBundleShortVersionString": "1.0.2"}),
                )
            self.assertEqual(MOD.read_short_version_from_ipa(ipa), "1.0.2")

            bad_ipa = Path(tmp) / "Bad.ipa"
            with zipfile.ZipFile(bad_ipa, "w") as zf:
                zf.writestr(
                    "Payload/Kevin.app/Info.plist",
                    plistlib.dumps({"CFBundleShortVersionString": "1.0.2"}),
                )
                zf.writestr(
                    "Payload/Kevin.app/PlugIns/Widgets.appex/Info.plist",
                    plistlib.dumps({"CFBundleShortVersionString": "1.0.1"}),
                )
            with self.assertRaisesRegex(ValueError, "version mismatch"):
                MOD.read_short_version_from_ipa(bad_ipa)

    def test_cli_exit_codes_with_fixture_json(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            versions_file = Path(tmp) / "versions.json"
            versions_file.write_text(
                json.dumps(
                    make_versions_payload(
                        [("1.0.1", "READY_FOR_DISTRIBUTION", "READY_FOR_SALE", "IOS")]
                    )
                ),
                encoding="utf-8",
            )
            fail = subprocess.run(
                [sys.executable, str(SCRIPT), "--version", "1.0.1", "--versions-json", str(versions_file)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                check=False,
            )
            self.assertEqual(fail.returncode, 1)
            self.assertIn("ITMS-90186", fail.stderr)

            passed = subprocess.run(
                [sys.executable, str(SCRIPT), "--version", "1.0.2", "--versions-json", str(versions_file)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
                check=False,
            )
            self.assertEqual(passed.returncode, 0)
            self.assertIn("PASS: version 1.0.2", passed.stdout)


if __name__ == "__main__":
    unittest.main()
