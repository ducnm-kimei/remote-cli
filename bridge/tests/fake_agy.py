#!/usr/bin/env python3
"""Agy 1.5.25 wire formats from the survey/docs; no account or model calls."""
import json
import os
from pathlib import Path
import signal
import sys
import time
import uuid

root = Path(os.environ["RC_FAKE_AGY_ROOT"])
fixtures = Path(os.environ["RC_FAKE_AGY_FIXTURES"])


def send(row):
    print(json.dumps(row, ensure_ascii=False), flush=True)


def fixture(name):
    return json.loads((fixtures / name).read_text())


if "--version" in sys.argv:
    print("1.5.25")
    sys.exit(0)
if "--help" in sys.argv:
    print("-p --output-format json --settings --model")
    if not (root / "agy-json-only").exists():
        print("--input-format text, stream-json --output-format text, json, stream-json --disable-slash-commands")
    if not (root / "agy-no-resume").exists():
        print("--conversation Resume a previous conversation by ID")
    print("acp Start the Agent Client Protocol stdio server")
    sys.exit(0)

if sys.argv[1:] == ["acp"]:
    if (root / "agy-acp-hang").exists():
        time.sleep(60)
    for line in sys.stdin:
        request = json.loads(line)
        rid, method = request["id"], request["method"]
        if method == "initialize":
            result = fixture("antigravity_acp_init.json")["result"]
        else:
            auth = (root / "agy-auth").read_text() if (root / "agy-auth").exists() else "true"
            if auth != "true":
                error = fixture("antigravity_auth_required.json")["error"] if auth == "false" else {
                    "code": -32603, "message": "private-auth-diagnostic"}
                send({"jsonrpc": "2.0", "id": rid, "error": error})
                continue
            native = json.loads((root / "agy-native.json").read_text()) if (root / "agy-native.json").exists() else []
            if method == "session/list":
                if (root / "agy-paged").exists() and "cursor" not in request["params"] and native:
                    result = {"sessions": native[:1], "nextCursor": "page-two"}
                else:
                    result = {"sessions": native[1:] if "cursor" in request["params"] else native}
            elif method == "session/load":
                if (root / "agy-replay-permission").exists():
                    send({"jsonrpc": "2.0", "id": "permission", "method": "session/request_permission", "params": {}})
                    reply = json.loads(sys.stdin.readline())
                    (root / "agy-replay-decision.json").write_text(json.dumps(reply))
                for raw in (fixtures / "antigravity_history.jsonl").read_text().splitlines():
                    row = json.loads(raw)
                    row["params"]["sessionId"] = request["params"]["sessionId"]
                    send(row)
                result = {}
            else:
                send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "unknown method"}})
                continue
        send({"jsonrpc": "2.0", "id": rid, "result": result})
    sys.exit(0)

with (root / "agy-invocations.jsonl").open("a") as stream:
    stream.write(json.dumps({"argv": sys.argv[1:], "cwd": str(Path.cwd())}) + "\n")


def interrupted(signum, frame):
    (root / "agy-interrupted").write_text("SIGINT")
    sys.exit(0)


signal.signal(signal.SIGINT, interrupted)
conversation = sys.argv[sys.argv.index("--conversation") + 1] if "--conversation" in sys.argv else str(uuid.uuid4())
streaming = "--input-format" in sys.argv
if streaming:
    send({"event": "init", "conversation_id": conversation, "init": {"cwd": str(Path.cwd()), "permission_mode": "request-review"}})


def turn(text):
    with (root / "agy-prompts.jsonl").open("a") as stream:
        stream.write(json.dumps({"text": text, "conversation_id": conversation}) + "\n")
    if text == "wait":
        time.sleep(60)
    if text == "crash":
        sys.exit(2)
    if text == "malformed":
        send({"event": "step_update", "step_update": []})
        return
    result = fixture("antigravity_json.json")
    result["conversation_id"] = conversation
    if text == "error":
        result.update(status="ERROR", response="", error="private-model-diagnostic")
    elif text == "canceled":
        result.update(status="CANCELED", response="")
    if streaming:
        if text not in ("result-only", "error", "canceled"):
            for raw in (fixtures / "antigravity_stream.jsonl").read_text().splitlines():
                row = json.loads(raw)
                if row["event"] != "step_update":
                    continue
                row["step_update"]["conversation_id"] = conversation
                if text == "permission" and row["step_update"].get("step_type") == "tool" and row["step_update"]["state"] == "DONE":
                    row["step_update"]["tool_info"]["error"] = {"type": "PERMISSION_DENIED", "message": "Needs a configured allow rule"}
                send(row)
        send({"event": "result", "result": result})
    else:
        send(result)


if streaming:
    for line in sys.stdin:
        row = json.loads(line)
        assert row["event"] == "user"
        assert "-p" not in sys.argv
        turn(row["message"]["content"])
else:
    turn(sys.argv[sys.argv.index("-p") + 1])
