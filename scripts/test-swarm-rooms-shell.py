#!/usr/bin/env python3
"""Run the actual Swift watch command against an isolated, silent swarm."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parent.parent


class WatchFixture:
    def __init__(self, command, mode):
        self.directory = tempfile.TemporaryDirectory(prefix="kevin-swarm-watch-")
        folder = Path(self.directory.name)
        self.marker = folder / "started"
        swarm = folder / "swarm"
        swarm.write_text(
            "#!/bin/sh\n"
            "[ \"$1\" = '--room=-fixture' ] || exit 40\n"
            "if [ \"$2\" = send ]; then\n"
            "  [ \"$3\" = --from ] && [ \"$4\" = phone ] || exit 42\n"
            "  [ \"$5\" = '--to=@fixture' ] && [ \"$6\" = - ] || exit 43\n"
            "  exec /bin/cat\n"
            "fi\n"
            "[ \"$2\" = '--json' ] && [ \"$3\" = watch ] || exit 41\n"
            "printf '%s\\n' \"$$\" > \"$SWARM_FIXTURE_MARKER\"\n"
            "if [ \"$SWARM_FIXTURE_MODE\" = exit ]; then exit 23; fi\n"
            "exec /bin/sleep 60\n"
        )
        swarm.chmod(0o700)
        self.proc = subprocess.Popen(
            ["/bin/sh", "-c", command], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, start_new_session=True,
            env={**os.environ, "PATH": f"{folder}:/usr/bin:/bin",
                 "SWARM_FIXTURE_MARKER": str(self.marker), "SWARM_FIXTURE_MODE": mode},
        )

    def close(self):
        try:
            os.killpg(self.proc.pid, 9)
        except ProcessLookupError:
            pass
        self.proc.wait(timeout=5)
        self.proc.stdin.close()
        self.proc.stdout.close()
        self.directory.cleanup()


@unittest.skipUnless(shutil.which("swiftc"), "needs swiftc")
class SwarmRoomsShellTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        with tempfile.TemporaryDirectory(prefix="kevin-swarm-command-") as directory:
            folder = Path(directory)
            helper = ROOT / "Sources/Heeler/Transport/HostHelperScript.swift"
            quote = re.search(
                r"    static func quote\(_ text: String\) -> String \{.*?^    \}",
                helper.read_text(), re.M | re.S,
            ).group()
            (folder / "Quote.swift").write_text(f"import Foundation\nenum HostHelperScript {{\n{quote}\n}}\n")
            (folder / "main.swift").write_text(
                'if CommandLine.arguments.last == "post" {\n'
                '    print(SwarmRoomsCommand.post(room: "-fixture", recipients: "@fixture"))\n'
                '} else {\n'
                '    print(SwarmRoomsCommand.watch(room: "-fixture", count: 100))\n'
                '}\n'
            )
            executable = folder / "command"
            subprocess.run(
                ["swiftc", "-swift-version", "6", "-module-cache-path", str(folder / "modules"),
                 str(ROOT / "Sources/Heeler/SwarmRooms/SwarmRoomsCommand.swift"),
                 str(folder / "Quote.swift"), str(folder / "main.swift"), "-o", str(executable)],
                check=True,
            )
            cls.command = subprocess.check_output([executable], text=True).strip()
            cls.post_command = subprocess.check_output([executable, "post"], text=True).strip()

    def test_idle_watch_exits_on_stdin_eof(self):
        fixture = WatchFixture(self.command, "idle")
        self.addCleanup(fixture.close)
        deadline = time.monotonic() + 5
        while not fixture.marker.exists():
            self.assertIsNone(fixture.proc.poll())
            self.assertLess(time.monotonic(), deadline)
            time.sleep(0.01)
        fixture.proc.communicate(input=b"", timeout=5)
        with self.assertRaises(ProcessLookupError):
            os.kill(int(fixture.marker.read_text()), 0)

    def test_swarm_exit_closes_output_with_stdin_held_open(self):
        fixture = WatchFixture(self.command, "exit")
        self.addCleanup(fixture.close)
        self.assertEqual(fixture.proc.wait(timeout=5), 23)
        self.assertTrue(fixture.marker.exists())

    def test_post_reads_literal_bytes_from_stdin(self):
        fixture = WatchFixture(self.post_command, "post")
        self.addCleanup(fixture.close)
        body = "quotes ' and $(echo example)\n🚲".encode()
        stdout, _ = fixture.proc.communicate(input=body, timeout=5)
        self.assertEqual(fixture.proc.returncode, 0)
        self.assertEqual(stdout, body)


if __name__ == "__main__":
    unittest.main()
