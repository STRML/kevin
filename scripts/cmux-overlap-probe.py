#!/usr/bin/env python3
"""Measure a cmux DEV app against the host loop: disconnect, two loops at once, kill, teardown.

    /usr/bin/python3 scripts/cmux-overlap-probe.py --socket /tmp/cmux-debug-<tag>.sock

Run it in the repository, on the Mac, from a process the DEV app admits. It takes about a minute.
The DEV window must be larger than 50x20.

What it does:

- refuses a socket whose file name, or whose link target's, does not start with `cmux-debug`
- runs the host loop as committed at a77a91b16 (read with `git show`) as subprocesses whose HOME
  is a temporary directory, so their state never touches yours
- creates one unfocused workspace named heeler-spike-overlap-*, sizes and disconnects viewers of
  its own on that pane only, and closes the workspace

The loops list every workspace and read which terminal each process is on, as they do for the app.
They change nothing there. The Mac-side disconnect is `terminal.participant.disconnect`, the
request the live suite makes. Each check prints PASS or FAIL after the replies it rests on, with
people's and devices' names removed. Uses only Python's standard library.
"""

from __future__ import annotations

import json
import os
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LOOP_COMMIT = "a77a91b1641d49c66b899b22171529be8341cc86"
PROGRAM = "Sources/Heeler/Transport/Cmux/CmuxHostLoop+Script.swift"
SOCKET_PREFIX = "cmux-debug"
PREFIX = "heeler-spike-overlap-"
PHONE = (50, 20)
# A loop checks whether it was replaced before each poll, 15 a second, and then gives its sizes
# back. cmux alone drops a size about 9 s after its last renewal (read in source), so a pane back
# within 5 s was given back by a process of ours.
STOP_LIMIT = 1.5
BACK_LIMIT = 5.0
WAIT = 12.0
NAMES = (
    "name", "email", "device_name", "deviceName", "device_id", "deviceID", "display_name", "displayName", "user_id",
    "userID",
)


def committed_program() -> str:
    shown = subprocess.run(
        ["git", "-C", str(ROOT), "show", "%s:%s" % (LOOP_COMMIT, PROGRAM)], capture_output=True, check=True)
    text = shown.stdout.decode("utf-8")
    start = text.index('#"""\n') + len('#"""\n')
    return text[start:text.index('\n"""#', start)] + "\n"


def dev_socket(path):
    """The socket's real path, or None unless both its names say it is a DEV app's."""
    real = os.path.realpath(path)
    if all(os.path.basename(each).startswith(SOCKET_PREFIX) for each in (path, real)):
        return real
    return None


def redacted(value):
    if isinstance(value, dict):
        return {
            key: "(removed)" if key in NAMES else redacted(item)
            for key, item in value.items() if key != "render_grid"}
    if isinstance(value, list):
        return [redacted(item) for item in value]
    return value


def host_now():
    return time.clock_gettime(time.CLOCK_MONOTONIC)


def require(condition, what):
    if not condition:
        raise RuntimeError(what)


def eventually(predicate, timeout=WAIT):
    """The seconds it took for `predicate` to hold, or None if it did not in time."""
    started = time.monotonic()
    while True:
        if predicate():
            return time.monotonic() - started
        if time.monotonic() - started > timeout:
            return None
        time.sleep(0.05)


class Loop:
    """One host loop, pinged as the app pings it."""

    def __init__(self, probe, label, **popen):
        argv, extra = probe.launch(probe.program, probe.client, probe.environment)
        self.label = label
        self.client = probe.client
        self.errors = Path(probe.environment["HOME"], "%s-%s.stderr" % (label, uuid.uuid4().hex[:6]))
        with open(self.errors, "wb") as errors:
            self.process = subprocess.Popen(
                argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=errors,
                env=probe.environment, **dict(popen, **extra))
        probe.loops.append(self)
        self.events: list = []
        self.lock = threading.Lock()
        self.closing = threading.Event()
        self.count = 0
        self.generation = None
        self.threads = [threading.Thread(target=target, daemon=True) for target in (self._read, self._ping)]
        for thread in self.threads:
            thread.start()
        connected = self.wait(lambda event: event["t"] in ("connected", "unavailable"))
        require(connected["t"] == "connected", "%s could not reach cmux: %s" % (label, connected))
        self.generation = connected["gen"]

    def _read(self):
        for line in self.process.stdout:
            self.events.append(json.loads(line))

    def _ping(self):
        while not self.closing.wait(2.0):
            try:
                self.write({"cmd": "ping"})
            except (OSError, ValueError):
                return

    def write(self, command):
        with self.lock:
            self.process.stdin.write(json.dumps(command).encode() + b"\n")
            self.process.stdin.flush()

    def wait(self, matches):
        found: list = []

        def look():
            found.extend(event for event in list(self.events) if matches(event))
            return bool(found)

        require(eventually(look) is not None, "%s did not answer: %s" % (self.label, self.events[-3:]))
        return found[0]

    def command(self, cmd, surface, **fields):
        self.count += 1
        number = self.count
        self.write(dict(
            fields, id=number, gen=self.generation, cmd=cmd, surface_id=surface, deadline=host_now() + 8))
        result = self.wait(lambda event: event["t"] == "result" and event["id"] == number)
        print("    %s %s%s -> %s" % (
            self.label, cmd, " reopen" if fields.get("reopen") else "", json.dumps(result)))
        return result

    def trouble(self):
        """What a loop said last, for a check that did not finish."""
        tail = self.errors.read_text(encoding="utf-8", errors="replace")[-2000:]
        print("    %s exit %s, last events %s" % (self.label, self.process.poll(), json.dumps(self.events[-3:])))
        if tail:
            print("    %s stderr: %s" % (self.label, tail))

    def stop(self):
        self.closing.set()
        if self.process.poll() is None:
            self.process.send_signal(signal.SIGCONT)
            try:
                self.process.stdin.close()
                self.process.wait(timeout=5)
            except (OSError, subprocess.TimeoutExpired):
                self.process.kill()
                self.process.wait()
        for thread in self.threads:
            thread.join(timeout=3)
        for stream in (self.process.stdin, self.process.stdout):
            try:
                stream.close()
            except OSError:
                pass


class Probe:
    def __init__(self, host, dial, program, environment, launch):
        self.host = host
        self.dial = dial
        self.cmux = None
        self.reconnect()
        self.program = program
        self.environment = environment
        self.launch = launch
        self.client = "heeler-spike-" + uuid.uuid4().hex[:8]
        self.surface = None
        self.desktop = None
        self.loops: list = []
        # The viewers the probe sized itself, which no loop will give back.
        self.named: list = []
        self.failed: list = []

    def reconnect(self):
        if self.cmux is not None:
            self.cmux.close()
        self.cmux = self.host["Cmux"](self.dial(), 10.0)

    def verdict(self, check, passed, what):
        print("%s %s %s" % ("PASS" if passed else "FAIL", check, what))
        if not passed:
            self.failed.append(check)

    def ask(self, step, method, **params):
        """One request about the probe's own pane, printed with its reply."""
        try:
            reply = {"ok": True, "result": self.cmux.call(method, dict(params, surface_id=self.surface))}
        except self.host["Failure"] as error:
            reply = {"ok": False, "error": {"code": error.code, "message": error.message}}
        print("    %s: %s %s -> %s" % (step, method, json.dumps(params), json.dumps(redacted(reply))))
        return reply

    def replay(self):
        return self.cmux.call("mobile.terminal.replay", {"surface_id": self.surface})

    def size(self):
        grid = self.replay().get("render_grid") or {}
        return grid.get("columns"), grid.get("rows")

    def listed(self, participant):
        participants = (self.replay().get("size_state") or {}).get("participants") or []
        return any(each.get("id") == "mobile:" + participant for each in participants)

    def desktop_again(self):
        return eventually(lambda: self.size() == self.desktop, WAIT)

    def disconnect_on_the_mac(self, step, participant):
        return self.ask(step, "terminal.participant.disconnect", participant_id="mobile:" + participant)

    def give_back_own(self):
        while self.named:
            try:
                self.host["restore"](self.cmux.call, self.surface, self.named.pop())
            except self.host["Failure"]:
                pass  # Disconnected, or already gone.

    def sized_loop(self, label, **popen):
        require(self.desktop_again() is not None, "the pane was still sized before " + label)
        loop = Loop(self, label, **popen)
        eventually(lambda: any(e["t"] == "inventory" for e in list(loop.events)))
        attached = loop.command("attach", self.surface, reopen=True)
        require(attached["ok"], "attach failed")
        identifier = attached["attachment"]
        viewport = loop.command(
            "viewport", self.surface, attachment=identifier, columns=PHONE[0], rows=PHONE[1])
        require(viewport["ok"], "viewport failed")
        participant = "kevin-%s-%s" % (self.client, identifier)
        require(
            eventually(lambda: self.size() == PHONE and self.listed(participant)) is not None,
            "the pane never took the size of %s: %s" % (label, self.size()))
        return loop, participant

    def bare_viewport_of_a_disconnected_viewer(self):
        participant = "%s-sized-%s" % (self.client, uuid.uuid4().hex)
        self.named.append(participant)
        # cmux may refuse the first report while the pane resizes, having taken it.
        self.ask("size it", "mobile.terminal.replay", client_id=participant,
                 viewport_columns=PHONE[0], viewport_rows=PHONE[1])
        require(eventually(lambda: self.listed(participant), 3.0) is not None, "cmux never listed the viewer")
        cut = self.disconnect_on_the_mac("disconnect it", participant)
        asked = self.ask("bare viewport", "mobile.terminal.viewport", client_id=participant)
        self.verdict(
            "1", cut["ok"] and asked.get("error", {}).get("code") == "detached",
            "a disconnected viewer that had sized is answered `detached`")

    def bare_viewport_of_an_unsized_viewer(self):
        participant = "%s-unsized-%s" % (self.client, uuid.uuid4().hex)
        before = self.ask("bare viewport first", "mobile.terminal.viewport", client_id=participant)
        cut = self.disconnect_on_the_mac("disconnect it", participant)
        after = self.ask("bare viewport", "mobile.terminal.viewport", client_id=participant)
        self.verdict(
            "2", before["ok"] and not cut["ok"] and after["ok"],
            "a viewer that never sized cannot be disconnected, and is answered ok")

    def a_second_loop_retires_the_first(self):
        first, _ = self.sized_loop("exec1")
        started = time.monotonic()
        second = Loop(self, "exec2")
        left = eventually(lambda: first.process.poll() is not None)
        stopped = None if left is None else time.monotonic() - started
        back = self.desktop_again()
        print("    exec1 exit %s; pane %s after a further %s s" % (
            first.process.poll(), self.size(), back and round(back, 2)))
        self.verdict(
            "3a", stopped is not None and stopped <= STOP_LIMIT and back is not None and back <= BACK_LIMIT,
            "exec1 had left %s s after exec2 was started (limit %s s, Python's start included) and the "
            "pane came back" % (stopped and round(stopped, 2), STOP_LIMIT))
        second.stop()

    def a_disconnect_while_the_first_loop_has_not_noticed(self):
        first, participant = self.sized_loop("exec1")
        # Stopped, it has not read that it was replaced, and cmux still lists its size.
        first.process.send_signal(signal.SIGSTOP)
        second = Loop(self, "exec2")
        require(self.listed(participant), "cmux dropped exec1's size before the disconnect")
        require(self.disconnect_on_the_mac("disconnect exec1", participant)["ok"], "the disconnect was refused")
        eventually(lambda: any(e["t"] == "inventory" for e in list(second.events)))
        refused = second.command("attach", self.surface)
        reopened = second.command("attach", self.surface, reopen=True)
        first.process.send_signal(signal.SIGCONT)
        stopped = eventually(lambda: first.process.poll() is not None)
        print("    exec1 events after resume: %s" % json.dumps(
            [e for e in first.events if e["t"] in ("detached", "viewport")]))
        self.verdict(
            "3b-stops", stopped is not None and stopped <= STOP_LIMIT,
            "the resumed exec1 leaves within %s s (took %s s)" % (STOP_LIMIT, stopped and round(stopped, 2)))
        self.verdict(
            "3b-refused", refused.get("error", {}).get("code") == "revoked",
            "exec2 refuses an attach without reopen")
        self.verdict("3b-reopen", reopened["ok"], "exec2 attaches with reopen")
        again = second.command("attach", self.surface)
        notes = sorted(
            path.name for path in Path(self.environment["HOME"], ".cache", "kevin-cmux").glob("revoked-*"))
        print("    revocation files after exec1 left: %s" % notes)
        self.verdict(
            "3b-no-re-revoke", again["ok"] and not notes, "exec1 did not revoke what the user had reopened")
        second.stop()

    def a_killed_loop_gives_the_pane_back(self):
        loop, _ = self.sized_loop("exec-kill")
        loop.process.kill()
        back = self.desktop_again()
        print("    pane %s" % (self.size(),))
        self.verdict(
            "4", back is not None and back <= BACK_LIMIT,
            "after kill -9 the pane is back (took %s s)" % (back and round(back, 2)))

    def the_watcher_survives_its_group(self):
        loop, _ = self.sized_loop("exec-group", start_new_session=True)
        os.killpg(loop.process.pid, signal.SIGKILL)
        back = self.desktop_again()
        print("    pane %s" % (self.size(),))
        self.verdict(
            "5", back is not None and back <= BACK_LIMIT,
            "after its whole process group is killed the pane is back (took %s s). This is only a local "
            "stand-in for sshd ending a session" % (back and round(back, 2)))

    def settled_size(self):
        """A new pane's size, once two readings a second apart agree."""
        readings = [(None, None)]

        def steady():
            time.sleep(1.0)
            readings.append(self.size())
            return readings[-1][0] is not None and readings[-1] == readings[-2]

        require(eventually(steady) is not None, "the new pane never settled: %s" % (readings[-3:],))
        return readings[-1]

    def run(self):
        self.desktop = self.settled_size()
        print("Desktop size %s, phone size %s, client %s" % (self.desktop, PHONE, self.client))
        require(
            self.desktop[0] > PHONE[0] and self.desktop[1] > PHONE[1], "the DEV window must be larger than 50x20")
        checks = [
            ("1", self.bare_viewport_of_a_disconnected_viewer),
            ("2", self.bare_viewport_of_an_unsized_viewer),
            ("3a", self.a_second_loop_retires_the_first),
            ("3b", self.a_disconnect_while_the_first_loop_has_not_noticed),
            ("4", self.a_killed_loop_gives_the_pane_back),
            ("5", self.the_watcher_survives_its_group),
        ]
        failures = (
            RuntimeError, OSError, self.host["Failure"], self.host["Lost"], self.host["Unavailable"])
        for name, check in checks:
            print("\nCheck %s" % name)
            try:
                self.give_back_own()
                check()
            except failures as error:
                self.verdict(name, False, "did not finish: %s" % error)
                for loop in self.loops:
                    loop.trouble()
                if isinstance(error, (OSError, self.host["Lost"], self.host["Unavailable"])):
                    self.reconnect()
            finally:
                for loop in self.loops:
                    loop.stop()
                self.loops.clear()


def owned(cmux, workspace, surface) -> bool:
    for entry in cmux.call("mobile.workspace.list", {}).get("workspaces") or []:
        if entry.get("id") == workspace:
            return str(entry.get("title", "")).startswith(PREFIX) and any(
                terminal.get("id") == surface for terminal in entry.get("terminals") or [])
    return False


def real_launch(program, client, environment):
    return ["/usr/bin/python3", "-I", program, "loop", client], {}


def close_workspace(probe, workspace):
    """Closes it, over a new connection if the one in use has failed."""
    for attempt in (1, 2):
        try:
            if attempt == 2:
                probe.reconnect()
            probe.cmux.call("workspace.close", {"workspace_id": workspace, "force": True})
        except (OSError, probe.host["Failure"], probe.host["Lost"], probe.host["Unavailable"]) as error:
            print("Closing the workspace failed: %s" % error, file=sys.stderr)
        else:
            print("\nClosed workspace %s." % workspace)
            return
    print("\nCLOSE WORKSPACE %s BY HAND." % workspace)
    probe.failed.append("close")


def interrupted(number, frame):
    raise KeyboardInterrupt


def main(argv, connect=None, launch=None) -> int:
    if len(argv) != 2 or argv[0] != "--socket":
        print(__doc__, file=sys.stderr)
        return 2
    path = dev_socket(argv[1])
    if path is None:
        print("Refused: only a socket named %s* is a DEV app's." % SOCKET_PREFIX, file=sys.stderr)
        return 2
    source = committed_program()
    host: dict = {"__name__": "cmux_host_loop"}
    exec(compile(source, "cmux_host_loop", "exec"), host)
    with tempfile.TemporaryDirectory(prefix=PREFIX) as home:
        program = Path(home) / "loop.py"
        program.write_text(source, encoding="utf-8")
        environment = {"HOME": home, "CMUX_SOCKET_PATH": path, "PATH": "/usr/bin:/bin"}
        if connect is None:
            os.environ["CMUX_SOCKET_PATH"] = path

        def dial():
            return (host["connect_socket"]() if connect is None else connect(path))[0]

        probe = Probe(host, dial, str(program), environment, launch or real_launch)
        cmux = probe.cmux
        print("Loop %s, socket %s, state under %s" % (LOOP_COMMIT[:9], path, home))
        created = cmux.call("workspace.create", {
            "title": PREFIX + uuid.uuid4().hex[:6], "cwd": home, "focus": False, "eager_load_terminal": True})
        workspace, surface = created["workspace_id"], created["surface_id"]
        if not owned(cmux, workspace, surface):
            print(
                "Workspace %s does not list as the one just created. Nothing sized, nothing closed." % workspace,
                file=sys.stderr)
            return 1
        probe.surface = surface
        try:
            probe.run()
        except (RuntimeError, OSError, host["Failure"], host["Lost"], host["Unavailable"]) as error:
            probe.verdict("setup", False, str(error))
        finally:
            for loop in probe.loops:
                loop.stop()
            close_workspace(probe, workspace)
            probe.cmux.close()
        print("%d failed: %s" % (len(probe.failed), ", ".join(probe.failed) or "none"))
        return 1 if probe.failed else 0


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    sys.exit(main(sys.argv[1:]))
