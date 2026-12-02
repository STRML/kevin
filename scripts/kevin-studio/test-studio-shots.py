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

    def test_rejected_landscape_does_not_interrupt_other_images_or_control_requests(self):
        with tempfile.TemporaryDirectory() as root:
            dest = Path(root)
            relay = shots.LayoutRelay("udid", "iphone-17", dest)
            for bundle in (shots.APP, shots.RUNNER):
                docs = dest / bundle / "Documents"
                docs.mkdir(parents=True)
                relay.documents[bundle] = docs
            runner = relay.documents[shots.RUNNER]
            bad = runner / "layout--agents--landscape.png"

            def png_header(width, height):
                return b"\x89PNG\r\n\x1a\n" + (13).to_bytes(4, "big") + b"IHDR" + width.to_bytes(4, "big") + height.to_bytes(4, "big")

            bad.write_bytes(png_header(1206, 2622))
            (runner / "layout--agents--portrait.png").write_bytes(png_header(1206, 2622))
            issue = "agents/portrait: agent.row.alpha center hit console.tab-menu"
            (runner / "layout--agents--portrait.txt").write_text(issue)
            (runner / "layout-request.json").write_text("next scene")
            relay.step(time.monotonic() + 3)
            self.assertIn("1206x2622", relay.invalid[bad.name])
            self.assertTrue((dest / "agents-iphone-17-portrait.png").exists())
            self.assertFalse((dest / "agents-iphone-17-landscape.png").exists())
            report = "agents-iphone-17-portrait.txt"
            self.assertEqual((dest / report).read_text(), issue)
            failures = []
            shots.index(dest, failures)
            self.assertIn(f'href="{report}"', (dest / "index.html").read_text())
            self.assertTrue(any("1 layout issues" in failure for failure in failures))
            self.assertEqual((relay.documents[shots.APP] / "layout-request.json").read_text(), "next scene")
            bad.write_bytes(png_header(2622, 1206))
            relay.step(time.monotonic() + 3)
            self.assertFalse(relay.invalid)
            self.assertTrue((dest / "agents-iphone-17-landscape.png").exists())

    def test_light_device_fails_before_running_xctest(self):
        with tempfile.TemporaryDirectory() as root, patch.object(shots, "sim", return_value="light"), patch.object(shots, "run_logged") as run:
            with self.assertRaisesRegex(RuntimeError, "ipad: expected dark appearance"):
                shots.exercise("ipad", "udid", "plan", Path(root), time.monotonic() + 8)
            run.assert_not_called()

    def test_only_initial_duo_shell_crash_gets_one_deadline_bounded_reboot(self):
        crash = f"Testing failed:\nSimulator device failed to launch {shots.RUNNER}. The system shell probably crashed."
        for label, output, status_after_reboot, expected_attempts in [
                (shots.DUO_OUTER, crash, 0, 2), (shots.DUO_OUTER, crash, 71, 2),
                ("ipad", crash, 0, 1), (shots.DUO_OUTER, "test: error: a control was covered", 0, 1)]:
            with self.subTest(label=label, output=output, retry_status=status_after_reboot), tempfile.TemporaryDirectory() as root:
                dest = Path(root)
                (dest / "logs").mkdir()
                attempts = []
                def run(args, log, deadline, relay):
                    attempts.append((log, args[-1]))
                    code = 71 if len(attempts) == 1 else status_after_reboot
                    log.write_text(output if code else "passed")
                    return code
                with patch.object(shots, "run_logged", run), patch.object(shots, "sim", return_value="dark") as sim, contextlib.redirect_stdout(io.StringIO()):
                    if expected_attempts == 2 and status_after_reboot == 0:
                        shots.exercise(label, "udid", "plan", dest, time.monotonic() + 8)
                    else:
                        with self.assertRaisesRegex(RuntimeError, label):
                            shots.exercise(label, "udid", "plan", dest, time.monotonic() + 8)
                self.assertEqual(len(set(attempts)), expected_attempts)
                operations = [c.args[0] for c in sim.call_args_list]
                self.assertEqual(operations.count("shutdown"), expected_attempts - 1)
                self.assertEqual(operations.count("bootstatus"), expected_attempts - 1)
                self.assertNotIn("io", operations)
                self.assertEqual([call.args[2:] for call in sim.call_args_list if call.args[0] == "ui"],
                                 [("appearance", "dark"), ("appearance",)] * expected_attempts)
                for call in sim.call_args_list:
                    self.assertGreater(call.kwargs["timeout"], 0)
                    self.assertLessEqual(call.kwargs["timeout"], 8)


if __name__ == "__main__":
    unittest.main()
