#!/usr/bin/env python3
"""End-to-end tests for CmuxHostLoop's cmux-next (v2) backend:
- Auto-discovery via cmux-next app control socket (`agent.acpmux`) + `cmux-tui` v12 daemon + `acpmux` JSON-RPC 2.0
- Deterministic UUIDv5 mapping matching Swift and Node byte-for-byte
- Inventory for PTY terminals (`process-info`) and native `acpmux` conversation tabs + `feed.list` dialogs
- `render-state` / `render-delta` / `read-scrollback` -> `cmux.render-grid.v1` translation
- Input, paste, keys, v2 `terminal.input.mouse` click & wheel, shared sizing, lifecycle (`home.not_closable`)
- `acpmux_read`, `acpmux_prompt`, `acpmux_cancel`, `feed_list`, `feed_reply` (including `person_required` guardrail)
"""

import json
import os
import pathlib
import re
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid


REPO = pathlib.Path(__file__).resolve().parent.parent
SCRIPT_SWIFT = REPO / "Sources/Heeler/Transport/Cmux/CmuxHostLoop+Script.swift"


def extract_program():
    text = SCRIPT_SWIFT.read_text(encoding="utf-8")
    match = re.search(r'static let program = #"""\n(.*?)\n"""#', text, re.S)
    assert match, "Could not extract CmuxHostLoop.program"
    return match.group(1)


PROGRAM = extract_program()
MODULE = {}
exec(compile(PROGRAM, str(SCRIPT_SWIFT), "exec"), MODULE)


class UnixJsonServer:
    def __init__(self, path, handler):
        self.path = path
        self.handler = handler
        self.sock = socket.socket(socket.AF_UNIX)
        if os.path.exists(path):
            os.unlink(path)
        self.sock.bind(path)
        self.sock.listen(16)
        self.sock.settimeout(0.2)
        self.stop_event = threading.Event()
        self.conns = []
        self.lock = threading.Lock()
        self.thread = threading.Thread(target=self._accept_loop, daemon=True)
        self.thread.start()

    def _accept_loop(self):
        while not self.stop_event.is_set():
            try:
                conn, _ = self.sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            with self.lock:
                self.conns.append(conn)
            threading.Thread(target=self._serve, args=(conn,), daemon=True).start()

    def _serve(self, conn):
        buf = b""
        conn.settimeout(0.2)
        try:
            while not self.stop_event.is_set():
                try:
                    chunk = conn.recv(65536)
                except socket.timeout:
                    continue
                except OSError:
                    break
                if not chunk:
                    break
                buf += chunk
                while b"\n" in buf:
                    line, buf = buf.split(b"\n", 1)
                    try:
                        frame = json.loads(line)
                    except ValueError:
                        continue
                    responses = self.handler(conn, frame)
                    if responses:
                        for resp in responses:
                            conn.sendall((json.dumps(resp) + "\n").encode("utf-8"))
        finally:
            with self.lock:
                if conn in self.conns:
                    self.conns.remove(conn)
            try:
                conn.close()
            except OSError:
                pass

    def broadcast(self, frame):
        data = (json.dumps(frame) + "\n").encode("utf-8")
        with self.lock:
            for conn in list(self.conns):
                try:
                    conn.sendall(data)
                except OSError:
                    pass

    def close(self):
        self.stop_event.set()
        try:
            self.sock.close()
        except OSError:
            pass
        with self.lock:
            for conn in list(self.conns):
                try:
                    conn.close()
                except OSError:
                    pass
        self.thread.join(timeout=2)
        if os.path.exists(self.path):
            os.unlink(self.path)


class FakeCmuxNextStack:
    def __init__(self, tmpdir):
        self.tmpdir = tmpdir
        self.daemon_path = os.path.join(tmpdir, "cmux-app.sock")
        self.app_path = os.path.join(tmpdir, "cmux.sock")
        self.acpmux_path = os.path.join(tmpdir, "acpmux.sock")
        self.tui_calls = []
        self.v2_calls = []
        self.app_calls = []
        self.acp_calls = []
        self.next_surface_num = 10
        self.refuses_subscribe = False
        self.pending_dialogs = [
            {
                "id": "dlg-q1",
                "request_id": "req-q1",
                "status": "pending",
                "source": "acpmux",
                "session_id": "acp-sess-1",
                "agent_session": "acp-sess-1",
                "title": "Pick deployment target",
                "kind": "question",
                "questions": [
                    {
                        "id": "q1",
                        "header": "Target",
                        "prompt": "Where should we deploy?",
                        "multi_select": False,
                        "allows_other": True,
                        "options": [{"id": "opt1", "label": "Staging"}, {"id": "opt2", "label": "Prod"}],
                    }
                ],
            },
            {
                "id": "dlg-p1",
                "request_id": "req-p1",
                "status": "pending",
                "source": "cmux",
                "terminal_id": "term_abc123",
                "title": "Run command",
                "kind": "permissionRequest",
                "tool": "Bash",
                "command": "git status",
                "options": [{"id": "allow", "kind": "allow", "name": "Allow"}, {"id": "deny", "kind": "deny", "name": "Deny"}],
            },
        ]
        self.acp_events = [
            {"sessionId": "acp-sess-1", "seq": 1, "at": "2026-12-27T12:00:00Z", "kind": "user_message", "msg": {"text": "Hello acpmux"}},
            {"sessionId": "acp-sess-1", "seq": 2, "at": "2026-12-27T12:00:01Z", "kind": "agent_message_chunk", "msg": {"text": "Hi from "}},
            {"sessionId": "acp-sess-1", "seq": 3, "at": "2026-12-27T12:00:02Z", "kind": "agent_message_chunk", "msg": {"text": "cmux-next!"}},
        ]
        self.daemon = UnixJsonServer(self.daemon_path, self._handle_tui)
        self.app = UnixJsonServer(self.app_path, self._handle_app)
        self.acpmux = UnixJsonServer(self.acpmux_path, self._handle_acpmux)

    def _handle_tui(self, conn, frame):
        if frame.get("protocol") == "cmux.protocol/2":
            self.v2_calls.append(frame)
            return [{"protocol": "cmux.protocol/2", "type": "response", "id": frame["id"], "ok": True, "data": {}}]
        cmd = frame.get("cmd")
        req_id = frame.get("id")
        self.tui_calls.append(frame)
        if cmd == "identify":
            return [{"id": req_id, "ok": True, "data": {
                "app": "cmux-tui", "protocol": 12, "pid": 9999,
                "session": "cmux-app", "session_id": "sess-xyz", "generation": 7,
            }}]
        if cmd == "subscribe" and self.refuses_subscribe:
            return [{"id": req_id, "ok": False, "error": {"code": "unknown_cmd", "message": "subscribe"}}]
        if cmd in ("set-client-info", "subscribe", "send", "send-key", "scroll-surface",
                   "resize-attached-view", "release-attached-view-size", "detach-attached-view",
                   "set-size-counts", "set-size-policy"):
            return [{"id": req_id, "ok": True, "data": {}}]
        if cmd == "list-workspaces":
            return [{"id": req_id, "ok": True, "data": {
                "workspace_revision": 1,
                "pane_revision": 1,
                "groups": [{"id": "grp_1", "name": "Personal", "collapsed": False, "pinned": False}],
                "workspaces": [{
                    "id": "ws_home",
                    "title": "Kevin",
                    "cwd": "/tmp/kevin",
                    "selected": True,
                    "pinned": False,
                    "group_id": "grp_1",
                    "screens": [{
                        "panes": [{
                            "tabs": [
                                {
                                    "surface": 1,
                                    "tab_resource_id": "tab_1",
                                    "terminal_id": "term_abc123",
                                    "terminal_resource_id": "termres_1",
                                    "kind": "pty",
                                    "terminal_state": "running",
                                    "dead": False,
                                    "size": {"cols": 90, "rows": 30},
                                    "cwd": "/tmp/kevin",
                                    "title": "claude",
                                    "program_status": {"state": "working"},
                                },
                                {
                                    "surface": None,
                                    "tab_resource_id": "tab_acp_1",
                                    "kind": "conversation",
                                    "dead": False,
                                    "cwd": "/tmp/kevin",
                                    "title": "ACP Chat",
                                    "conversation": {
                                        "agent_session": {
                                            "host": "local",
                                            "session": "acp-sess-1",
                                            "harness": "claude",
                                        }
                                    },
                                },
                            ]
                        }]
                    }],
                }],
            }}]
        if cmd == "list-notifications":
            return [{"id": req_id, "ok": True, "data": {"notifications": []}}]
        if cmd == "process-info":
            return [{"id": req_id, "ok": True, "data": {
                "pid": 4242, "command": "zsh", "cwd": "/tmp/kevin",
                "foreground_pid": 4343, "foreground_executable": "/usr/local/bin/claude",
                "foreground_cwd": "/tmp/kevin",
            }}]
        if cmd == "attach-surface":
            snum = frame["surface"]
            cols = frame.get("cols", 90)
            rows = frame.get("rows", 30)
            return [
                {"id": req_id, "ok": True, "data": {"lease": "lease-1"}},
                {
                    "event": "render-state",
                    "surface": snum,
                    "size": {"cols": cols, "rows": rows},
                    "cursor": {"x": 5, "y": 1, "visible": True, "style": "bar", "blink": True, "color": "#00ff88"},
                    "default_fg": "#e6edf3",
                    "default_bg": "#0d1117",
                    "scrollback_rows": 2,
                    "history_epoch": 42,
                    "rows": [
                        {"row": 0, "runs": [{"text": "Hello", "fg": "#ff8800", "bg": None, "attrs": 1, "underline": "single"}]},
                        {"row": 1, "runs": [{"text": "$ ls", "fg": None, "bg": "#112233", "attrs": 0}]},
                    ],
                },
            ]
        if cmd == "read-scrollback":
            return [{"id": req_id, "ok": True, "data": {
                "start": 0, "total": 2, "epoch": 42,
                "rows": [
                    {"row": 0, "runs": [{"text": "old line 1", "fg": None, "bg": None, "attrs": 0}]},
                    {"row": 1, "runs": [{"text": "old line 2", "fg": None, "bg": None, "attrs": 0}]},
                ],
            }}]
        if cmd == "create-terminal":
            snum = self.next_surface_num
            self.next_surface_num += 1
            ws = "ws_new" if frame.get("create_workspace") else (frame.get("workspace") or "ws_home")
            return [{"id": req_id, "ok": True, "data": {
                "surface": snum,
                "terminal_id": f"term_new_{snum}",
                "terminal_resource_id": f"termres_{snum}",
                "workspace": ws,
            }}]
        if cmd == "close-surface":
            return [{"id": req_id, "ok": True, "data": {}}]
        if cmd == "close-workspace":
            if frame.get("workspace") == "ws_home":
                return [{"id": req_id, "ok": False, "error": {"code": "home.not_closable", "message": "Home cannot close"}}]
            return [{"id": req_id, "ok": True, "data": {}}]
        return [{"id": req_id, "ok": False, "error": {"code": "unknown_cmd", "message": str(cmd)}}]

    def _handle_app(self, conn, frame):
        self.app_calls.append(frame)
        req_id = frame.get("id")
        method = frame.get("method")
        params = frame.get("params") or {}
        if method == "agent.acpmux":
            return [{"id": req_id, "ok": True, "result": {
                "socket_path": self.acpmux_path,
                "home": self.tmpdir,
                "daemon_socket_path": self.daemon_path,
            }}]
        if method == "feed.list":
            return [{"id": req_id, "ok": True, "result": {"items": list(self.pending_dialogs)}}]
        if method == "feed.question.reply":
            rid = params.get("request_id")
            self.pending_dialogs = [d for d in self.pending_dialogs if d["request_id"] != rid]
            return [{"id": req_id, "ok": True, "result": {"answered": True}}]
        if method == "feed.permission.reply":
            if params.get("mode") != "deny":
                return [{"id": req_id, "ok": False, "error": {"code": "person_required", "message": "Mac confirmation required"}}]
            rid = params.get("request_id")
            self.pending_dialogs = [d for d in self.pending_dialogs if d["request_id"] != rid]
            return [{"id": req_id, "ok": True, "result": {"denied": True}}]
        return [{"id": req_id, "ok": False, "error": {"code": "unsupported", "message": str(method)}}]

    def _handle_acpmux(self, conn, frame):
        self.acp_calls.append(frame)
        req_id = frame.get("id")
        method = frame.get("method")
        params = frame.get("params") or {}
        if method == "initialize":
            return [{"jsonrpc": "2.0", "id": req_id, "result": {"protocolVersion": 1}}]
        if method == "_acpmux/sessions":
            return [{"jsonrpc": "2.0", "id": req_id, "result": {"sessions": [{
                "sessionId": "acp-sess-1",
                "name": "acp-chat",
                "displayName": "ACP Chat",
                "harness": "claude",
                "cwd": "/tmp/kevin",
                "status": "idle",
                "state": "idle",
                "lastSeq": len(self.acp_events),
            }]}}]
        if method == "_acpmux/attach":
            after = params.get("afterSeq") or 0
            events = [e for e in self.acp_events if e["seq"] > after]
            return [{"jsonrpc": "2.0", "id": req_id, "result": {
                "events": events,
                "lastSeq": self.acp_events[-1]["seq"],
            }}]
        if method == "session/prompt":
            text = params["prompt"][0]["text"]
            next_seq = self.acp_events[-1]["seq"] + 1
            self.acp_events.append({"sessionId": params["sessionId"], "seq": next_seq, "kind": "user_message", "msg": {"text": text}})
            return [{"jsonrpc": "2.0", "id": req_id, "result": {"accepted": True}}]
        if method == "session/cancel":
            return [{"jsonrpc": "2.0", "id": req_id, "result": {"cancelled": True}}]
        return [{"jsonrpc": "2.0", "id": req_id, "error": {"code": -32601, "message": "Method not found"}}]

    def close(self):
        self.daemon.close()
        self.app.close()
        self.acpmux.close()


class CmuxNextHostLoopTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="cmux-next-test-")
        self.stack = FakeCmuxNextStack(self.tmp.name)
        self.state_dir = os.path.join(self.tmp.name, "state")
        os.makedirs(self.state_dir, exist_ok=True)

    def tearDown(self):
        self.stack.close()
        self.tmp.cleanup()

    def _spawn_loop(self, **timing):
        env = os.environ.copy()
        env.pop("CMUX_SOCKET_PATH", None)
        env["CMUX_NEXT_SOCKET_PATH"] = self.stack.app_path
        env["CMUX_TUI_SOCKET"] = ""
        env["CMUX_MUX_SOCKET"] = ""
        body = PROGRAM.split('if __name__ == "__main__":', 1)[0]
        timing = dict({"list": 0.25, "poll": 0.05}, **timing)
        runner = (
            body
            + "\n"
            + f"sys.exit(main(['loop', 'test-next'], state_dir={self.state_dir!r}, timing={timing!r}))\n"
        )
        proc = subprocess.Popen(
            [sys.executable, "-u", "-c", runner],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
        )
        return proc

    def _read_until(self, proc, predicate, timeout=5.0):
        deadline = time.monotonic() + timeout
        seen = []
        import select as _select
        while time.monotonic() < deadline:
            r, _, _ = _select.select([proc.stdout], [], [], max(0.05, deadline - time.monotonic()))
            if not r:
                continue
            line = proc.stdout.readline()
            if not line:
                break
            ev = json.loads(line.decode("utf-8"))
            seen.append(ev)
            if predicate(ev):
                return ev, seen
        stderr = proc.stderr.read().decode("utf-8", "replace") if proc.poll() is not None else ""
        raise AssertionError(f"Timed out waiting for event. Seen={seen[-5:]} stderr={stderr}")

    def _send(self, proc, cmd_obj):
        proc.stdin.write((json.dumps(cmd_obj) + "\n").encode("utf-8"))
        proc.stdin.flush()

    def test_uuidv5_cross_language_vector(self):
        expected = str(uuid.uuid5(uuid.NAMESPACE_DNS, "cmux-next:term:term_abc123")).upper()
        self.assertEqual(MODULE["cmux_next_uuid"]("term", "term_abc123"), expected)
        direct = "11111111-2222-3333-4444-555555555555"
        self.assertEqual(MODULE["cmux_next_uuid"]("term", direct.lower()), direct)

    def test_ttys_by_environment_recognizes_cmux_tui_terminal_id(self):
        expected = MODULE["cmux_next_uuid"]("term", "term_abc123")
        table = "100 1 ttys009 zsh CMUX_TUI_TERMINAL_ID=term_abc123 PATH=/usr/bin\n"
        found = MODULE["ttys_by_environment"](table)
        self.assertEqual(found.get(expected), "ttys009")

    def test_idle_listing_slows_only_while_cmux_next_sends_events(self):
        for refused in (False, True):
            with self.subTest(refused=refused):
                self.stack.refuses_subscribe = refused
                proc = self._spawn_loop(list=0.1, idle_after=0.2, idle_list=3.0)
                try:
                    self._read_until(proc, lambda e: e.get("t") == "inventory")
                    time.sleep(1.0)
                    before = self._listings()
                    time.sleep(1.5)
                    listed = self._listings() - before
                finally:
                    proc.stdin.close()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()
                        proc.wait()
                    proc.stdout.close()
                    proc.stderr.close()
                if refused:
                    self.assertGreaterEqual(listed, 4)
                else:
                    self.assertLessEqual(listed, 1)

    def _listings(self):
        return sum(call.get("cmd") == "list-workspaces" for call in self.stack.tui_calls)

    def test_full_end_to_end_cmux_next_flow(self):
        proc = self._spawn_loop()
        try:
            connected, _ = self._read_until(proc, lambda e: e.get("t") == "connected")
            gen = connected["gen"]
            self.assertEqual(connected["socket"], self.stack.daemon_path)

            inv, _ = self._read_until(proc, lambda e: e.get("t") == "inventory")
            self.assertEqual(len(inv["workspaces"]), 1)
            ws = inv["workspaces"][0]
            self.assertEqual(ws["id"], MODULE["cmux_next_uuid"]("ws", "ws_home"))
            terminals = {t["surface_kind"]: t for t in ws["terminals"]}
            self.assertIn("pty", terminals)
            self.assertIn("acpmux", terminals)

            pty = terminals["pty"]
            self.assertEqual(pty["id"], MODULE["cmux_next_uuid"]("term", "term_abc123"))
            self.assertEqual(pty["foreground_pid"], 4343)
            self.assertEqual(pty["foreground_executable"], "/usr/local/bin/claude")
            self.assertEqual(pty["pending_dialog"]["request_id"], "req-p1")
            self.assertEqual(pty["agent_state"], "blocked")

            acp = terminals["acpmux"]
            self.assertEqual(acp["id"], MODULE["cmux_next_uuid"]("acpmux", "acp-sess-1"))
            self.assertEqual(acp["acpmux_session_id"], "acp-sess-1")
            self.assertEqual(acp["acpmux_harness"], "claude")
            self.assertEqual(acp["pending_dialog"]["request_id"], "req-q1")

            # Attach PTY -> immediate render-state translated to cmux.render-grid.v1 + backfill scrollback
            deadline = time.clock_gettime(time.CLOCK_MONOTONIC) + 10.0
            self._send(proc, {"id": 1, "gen": gen, "cmd": "attach", "surface_id": pty["id"], "deadline": deadline})
            att_res, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 1)
            self.assertTrue(att_res["ok"])
            att_id = att_res["attachment"]

            grid_ev, _ = self._read_until(proc, lambda e: e.get("t") == "grid" and e.get("surface_id") == pty["id"])
            grid = grid_ev["grid"]
            self.assertEqual(grid["format"], "cmux.render-grid.v1")
            self.assertEqual(grid["columns"], 90)
            self.assertEqual(grid["rows"], 30)
            self.assertEqual(grid["terminal_foreground"], "#e6edf3")
            self.assertEqual(grid["terminal_background"], "#0d1117")
            self.assertEqual(grid["cursor"]["row"], 1)
            self.assertEqual(grid["cursor"]["column"], 5)
            self.assertEqual(grid["cursor"]["style"], "bar")
            self.assertTrue(any(sp["text"] == "Hello" for sp in grid["row_spans"]))
            self.assertTrue(any(s.get("bold") is True and s.get("underline") is True for s in grid["styles"]))

            # Wait for scrollback backfill frame
            sb_ev, _ = self._read_until(
                proc,
                lambda e: e.get("t") == "grid" and e.get("surface_id") == pty["id"] and e["grid"].get("scrollback_rows", 0) == 2,
            )
            self.assertTrue(any(sp["text"] == "old line 1" for sp in sb_ev["grid"]["scrollback_spans"]))

            # Input, paste, key, click (v2), scroll (v2)
            self._send(proc, {"id": 2, "gen": gen, "cmd": "input", "surface_id": pty["id"], "attachment": att_id, "text": "echo hi", "paste": True, "deadline": deadline})
            r2, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 2)
            self.assertTrue(r2["ok"])
            self.assertTrue(any(c.get("cmd") == "send" and c.get("paste") is True and c.get("text") == "echo hi" for c in self.stack.tui_calls))

            self._send(proc, {"id": 3, "gen": gen, "cmd": "key", "surface_id": pty["id"], "attachment": att_id, "key": "shift-tab", "deadline": deadline})
            r3, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 3)
            self.assertTrue(r3["ok"])
            self.assertTrue(any(c.get("cmd") == "send-key" and c.get("keys") == ["shift+tab"] for c in self.stack.tui_calls))

            self._send(proc, {"id": 4, "gen": gen, "cmd": "click", "surface_id": pty["id"], "attachment": att_id, "column": 4, "row": 2, "deadline": deadline})
            r4, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 4)
            self.assertTrue(r4["ok"])
            mouse_kinds = [c["params"]["kind"] for c in self.stack.v2_calls if c.get("operation") == "terminal.input.mouse"]
            self.assertEqual(mouse_kinds[-2:], ["down", "up"])

            self._send(proc, {"id": 5, "gen": gen, "cmd": "scroll", "surface_id": pty["id"], "attachment": att_id, "lines": 3, "column": 4, "row": 2, "deadline": deadline})
            r5, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 5)
            self.assertTrue(r5["ok"])
            wheel_call = [c for c in self.stack.v2_calls if c.get("operation") == "terminal.input.mouse" and c["params"]["kind"] == "wheel"][-1]
            self.assertEqual(wheel_call["params"]["delta_rows"], -3)

            # acpmux_read + acpmux_prompt + acpmux_cancel
            self._send(proc, {"id": 6, "gen": gen, "cmd": "acpmux_read", "session_id": "acp-sess-1", "deadline": deadline})
            r6, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 6)
            self.assertTrue(r6["ok"])
            self.assertEqual(len(r6["acpmux_data"]["events"]), 3)

            self._send(proc, {"id": 7, "gen": gen, "cmd": "acpmux_prompt", "session_id": "acp-sess-1", "text": "Ship it!", "deadline": deadline})
            r7, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 7)
            self.assertTrue(r7["ok"])

            self._send(proc, {"id": 8, "gen": gen, "cmd": "acpmux_read", "session_id": "acp-sess-1", "after_seq": 3, "deadline": deadline})
            r8, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 8)
            self.assertTrue(r8["ok"])
            self.assertEqual(len(r8["acpmux_data"]["events"]), 1)
            self.assertEqual(r8["acpmux_data"]["events"][0]["msg"]["text"], "Ship it!")

            self._send(proc, {"id": 9, "gen": gen, "cmd": "acpmux_cancel", "session_id": "acp-sess-1", "deadline": deadline})
            r9, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 9)
            self.assertTrue(r9["ok"])

            # feed_reply: question succeeds; permission allow is refused with person_required; permission deny succeeds
            self._send(proc, {"id": 10, "gen": gen, "cmd": "feed_reply", "request_id": "req-q1", "kind": "question", "selections": ["Staging"], "deadline": deadline})
            r10, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 10)
            self.assertTrue(r10["ok"])

            self._send(proc, {"id": 11, "gen": gen, "cmd": "feed_reply", "request_id": "req-p1", "kind": "permission", "mode": "allow", "deadline": deadline})
            r11, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 11)
            self.assertFalse(r11["ok"])
            self.assertEqual(r11["error"]["code"], "person_required")

            self._send(proc, {"id": 12, "gen": gen, "cmd": "feed_reply", "request_id": "req-p1", "kind": "permission", "mode": "deny", "deadline": deadline})
            r12, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 12)
            self.assertTrue(r12["ok"])

            # Closing Home workspace returns clean invalid_state error
            self._send(proc, {"id": 13, "gen": gen, "cmd": "close", "workspace_id": ws["id"], "deadline": deadline})
            r13, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 13)
            self.assertFalse(r13["ok"])
            self.assertEqual(r13["error"]["code"], "invalid_state")

            # Create terminal
            self._send(proc, {"id": 14, "gen": gen, "cmd": "create_terminal", "workspace_id": ws["id"], "cwd": "/tmp/kevin", "deadline": deadline})
            r14, _ = self._read_until(proc, lambda e: e.get("t") == "result" and e.get("id") == 14)
            self.assertTrue(r14["ok"])
            self.assertEqual(r14["surface_id"], MODULE["cmux_next_uuid"]("term", "term_new_10"))
        finally:
            try:
                proc.stdin.close()
            except OSError:
                pass
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()


if __name__ == "__main__":
    unittest.main()
