#!/usr/bin/env python3
"""Run the actual Swift Swarm commands against an isolated fake swarm."""

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = Path(__file__).resolve().parent.parent
LOGIN_SHELLS = [
    shell for shell in (
        "/bin/sh", "/bin/bash", "/bin/zsh", "/bin/tcsh", "/bin/csh",
        shutil.which("fish"),
    ) if shell and os.access(shell, os.X_OK)
]
FAKE_SWARM = """#!/bin/sh
if [ "$1" = --json ] && [ "$2" = rooms ]; then
  [ "$SWARM_ARCHIVE_IDLE_HOURS" = 0 ] || exit 44
  [ "$SWARM_FIXTURE_MODE" = hang ] && exec /bin/sleep 60
  echo '[]'
  exit 0
fi
[ "$1" = '--room=-fixture' ] || exit 40
if [ "$2" = send ]; then
  [ "$3" = --from ] && [ "$4" = phone ] || exit 42
  [ "$5" = '--to=@fixture' ] && [ "$6" = - ] || exit 43
  exec /bin/cat
fi
[ "$2" = --json ] || exit 41
if [ "$3" = roster ]; then
  echo '[]'
  exit 0
fi
[ "$3" = watch ] || exit 41
printf '%s\\n' "$$" > "$SWARM_FIXTURE_MARKER"
if [ "$SWARM_FIXTURE_MODE" = exit ]; then exit 23; fi
if [ "$SWARM_FIXTURE_MODE" = wrapper ]; then
  /bin/sleep 60 &
  printf '%s\\n' "$!" > "$SWARM_FIXTURE_MARKER.child"
  wait
fi
exec /bin/sleep 60
"""


class Fixture:
    def __init__(self, command, mode, shell="/bin/sh", path_has_swarm=True):
        self.directory = tempfile.TemporaryDirectory(prefix="kevin-swarm-watch-")
        folder = Path(self.directory.name)
        self.marker = folder / "started"
        self.child_marker = Path(f"{self.marker}.child")
        swarm = folder / "swarm"
        swarm.write_text(FAKE_SWARM)
        swarm.chmod(0o700)
        search = f"{folder}:/usr/bin:/bin" if path_has_swarm else "/usr/bin:/bin"
        self.proc = subprocess.Popen(
            [shell, "-c", command], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, start_new_session=True,
            env={**os.environ, "PATH": search, "HOME": str(folder),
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

    def wait_for(self, marker):
        deadline = time.monotonic() + 5
        while not marker.exists() or not marker.read_text().strip():
            assert self.proc.poll() is None
            assert time.monotonic() < deadline
            time.sleep(0.01)
        return int(marker.read_text())


def gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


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
                'switch CommandLine.arguments.last {\n'
                'case "post": print(SwarmRoomsCommand.post(room: "-fixture", recipients: "@fixture"))\n'
                'case "rooms": print(SwarmRoomsCommand.rooms())\n'
                'case "roster": print(SwarmRoomsCommand.roster(room: "-fixture"))\n'
                'default: print(SwarmRoomsCommand.watch(room: "-fixture", count: 100))\n'
                '}\n'
            )
            executable = folder / "command"
            subprocess.run(
                ["swiftc", "-swift-version", "6", "-module-cache-path", str(folder / "modules"),
                 str(ROOT / "Sources/Heeler/SwarmRooms/SwarmRoomsCommand.swift"),
                 str(folder / "Quote.swift"), str(folder / "main.swift"), "-o", str(executable)],
                check=True,
            )
            cls.commands = {
                kind: subprocess.check_output([executable, kind], text=True).strip()
                for kind in ("watch", "post", "rooms", "roster")
            }

    def test_every_command_is_one_line(self):
        for kind, command in self.commands.items():
            with self.subTest(kind):
                self.assertNotIn("\n", command)
                self.assertNotRegex(command, r"\$!(?! )")

    def test_reads_run_under_every_login_shell_with_the_archive_turned_off(self):
        for shell in LOGIN_SHELLS:
            for kind in ("rooms", "roster"):
                with self.subTest(shell=shell, kind=kind):
                    fixture = Fixture(self.commands[kind], "idle", shell)
                    self.addCleanup(fixture.close)
                    stdout, _ = fixture.proc.communicate(input=b"", timeout=10)
                    self.assertEqual(fixture.proc.returncode, 0)
                    self.assertEqual(stdout, b"[]\n")

    def test_post_and_watch_run_under_every_login_shell(self):
        for shell in LOGIN_SHELLS:
            with self.subTest(shell=shell, kind="post"):
                fixture = Fixture(self.commands["post"], "post", shell)
                self.addCleanup(fixture.close)
                stdout, _ = fixture.proc.communicate(input=b"hello", timeout=10)
                self.assertEqual((fixture.proc.returncode, stdout), (0, b"hello"))
            with self.subTest(shell=shell, kind="watch"):
                fixture = Fixture(self.commands["watch"], "exit", shell)
                self.addCleanup(fixture.close)
                self.assertEqual(fixture.proc.wait(timeout=10), 23)

    def test_idle_watch_exits_on_stdin_eof(self):
        fixture = Fixture(self.commands["watch"], "idle")
        self.addCleanup(fixture.close)
        pid = fixture.wait_for(fixture.marker)
        fixture.proc.communicate(input=b"", timeout=5)
        self.assertTrue(gone(pid))

    def test_watch_wrapper_children_die_with_the_command(self):
        fixture = Fixture(self.commands["watch"], "wrapper")
        self.addCleanup(fixture.close)
        fixture.wait_for(fixture.marker)
        child = fixture.wait_for(fixture.child_marker)
        fixture.proc.communicate(input=b"", timeout=5)
        deadline = time.monotonic() + 3
        while not gone(child) and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertTrue(gone(child))

    def test_swarm_exit_closes_output_with_stdin_held_open(self):
        fixture = Fixture(self.commands["watch"], "exit")
        self.addCleanup(fixture.close)
        self.assertEqual(fixture.proc.wait(timeout=5), 23)
        self.assertTrue(fixture.marker.exists())

    def test_post_reads_literal_bytes_from_stdin(self):
        fixture = Fixture(self.commands["post"], "post")
        self.addCleanup(fixture.close)
        body = "quotes ' and $(echo example)\n🚲".encode()
        stdout, _ = fixture.proc.communicate(input=body, timeout=5)
        self.assertEqual(fixture.proc.returncode, 0)
        self.assertEqual(stdout, body)

    def test_a_missing_swarm_exits_127(self):
        for kind in ("rooms", "roster"):
            with self.subTest(kind):
                command = self.commands[kind].replace(" swarm ", " swarm-fixture-absent ")
                self.assertIn("swarm-fixture-absent", command)
                fixture = Fixture(command, "idle", path_has_swarm=False)
                self.addCleanup(fixture.close)
                fixture.proc.communicate(input=b"", timeout=5)
                self.assertEqual(fixture.proc.returncode, 127)

    def test_a_hung_read_is_killed_by_the_watchdog(self):
        fixture = Fixture(self.commands["rooms"], "hang")
        self.addCleanup(fixture.close)
        started = time.monotonic()
        fixture.proc.communicate(input=b"", timeout=20)
        self.assertEqual(fixture.proc.returncode, 137)
        self.assertGreaterEqual(time.monotonic() - started, 7)
        self.assertLess(time.monotonic() - started, 14)


if __name__ == "__main__":
    if not shutil.which("swiftc"):
        sys.exit("test-swarm-rooms-shell needs swiftc to compile the Swift commands")
    unittest.main()
