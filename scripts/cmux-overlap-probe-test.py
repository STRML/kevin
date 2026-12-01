#!/usr/bin/env python3
"""Check scripts/cmux-overlap-probe.py against the loop test's fake cmux.

The probe disconnects viewers and kills processes on a real cmux when someone runs it, so what is
checked here is that it refuses any socket but a DEV one, touches only its own workspace, always
closes it, and says FAIL when cmux behaves otherwise. The loops it starts are the committed
program, connected to the fake over inherited sockets. Uses only Python's standard library.
"""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import socket
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
MINE_WORKSPACE = "EEEEEEEE-EEEE-4EEE-8EEE-EEEEEEEEEEEE"
MINE = "55555555-5555-4555-8555-555555555555"
DEV = "/nowhere/cmux-debug-test.sock"


def load(name, file):
    spec = importlib.util.spec_from_file_location(name, ROOT / "scripts" / file)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


loop_test = load("loop_test", "cmux-host-loop-test.py")

BOOTSTRAP = r"""
import json, socket, sys
path, descriptors, argv = sys.argv[1], json.loads(sys.argv[2]), sys.argv[3:]
namespace = {"__name__": "cmux_host_loop"}
with open(path, encoding="utf-8") as handle:
    exec(compile(handle.read(), "cmux_host_loop", "exec"), namespace)

def connect():
    if not descriptors:
        raise FileNotFoundError(2, "No such file or directory")
    return socket.socket(fileno=descriptors.pop(0)), "/fake/cmux-debug.sock"

sys.exit(namespace["main"](argv, connect=connect))
"""


class ProbeCmux(loop_test.FakeCmux):
    def __init__(self, unsized_can_be_disconnected=False):
        super().__init__()
        self.created_title = None
        self.unsized_can_be_disconnected = unsized_can_be_disconnected

    def _workspace_create(self, params):
        self.created_title = params["title"]
        self.screens[MINE] = "$ "
        entry = loop_test.workspace(MINE_WORKSPACE, [loop_test.terminal(MINE, "probe")])
        entry["title"] = params["title"]
        self.workspaces.append(entry)
        return loop_test.ok({"workspace_id": MINE_WORKSPACE, "surface_id": MINE})

    def _terminal_participant_disconnect(self, params):
        client = params["participant_id"].split(":", 1)[1]
        surface = params["surface_id"]
        if client not in self.viewports.get(surface, {}):
            if not self.unsized_can_be_disconnected:
                return loop_test.error("not_found", "Participant not found")
            self.revoked.add((surface, client))
        else:
            self.disconnect_on_mac(surface, client)
        return loop_test.ok({"size_state": {"participants": [{"display_name": "Someone's Mac"}]}})


class OverlapProbeTests(unittest.TestCase):
    def run_probe(self, fake, socket_path=DEV):
        self.addCleanup(fake.discard)
        homes, inherited, connected = [], [], []

        def pair():
            ours, theirs = socket.socketpair()
            fake.serve(ours)
            self.addCleanup(theirs.close)
            return theirs

        def connect(path):
            connected.append(path)
            return pair(), path

        def launch(program, client, environment):
            homes.append(environment["HOME"])
            self.assertEqual(environment["CMUX_SOCKET_PATH"], DEV)
            theirs = [pair() for _ in range(6)]
            inherited.extend(theirs)
            descriptors = [each.fileno() for each in theirs]
            return (
                [sys.executable, "-I", "-u", "-c", BOOTSTRAP, program, json.dumps(descriptors), "loop", client],
                {"pass_fds": descriptors})

        probe = load("overlap", "cmux-overlap-probe.py")
        output = io.StringIO()
        with contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            status = probe.main(["--socket", socket_path], connect=connect, launch=launch)
        return status, output.getvalue(), homes, connected

    def test_passes_every_check_in_its_own_workspace_and_closes_it(self):
        fake = ProbeCmux()
        status, output, homes, _ = self.run_probe(fake)
        self.assertEqual(status, 0, output)
        for check in ("1", "2", "3a", "3b-stops", "3b-refused", "3b-reopen", "3b-no-re-revoke", "4", "5"):
            self.assertIn("PASS %s " % check, output)
        self.assertNotIn("FAIL", output)
        touched = {
            value for method, params in fake.calls for key, value in params.items()
            if key in ("surface_id", "workspace_id")}
        self.assertEqual(touched, {MINE, MINE_WORKSPACE})
        self.assertTrue(fake.created_title.startswith("heeler-spike-"))
        self.assertEqual([m for m, _ in fake.calls if m == "workspace.close"], ["workspace.close"])
        self.assertNotIn("Someone", output)
        real_home = os.path.expanduser("~")
        self.assertTrue(homes and all(home != real_home for home in homes), homes)

    def test_refuses_any_socket_that_is_not_a_dev_one(self):
        with tempfile.TemporaryDirectory() as directory:
            everyday = Path(directory) / "cmux.sock"
            everyday.write_text("")
            disguised = Path(directory) / "cmux-debug-link.sock"
            disguised.symlink_to(everyday)
            for path in ("/Users/x/.local/state/cmux/cmux.sock", str(disguised), directory + "/cmux-debug/cmux.sock"):
                fake = ProbeCmux()
                status, output, homes, connected = self.run_probe(fake, path)
                self.assertEqual((status, connected, homes, fake.calls), (2, [], [], []), (path, output))

    def test_says_fail_when_cmux_behaves_otherwise_and_still_closes_the_workspace(self):
        fake = ProbeCmux(unsized_can_be_disconnected=True)
        status, output, _, _ = self.run_probe(fake)
        self.assertEqual(status, 1, output)
        self.assertIn("FAIL 2 ", output)
        self.assertIn("PASS 4 ", output)
        self.assertEqual(fake.calls[-1][0], "workspace.close")

    def test_goes_on_and_closes_the_workspace_over_a_new_connection_when_one_is_lost(self):
        fake = ProbeCmux()
        fake.cut = {"terminal.participant.disconnect"}
        status, output, _, connected = self.run_probe(fake)
        self.assertEqual(status, 1, output)
        self.assertIn("FAIL 1 ", output)
        self.assertIn("PASS 4 ", output)
        self.assertEqual(fake.calls[-1][0], "workspace.close")
        self.assertGreater(len(connected), 1)

    def test_closes_the_workspace_when_a_request_it_needs_is_unknown(self):
        fake = ProbeCmux()
        fake.errors["terminal.participant.disconnect"] = ("method_not_found", "Unknown method")
        status, output, _, _ = self.run_probe(fake)
        self.assertEqual(status, 1, output)
        self.assertIn("FAIL 1 ", output)
        self.assertEqual(fake.calls[-1][0], "workspace.close")


if __name__ == "__main__":
    unittest.main()
