#!/usr/bin/env python3
"""Exercise the Studio relay against slow and late-installed simulator containers."""
import contextlib
import importlib.util
import io
from pathlib import Path
import subprocess
import tempfile
import time
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("studio_shots", Path(__file__).with_name("studio-shots.py"))
shots = importlib.util.module_from_spec(spec)
spec.loader.exec_module(shots)


class RelayTests(unittest.TestCase):
    def test_slow_runner_is_retried_twice_and_then_forwards_the_waiting_request(self):
        with tempfile.TemporaryDirectory() as root:
            root = Path(root)
            for bundle in (shots.APP, shots.RUNNER):
                (root / bundle / "Documents").mkdir(parents=True)
            request = "layout-request.json"
            (root / shots.RUNNER / "Documents" / request).write_text("request")
            calls = {shots.RUNNER: [], shots.APP: []}

            def lookup(operation, device, bundle, kind, timeout):
                calls[bundle].append(timeout)
                if bundle == shots.RUNNER and len(calls[bundle]) <= 2:
                    raise subprocess.TimeoutExpired(["xcrun", "simctl", operation, device, bundle, kind], timeout)
                return str(root / bundle)

            relay = shots.LayoutRelay("udid", "iphone-17", root)
            with patch.object(shots, "sim", lookup), contextlib.redirect_stdout(io.StringIO()):
                for _ in range(3):
                    relay.retry_at = 0
                    relay.step(time.monotonic() + 200)
            self.assertEqual(calls, {shots.RUNNER: [30, 30, 30], shots.APP: [30]})
            self.assertTrue((root / shots.RUNNER / "Documents/layout-relay-ready").exists())
            self.assertEqual((root / shots.APP / "Documents" / request).read_text(), "request")

    def test_timeouts_keep_the_failing_device_and_command_and_respect_the_matrix_deadline(self):
        relay = shots.LayoutRelay("udid", "ipad", Path("."))
        def slow(operation, device, bundle, kind, timeout):
            self.assertGreater(timeout, 0)
            self.assertLessEqual(timeout, 4)
            raise subprocess.TimeoutExpired(["xcrun", "simctl", operation, device, bundle, kind], timeout)
        with patch.object(shots, "sim", slow), contextlib.redirect_stdout(io.StringIO()):
            for _ in range(2):
                self.assertIsNone(relay.locate(shots.APP, time.monotonic() + 4))
            with self.assertRaisesRegex(RuntimeError, r"ipad: xcrun simctl get_app_container.*attempt 3/3"):
                relay.locate(shots.APP, time.monotonic() + 4)
            with self.assertRaises(TimeoutError):
                relay.locate(shots.APP, time.monotonic() - 1)


if __name__ == "__main__":
    unittest.main()
