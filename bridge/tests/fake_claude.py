#!/usr/bin/env python3
"""Deterministic Claude substitute exercising the actual subprocess/MCP pipes."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time


def send(value):
    print(json.dumps(value), flush=True)


def ask_permission(config):
    server = config["mcpServers"]["rcbridge"]
    helper = subprocess.Popen([server["command"]] + server["args"], stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE, text=True)
    requests = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/list"},
        {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "approve", "arguments": {
            "tool_name": "Bash", "input": {"command": "pwd"}, "tool_use_id": "tool-1"}}}]
    helper.stdin.write("\n".join(json.dumps(row) for row in requests) + "\n")
    helper.stdin.flush()
    replies = [json.loads(helper.stdout.readline()) for _ in range(3)]
    decision = json.loads(replies[-1]["result"]["content"][0]["text"])
    Path("permission.decision").write_text(json.dumps(decision))
    helper.stdin.close()
    helper.wait(timeout=3)
    helper.stdout.close()


def task_notification_frames():
    path = Path(__file__).parent / "fixtures" / "claude_task_notification_stream.jsonl"
    return [json.loads(line) for line in path.read_text().splitlines() if line.strip()]


if "--version" in sys.argv:
    print("2.1.337 (Claude Code)")
    sys.exit(0)
if sys.argv[1:3] == ["auth", "status"]:
    send({"loggedIn": True, "authMethod": "oauth_token"})
    sys.exit(0)
if "--no-session-persistence" in sys.argv:
    row = json.loads(sys.stdin.readline())
    assert row["type"] == "control_request" and row["request"]["subtype"] == "initialize"
    commands = [] if Path("compact-disabled").exists() else [{"name": "compact", "description": "Compact history"}]
    send({"type": "control_response", "response": {"subtype": "success", "request_id": row["request_id"],
          "response": {"commands": commands}}})
    sys.exit(0)

sid = sys.argv[sys.argv.index("--session-id") + 1] if "--session-id" in sys.argv else sys.argv[sys.argv.index("--resume") + 1]
config = json.loads(Path(sys.argv[sys.argv.index("--mcp-config") + 1]).read_text())


def interrupted(signum, frame):
    Path("interrupted").write_text("SIGINT")
    sys.exit(0)


signal.signal(signal.SIGINT, interrupted)
for line in sys.stdin:
    message = json.loads(line)
    content = message["message"]["content"]
    text = "".join(part["text"] for part in content if part.get("type") == "text") if isinstance(content, list) else content
    if isinstance(content, list):
        Path("received-image.json").write_text(json.dumps(message))
    transcript = Path(os.environ["CLAUDE_CONFIG_DIR"]) / "projects/project" / (sid + ".jsonl")
    if "--resume" in sys.argv and transcript.exists():
        blocks = [part for row in transcript.read_text().splitlines() for part in
                  json.loads(row).get("message", {}).get("content", []) if isinstance(part, dict)]
        tools = {part["id"] for part in blocks if part.get("type") == "tool_use"}
        results = {part["tool_use_id"] for part in blocks if part.get("type") == "tool_result"}
        if tools - results:
            send({"type": "result", "is_error": True, "errors": [
                "400: tool_use ids were found without tool_result blocks"]})
            continue
    if Path("capture-recovery").exists():
        Path("received.json").write_text(json.dumps(message))
    with Path("prompts.count").open("a") as counter:
        counter.write("1\n")
    if text == "/compact":
        Path("compact-request.json").write_text(json.dumps(message))
        if not Path("compact-no-boundary").exists():
            send({"type": "system", "subtype": "compact_boundary", "session_id": sid,
                  "compact_metadata": {"trigger": "manual", "pre_tokens": 160000}})
        send({"type": "result", "subtype": "success", "session_id": sid, "is_error": False})
        continue
    if text == "crash":
        sys.exit(2)
    if text.startswith("auth-") and not Path("auth-enabled").exists():
        if text == "auth-stderr":
            print("Please run /login", file=sys.stderr, flush=True)
            sys.exit(1)
        send({"type": "result", "is_error": True, "subtype": "error_during_execution",
              "errors": ["HTTP 401" if text == "auth-401" else "Please run /login" if text == "auth-login"
                         else {"type": "authentication_error"}]})
        continue
    if text == "wait":
        time.sleep(60)
    if text == "task-notification":
        frames = task_notification_frames()
        notice = next(index for index, row in enumerate(frames)
                      if row.get("type") == "result" and
                      (row.get("origin") or {}).get("kind") == "task-notification")
        for row in frames[:notice + 1]:
            send(row)
        Path("notification.emitted").write_text("1")
        ask_permission(config)
        for row in frames[notice + 1:]:
            send(row)
        continue
    if text.startswith("permission"):
        ask_permission(config)
    mid = "msg_" + message["uuid"]
    def event(payload):
        send({"type": "stream_event", "session_id": sid, "event": payload})
    event({"type": "message_start", "message": {"id": mid, "role": "assistant"}})
    event({"type": "content_block_start", "index": 0, "content_block": {"type": "thinking", "thinking": ""}})
    event({"type": "content_block_delta", "index": 0, "delta": {"type": "thinking_delta", "thinking": "Think"}})
    event({"type": "content_block_stop", "index": 0})
    event({"type": "content_block_start", "index": 1, "content_block": {"type": "text", "text": ""}})
    event({"type": "content_block_delta", "index": 1, "delta": {"type": "text_delta", "text": "pong"}})
    event({"type": "content_block_stop", "index": 1})
    event({"type": "content_block_start", "index": 2, "content_block": {"type": "tool_use", "id": "tool-1", "name": "Read", "input": {}}})
    event({"type": "content_block_delta", "index": 2, "delta": {"type": "input_json_delta", "partial_json": '{"file_path":"sample.txt"}'}})
    event({"type": "content_block_stop", "index": 2})
    send({"type": "assistant", "uuid": "assistant-uuid", "message": {"id": mid, "role": "assistant", "content": [
        {"type": "thinking", "thinking": "Think"}, {"type": "text", "text": "pong"},
        {"type": "tool_use", "id": "tool-1", "name": "Read", "input": {"file_path": "sample.txt"}}]}})
    send({"type": "user", "message": {"role": "user", "content": [
        {"type": "tool_result", "tool_use_id": "tool-1", "content": "file contents", "is_error": False}]}})
    event({"type": "message_stop"})
    send({"type": "result", "subtype": "success", "is_error": False, "session_id": sid, "result": "pong"})
