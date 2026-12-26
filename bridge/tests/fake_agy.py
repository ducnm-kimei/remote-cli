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

# This fixture emulates the older CLI: exercise the production PTY fallback,
# rather than failing with a Python traceback on the newer status command.
if sys.argv[1:3] == ["login", "--status"]:
    print("unknown command: login", file=sys.stderr)
    sys.exit(2)


def send(row):
    print(json.dumps(row, ensure_ascii=False), flush=True)


def fixture(name):
    return json.loads((fixtures / name).read_text())


if len(sys.argv) == 1:
    auth = (root / "agy-auth").read_text() if (root / "agy-auth").exists() else "true"
    if (root / "agy-login-silent").exists():
        # A wedged TUI that never renders its banner: the probe must give up on its own.
        time.sleep(60)
        sys.exit(0)
    if (root / "agy-login-slow").exists():
        # A banner that arrives after the probe's silence deadline.
        time.sleep(8)
    print({"true": "Signed in as fixture-user", "false": "Sign in to continue"}.get(auth, "Unknown renderer"), flush=True)
    if auth in ("true", "false") or (root / "agy-auth-wait").exists():
        # A real interactive TUI stays alive after its banner. Let the probe reap
        # it after reading, instead of racing an immediate synthetic process exit.
        signal.pause()
    sys.exit(0)


if "--version" in sys.argv:
    print("1.5.25")
    sys.exit(0)
if "--help" in sys.argv:
    print("-p --output-format json --model")
    print("--dangerously-skip-permissions Auto-approve all tool permission requests")
    if not (root / "agy-no-settings").exists():
        print("--settings Settings for this session")
    if not (root / "agy-json-only").exists():
        print("--input-format text, stream-json --output-format text, json, stream-json --disable-slash-commands")
    if not (root / "agy-no-resume").exists():
        print("--conversation Resume a previous conversation by ID")
    if not (root / "agy-no-acp").exists():
        print("acp Start the Agent Client Protocol stdio server")
    sys.exit(0)

if sys.argv[1:3] == ["conversations", "list"]:
    print("ID                                    STATUS  SIZE  MODIFIED  TITLE")
    native = json.loads((root / "agy-native.json").read_text()) if (root / "agy-native.json").exists() else []
    for row in native:
        try:
            sid = str(uuid.UUID(row["sessionId"]))
        except (KeyError, ValueError, TypeError):
            continue
        print(sid + "  " + row.get("officialStatus", "idle").ljust(8) + "1     now       Fixture")
    sys.exit(0)

def record(name, value):
    with (root / name).open("a") as stream:
        stream.write(json.dumps(value) + "\n")


if "acp" in sys.argv:
    live = "--settings" in sys.argv or "--dangerously-skip-permissions" in sys.argv
    if "--dangerously-skip-permissions" in sys.argv:
        assert sys.argv.index("--dangerously-skip-permissions") < sys.argv.index("acp")
        record("agy-invocations.jsonl", {"argv": sys.argv[1:], "cwd": str(Path.cwd())})
    elif live:
        assert sys.argv.index("--settings") < sys.argv.index("acp")
        assert json.loads(sys.argv[sys.argv.index("--settings") + 1]) == {"agentMode": "", "toolPermission": "request-review"}
        assert "--dangerously-skip-permissions" not in sys.argv
        record("agy-invocations.jsonl", {"argv": sys.argv[1:], "cwd": str(Path.cwd())})
    if (root / "agy-acp-hang").exists():
        time.sleep(60)
    conversation, waiting, pending = None, None, None

    def update(value):
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"sessionId": conversation, "update": value}})

    def complete_turn(request_id, text, approved=True):
        if text != "result-only":
            update({"sessionUpdate": "tool_call_update", "toolCallId": "tool-1",
                    "status": "completed" if approved else "failed", "rawOutput": "hello_headless_demo\r\n"})
        if text == "reasoning":
            update({"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "Think"}})
        fragments = ["pong\n"] if text == "result-only" else ["pong", "\n"]
        for fragment in fragments:
            update({"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": fragment}})
        send({"jsonrpc": "2.0", "id": request_id, "result": {"stopReason": "end_turn"}})

    for line in sys.stdin:
        request = json.loads(line)
        rid, method = request.get("id"), request.get("method")
        if not method:
            if pending and rid == pending["id"]:
                record("agy-permission-decisions.jsonl", request)
                outcome = request["result"]["outcome"]
                if waiting["text"] == "permission-expired":
                    # Reproduce a runtime which never progresses after the
                    # permission deadline, but still accepts session/cancel.
                    pending = None
                    continue
                if outcome["outcome"] == "cancelled":
                    send({"jsonrpc": "2.0", "id": waiting["rid"], "result": {"stopReason": "cancelled"}})
                else:
                    complete_turn(waiting["rid"], waiting["text"], outcome.get("optionId") != "deny-this-operation")
                pending, waiting = None, None
            continue
        if live:
            record("agy-acp-requests.jsonl", request)
        if method == "session/cancel":
            (root / "agy-cancelled").write_text(request["params"]["sessionId"])
            if waiting and not pending:
                send({"jsonrpc": "2.0", "id": waiting["rid"], "result": {"stopReason": "cancelled"}})
                waiting = None
            continue
        if method == "initialize":
            result = fixture("antigravity_acp_init.json")["result"]
            if not (root / "agy-no-image").exists() and not (live and (root / "agy-live-no-image").exists()):
                result["agentCapabilities"]["promptCapabilities"] = {"image": True, "audio": False, "embeddedContext": True}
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
            elif method in ("session/new", "session/load"):
                if live and (root / "agy-acp-refuse-start").exists():
                    send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32601, "message": "session setup unavailable"}})
                    continue
                conversation = request["params"].get("sessionId") or str(uuid.uuid4())
                if (root / "agy-replay-permission").exists():
                    send({"jsonrpc": "2.0", "id": "permission", "method": "session/request_permission", "params": {}})
                    reply = json.loads(sys.stdin.readline())
                    (root / "agy-replay-decision.json").write_text(json.dumps(reply))
                if method == "session/load":
                    for raw in (fixtures / "antigravity_history.jsonl").read_text().splitlines():
                        row = json.loads(raw)
                        row["params"]["sessionId"] = conversation
                        send(row)
                result = {"sessionId": conversation, "configOptions": [{"id": "model-selector", "category": "model",
                    "type": "select", "currentValue": "flash", "options": [{"value": "flash", "name": "Flash"}, {"value": "pro", "name": "Pro"}]}]}
            elif method == "session/set_config_option":
                (root / "agy-model").write_text(request["params"]["value"])
                result = {"configOptions": []}
            elif method == "session/prompt":
                assert live
                assert request["params"]["sessionId"] == conversation
                text = "".join(part["text"] for part in request["params"]["prompt"] if part.get("type") == "text")
                record("agy-prompts.jsonl", {"text": text, "conversation_id": conversation})
                if text.startswith("auth-") and not (root / "auth-enabled").exists():
                    if text == "auth-oauth":
                        print("https://accounts.google.com/o/oauth2/auth?state=fixture", file=sys.stderr, flush=True)
                    else:
                        send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32000, "message": "auth_required"}})
                    continue
                if text == "crash":
                    sys.exit(2)
                if text == "malformed":
                    update([])
                    continue
                if text == "error":
                    send({"jsonrpc": "2.0", "id": rid, "error": {"code": -32603, "message": "private-model-diagnostic"}})
                    continue
                if text == "canceled":
                    result = {"stopReason": "cancelled"}
                else:
                    update({"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": text}})
                    update({"sessionUpdate": "tool_call", "toolCallId": "tool-1", "name": "run_command",
                            "title": "Run command", "rawInput": {"CommandLine": "echo hello_headless_demo"}, "status": "pending"})
                    if text == "wait":
                        waiting = {"rid": rid, "text": text}
                        continue
                    if text.startswith("permission"):
                        waiting = {"rid": rid, "text": text}
                        pending = fixture("antigravity_permission.json")
                        pending["params"]["sessionId"] = conversation
                        if text == "permission-missing-options":
                            pending["params"]["options"] = [option for option in pending["params"]["options"] if option["kind"] == "reject_once"]
                        if text == "permission-no-reject":
                            pending["params"]["options"] = [option for option in pending["params"]["options"] if option["kind"] != "reject_once"]
                        send(pending)
                        if text == "permission-crash":
                            sys.exit(2)
                        continue
                    complete_turn(rid, text)
                    continue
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
    if text.startswith("auth-") and not (root / "auth-enabled").exists():
        if text == "auth-oauth":
            print("https://accounts.google.com/o/oauth2/auth?state=fixture", file=sys.stderr, flush=True)
        else:
            send({"event": "result", "result": {"status": "ERROR", "error": "auth_required"}})
        return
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
