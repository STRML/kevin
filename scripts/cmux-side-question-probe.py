"""Capture a synthetic Claude child question in a fresh heeler-spike workspace on the tagged DEV app.

Use --team for a teammate, --direct for the main-thread control, --heads-up for an AbovePrompt offer, or neither for a subagent.
The printed private temp directory holds the grid, the synthetic Claude home and the mock call trace.
"""
import argparse
import contextlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import shlex
import socket
import tempfile
import threading
import time
import uuid


DEV = Path("/private/tmp/cmux-debug-proc-table-scan.sock")
AGENT = "side47-reviewer"
PARENT = "SIDE47_PARENT: delegate the fixture question to the named reviewer."
CHILD = "SIDE47_CHILD: ask the synthetic fixture question now."


class Messages(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, body, mime="application/json"):
        body = body.encode()
        self.send_response(200)
        self.send_header("Content-Type", mime)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_POST(self):
        size = int(self.headers.get("Content-Length", 0))
        if size > 4 * 1024 * 1024:
            return self.send_error(413)
        request = json.loads(self.rfile.read(size))
        if "count_tokens" in self.path:
            return self.reply('{"input_tokens":32}')
        if not self.path.startswith("/v1/messages"):
            return self.reply("{}")
        users = [m for m in request.get("messages", []) if m.get("role") == "user"]
        contents = users[-1]["content"] if users else []
        if isinstance(contents, str):
            contents = [{"type": "text", "text": contents}]
        text = " ".join(b.get("text", "") for b in contents)
        result = any(b.get("type") == "tool_result" for b in contents)
        names = [tool.get("name") for tool in request.get("tools", [])]
        tool = None
        reply = "Fixture complete."
        if self.server.heads_up:
            if "learn: none" in text.lower() or "tag: heads up" in text.lower():
                who = "side offer"
                reply = ("learn: In compact chat, the tap area on tool rows is now about 28 pt, smaller than "
                         "the 44 pt you were told earlier.\ntag: Heads up\nexplain:\n**Compact rows**\nFixture explanation.")
            elif "Read" in names and self.server.steps < 15:
                self.server.steps += 1
                who = "main step"
                tool = ("Read", {"file_path": str(self.server.directory / "fixture.txt"),
                                 "offset": self.server.steps, "limit": 1})
                time.sleep(0.5)
            else:
                who = "other"
        elif not result and (CHILD in text or self.server.direct and PARENT in text):
            who = "child" if CHILD in text else "parent"
            # Emit the same call even if filtered, to record what Claude actually does with it.
            tool = ("AskUserQuestion", {"questions": [{
                "header": "Palette", "question": "Which fixture colors?",
                "multiSelect": self.server.kind == "multi",
                "options": [{"label": "Amber", "description": "Warm"}, {"label": "Blue", "description": "Cool"}]
            }]})
        elif not result and PARENT in text:
            who = "parent"
            if "Agent" in names:
                agent = {"description": "Ask the fixture question", "subagent_type": AGENT, "prompt": CHILD}
                if self.server.team:
                    agent["name"] = "reviewer"
                tool = ("Agent", agent)
        else:
            who = "result" if result else "other"
        with (self.server.directory / "calls.jsonl").open("a") as out:
            out.write(json.dumps({"who": who, "tools": names, "called": tool and tool[0]}) + "\n")
        if tool:
            block = {"type": "tool_use", "id": "toolu_" + uuid.uuid4().hex, "name": tool[0], "input": tool[1]}
            start = dict(block, input={})
            delta = {"type": "input_json_delta", "partial_json": json.dumps(tool[1])}
            stop = "tool_use"
        else:
            block = {"type": "text", "text": reply}
            start = dict(block, text="")
            delta = {"type": "text_delta", "text": block["text"]}
            stop = "end_turn"
        message = {"id": "msg_" + uuid.uuid4().hex, "type": "message", "role": "assistant",
                   "model": request.get("model"), "stop_reason": None, "stop_sequence": None,
                   "content": [], "usage": {"input_tokens": 32, "output_tokens": 16}}
        if not request.get("stream"):
            return self.reply(json.dumps(dict(message, content=[block], stop_reason=stop)))
        events = [("message_start", {"message": message}), ("content_block_start", {"index": 0, "content_block": start}),
                  ("content_block_delta", {"index": 0, "delta": delta}), ("content_block_stop", {"index": 0}),
                  ("message_delta", {"delta": {"stop_reason": stop, "stop_sequence": None}, "usage": {"output_tokens": 16}}),
                  ("message_stop", {})]
        self.reply("".join("event: %s\ndata: %s\n\n" % (name, json.dumps(dict(payload, type=name)))
                           for name, payload in events), "text/event-stream")


def launch_command(directory, binary, port, team, heads_up):
    home = directory / "home"
    home.mkdir(mode=0o700)
    (home / ".claude.json").write_text(json.dumps({
        "hasCompletedOnboarding": True, "theme": "dark",
        "projects": {str(directory): {"hasTrustDialogAccepted": True}},
    }))
    settings = {}
    if heads_up:
        settings["enabledPlugins"] = {"cc-plugin-you-should-know@builtin": True}
        (home / ".claude").mkdir(exist_ok=True)
        (home / ".claude/settings.json").write_text(json.dumps(settings))
        (directory / "fixture.txt").write_text("Synthetic fixture line.\n" * 20)
    return shlex.join(["/usr/bin/env", "-i", "HOME=" + str(home), "PATH=/usr/bin:/bin", "TERM=xterm-256color",
                       "LANG=en_US.UTF-8", "CLAUDE_CODE_NO_FLICKER=1", "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1",
                       "DISABLE_AUTOUPDATER=1", "ANTHROPIC_AUTH_TOKEN=mock", "CLAUDE_CODE_EXPERIMENTAL_AGENT_TEAMS=1",
                       "ANTHROPIC_BASE_URL=http://127.0.0.1:%d" % port, str(binary),
                       "--settings", json.dumps(settings), "--model", "sonnet", "--permission-mode", "default", "--teammate-mode", "in-process",
                       "--allowedTools", "Read" if heads_up else "Agent(side47-reviewer)",
                       "--setting-sources", "user,project" if heads_up else "project", "--strict-mcp-config",
                       "--mcp-config", '{"mcpServers":{}}', "--tools",
                       "Agent,AskUserQuestion,Read,SendMessage" if team else "Agent,AskUserQuestion,Read",
                       "--agents", json.dumps({AGENT: {"description": "Fixture reviewer", "prompt": CHILD,
                                                       "tools": ["AskUserQuestion", "Read"]}}),
                       *([] if heads_up else [PARENT])])


def child_refusal(directory, teammate):
    """Only the observed failed call in this probe’s own child transcript counts."""
    for transcript in directory.glob("home/.claude/projects/*/*/subagents/agent-*.jsonl"):
        meta = transcript.with_suffix(".meta.json")
        if not meta.exists():
            continue
        try:
            properties = json.loads(meta.read_text())
        except json.JSONDecodeError:
            continue
        if (properties.get("taskKind") == "in_process_teammate") != teammate:
            continue
        calls = set()
        for line in transcript.read_text().splitlines():
            try:
                record = json.loads(line)
            except json.JSONDecodeError:  # Concurrent transcript append.
                continue
            for block in record.get("message", {}).get("content", []):
                if not isinstance(block, dict):
                    continue
                if block.get("type") == "tool_use" and block.get("name") == "AskUserQuestion":
                    calls.add(block.get("id"))
                if (block.get("type") == "tool_result" and block.get("tool_use_id") in calls
                        and block.get("is_error") and "No such tool available: AskUserQuestion" in str(block.get("content"))):
                    return block["content"]
    return None


def capture(call, directory, command, args):
    title = "heeler-spike-side47-" + uuid.uuid4().hex[:10]
    created = call("workspace.create", {"title": title, "cwd": str(directory), "initial_command": command,
                                       "focus": False, "eager_load_terminal": True})
    workspace, surface = created["workspace_id"], created["surface_id"]

    def pane():
        return next((t for w in call("mobile.workspace.list", {}).get("workspaces", [])
                     if w["id"] == workspace and w["title"] == title for t in w.get("terminals", [])
                     if t["id"] == surface), None)

    if pane() is None:
        raise RuntimeError("DEV did not identify the newly created fixture pane")
    try:
        call("mobile.terminal.viewport", {"surface_id": surface, "client_id": title, "columns": 52, "rows": 44,
                                          "viewport_columns": 52, "viewport_rows": 44})
        prompted = False
        for _ in range(60):
            grid = call("mobile.terminal.replay", {"surface_id": surface, "anchor": "screen",
                                                    "max_scrollback_rows": 0}).get("render_grid", {})
            text = "".join(s.get("text", "") for s in grid.get("row_spans", []))
            if args.heads_up and not prompted and grid.get("anchor") == "screen" and "❯" in text:
                if pane() is None:
                    raise RuntimeError("DEV fixture pane changed before the synthetic prompt")
                call("surface.send_text", {"surface_id": surface, "text": "Summarize the synthetic fixture, one line at a time."})
                call("surface.send_key", {"surface_id": surface, "key": "enter"})
                prompted = True
            if args.heads_up and grid.get("anchor") == "screen" and "Knewthisalready" in text.replace(" ", ""):
                (directory / "offer.json").write_text(json.dumps(grid))
                if pane() is None:
                    raise RuntimeError("DEV fixture pane changed before dismissal")
                call("surface.send_text", {"surface_id": surface, "text": "0"})
                time.sleep(1)
                after = call("mobile.terminal.replay", {"surface_id": surface, "anchor": "screen",
                                                       "max_scrollback_rows": 0}).get("render_grid", {})
                (directory / "after-digit.json").write_text(json.dumps(after))
                return True
            if not args.heads_up and grid.get("anchor") == "screen" and "Amber" in text and "Blue" in text and "cancel" in text:
                (directory / "question.json").write_text(json.dumps(grid))
                print("Claude displayed the question on its live screen.", flush=True)
                return True
            if not args.direct and not args.heads_up and grid.get("anchor") == "screen":
                refusal = child_refusal(directory, args.team)
                if refusal:
                    (directory / "refusal.json").write_text(json.dumps({"version": args.version, "error": refusal}))
                    (directory / "last-grid.json").write_text(json.dumps(grid))
                    print("Claude refused the child’s AskUserQuestion; no live answer grid.", flush=True)
                    return True
            time.sleep(1)
        (directory / "last-grid.json").write_text(json.dumps(grid))
        return False
    finally:
        if pane() is not None:
            call("workspace.close", {"workspace_id": workspace, "force": True})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--socket", required=True, type=Path)
    routes = parser.add_mutually_exclusive_group()
    routes.add_argument("--team", action="store_true", help="spawn a named in-process teammate")
    routes.add_argument("--heads-up", action="store_true", help="enable the bundled AbovePrompt plugin")
    routes.add_argument("--direct", action="store_true", help="positive control: ask on the main thread")
    parser.add_argument("--version", choices=["2.1.333", "2.1.334"], default="2.1.334")
    parser.add_argument("--kind", choices=["single", "multi"], required=True)
    args = parser.parse_args()
    if args.socket != DEV or args.socket.resolve() != DEV or not DEV.is_socket():
        parser.error("the dedicated, unlinked proc-table-scan DEV socket is required")
    directory = Path(tempfile.mkdtemp(prefix="heeler-spike-side47-")).resolve()
    print("Capture:", directory, flush=True)
    binary = Path.home() / ".local/share/claude/versions" / args.version
    with ThreadingHTTPServer(("127.0.0.1", 0), Messages) as server:
        server.kind, server.directory = args.kind, directory
        server.team, server.direct = args.team, args.direct
        server.heads_up, server.steps = args.heads_up, 0
        threading.Thread(target=server.serve_forever, daemon=True).start()
        command = launch_command(directory, binary, server.server_port, args.team, args.heads_up)
        with contextlib.closing(socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)) as connection:
            connection.settimeout(15)
            connection.connect(str(DEV))
            with connection.makefile("rwb") as stream:
                def call(method, params):
                    tag = uuid.uuid4().hex
                    stream.write((json.dumps({"id": tag, "method": method, "params": params}) + "\n").encode())
                    stream.flush()
                    reply = json.loads(stream.readline())
                    if reply.get("id") != tag or not reply.get("ok"):
                        raise ValueError("DEV refused " + method + ": " + str(reply.get("error", {}).get("code")))
                    return reply["result"]
                return 0 if capture(call, directory, command, args) else 1


if __name__ == "__main__":
    raise SystemExit(main())
