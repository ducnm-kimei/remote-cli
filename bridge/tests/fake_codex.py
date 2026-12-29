#!/usr/bin/env python3
"""Synthetic Codex app-server. State and audit stay inside its fixture cwd."""
import json
import os
from pathlib import Path
import sys
import time
import uuid

VERSION = os.environ.get("CODEX_FIXTURE_VERSION", "0.161.0")
SCHEMA = ('{"fixture":"codex-v2-%s"}\n' % VERSION).encode()

if sys.argv[1:] == ["--version"]:
    print("codex-cli " + VERSION)
    sys.exit(0)
if sys.argv[1:] == ["login", "status"]:
    print("Logged in using ChatGPT", file=sys.stderr)
    sys.exit(0)
if "generate-json-schema" in sys.argv:
    directory = Path(sys.argv[sys.argv.index("--out") + 1])
    (directory / "codex_app_server_protocol.v2.schemas.json").write_bytes(SCHEMA)
    sys.exit(0)

root = Path.cwd()
store, audit = root / "codex-fixture.json", root / "codex-audit.jsonl"
mode_path = root / "codex-mode.txt"
mode = mode_path.read_text() if mode_path.exists() else ""
threads = json.loads(store.read_text()) if store.exists() else {}
initialized, sequence = False, 0
active = {}
unmaterialized = set()


def save():
    store.write_text(json.dumps(threads))


def send(value):
    print(json.dumps(value), flush=True)


def notify(method, **params):
    send({"method": method, "params": params})


def reply(rid, **result):
    send({"id": rid, "result": result})


def safe(thread, params):
    sandbox = {"type": "readOnly", "networkAccess": False}
    if params.get("sandbox") == "workspace-write" or mode == "read-only-promoted":
        config = params["config"]["sandbox_workspace_write"]
        sandbox = {"type": "workspaceWrite", "networkAccess": config["network_access"],
                   "writableRoots": config["writable_roots"], "excludeSlashTmp": config["exclude_slash_tmp"],
                   "excludeTmpdirEnvVar": config["exclude_tmpdir_env_var"]}
    if params.get("sandbox") == "danger-full-access":
        sandbox = {"type": "dangerFullAccess"}
    return {"thread": thread, "approvalPolicy": params.get("approvalPolicy", "untrusted"), "approvalsReviewer": "user",
            "sandbox": sandbox}


for line in sys.stdin:
    row = json.loads(line)
    with audit.open("a") as stream:
        stream.write(json.dumps(row) + "\n")
    method, params, rid = row.get("method"), row.get("params", {}), row.get("id")
    if method == "initialize":
        value = {"userAgent": "codex-fixture", "codexHome": str(root), "platformFamily": "unix", "platformOs": "fixture"}
        if mode == "handshake":
            del value["platformOs"]
        reply(True if mode == "boolean-id" else rid, **value)
    elif method == "initialized":
        initialized = True
    elif method and not initialized:
        send({"id": rid, "error": {"code": -32600, "message": "Initialize first"}})
    elif method == "config/read":
        assert Path(params["cwd"]).is_absolute() and params["includeLayers"] is False
        reply(rid, config={"sandbox_mode": "read-only" if mode in ("read-only", "read-only-promoted") else None},
              origins={}, layers=None)
    elif method == "configRequirements/read":
        assert params is None
        allowed = {"managed-read-only": ["read-only"], "managed-no-workspace": ["danger-full-access"]}.get(mode)
        requirements = {"allowedSandboxModes": allowed} if allowed else None
        if mode == "managed-no-never":
            requirements = {"allowedApprovalPolicies": ["untrusted"]}
        reply(rid, requirements=requirements)
    elif method == "thread/start":
        native = str(uuid.uuid4())
        at = int(time.time())
        thread = {"id": native, "cwd": params["cwd"], "createdAt": at, "updatedAt": at,
                  "status": {"type": "idle"}, "preview": "", "name": None, "turns": [],
                  "source": "appServer", "model": params.get("model", "fixture-model"), "archived": False}
        if mode == "lazy-rollout":
            thread["path"] = str(root / f"rollout-{native}.jsonl")
            unmaterialized.add(native)
        threads[native] = thread
        save()
        value = safe(thread, params)
        if mode == "unsafe":
            value["sandbox"] = {"type": "dangerFullAccess"}
        if mode == "reviewer":
            value["approvalsReviewer"] = "auto_review"
        reply(rid, **value)
    elif method == "thread/list":
        if mode == "method":
            send({"id": rid, "error": {"code": -32601, "message": "Method not available"}})
            continue
        values = sorted(threads.values(), key=lambda value: value["updatedAt"], reverse=True)
        values = [value for value in values if value.get("archived", False) == params.get("archived", False)]
        if mode == "enum":
            values = [dict(value, status={"type": "futureControl"}) for value in values]
        if params.get("cwd"):
            values = [value for value in values if value["cwd"] == params["cwd"]]
        offset = int(params.get("cursor") or 0)
        # Force multiple native pages regardless of requested limit.
        reply(rid, data=values[offset:offset + 2], nextCursor=str(offset + 2) if len(values) > offset + 2 else None)
    elif method in ("thread/read", "thread/resume"):
        native = params["threadId"]
        if native not in threads or method == "thread/resume" and native in unmaterialized:
            message = f"thread not loaded: {native}" if method == "thread/read" else f"no rollout found for thread id {native}"
            send({"id": rid, "error": {"code": -32600, "message": message}})
            continue
        thread = threads[native]
        reply(rid, **safe(dict(thread, turns=[]), params))
    elif method == "thread/unsubscribe":
        reply(rid, status="unsubscribed")
    elif method == "model/list":
        models = [{"id": "fixture-id", "model": "fixture-model", "displayName": "Fixture Vision", "hidden": False,
                   "inputModalities": ["text"] if mode == "text-models" else ["text", "image"], "isDefault": True},
                  {"id": "text-id", "model": "fixture-text", "displayName": "Fixture Text", "hidden": False,
                   "inputModalities": ["text"], "isDefault": False}]
        if VERSION in ("0.177.3", "0.177.4"):
            models[0]["inputModalities"].append("audio")
        offset = int(params.get("cursor") or 0)
        reply(rid, data=models[offset:offset + 1], nextCursor="1" if offset == 0 else None)
    elif method == "thread/name/set":
        threads[params["threadId"]]["name"] = params["name"]
        save()
        reply(rid)
    elif method in ("thread/archive", "thread/unarchive"):
        thread = threads[params["threadId"]]
        thread["archived"] = method == "thread/archive"
        save()
        reply(rid, **({"thread": thread} if method == "thread/unarchive" else {}))
    elif method == "thread/delete":
        assert threads[params["threadId"]]["archived"]
        del threads[params["threadId"]]
        save()
        reply(rid)
    elif method == "thread/turns/list":
        native = params["threadId"]
        if native in unmaterialized:
            send({"id": rid, "error": {"code": -32600,
                "message": f"thread {native} is not materialized yet; thread/turns/list is unavailable before first user message"}})
            continue
        turns = list(reversed(threads[native]["turns"]))
        if VERSION in ("0.177.3", "0.177.4"):
            turns = [dict(turn, itemsView=params.get("itemsView", "summary")) for turn in turns]
        offset = int(params.get("cursor") or 0)
        reply(rid, data=turns[offset:offset + 2], nextCursor=str(offset + 2) if len(turns) > offset + 2 else None)
    elif method == "thread/items/list":
        if VERSION in ("0.177.3", "0.177.4"):
            send({"id": rid, "error": {"code": -32601, "message": "thread/items/list is not supported yet"}})
            continue
        items = [{"turnId": turn["id"], "item": item, "startedAtMs": turn["startedAt"] * 1000 + index,
                  "completedAtMs": (turn.get("completedAt") or turn["startedAt"]) * 1000}
                 for turn in threads[params["threadId"]]["turns"] for index, item in enumerate(turn["items"])]
        items.reverse()
        offset = int(params.get("cursor") or 0)
        reply(rid, data=items[offset:offset + 2], nextCursor=str(offset + 2) if len(items) > offset + 2 else None)
    elif method == "thread/compact/start":
        native = params["threadId"]
        thread = threads[native]
        turn = {"id": str(uuid.uuid4()), "status": "inProgress", "startedAt": int(time.time()), "items": []}
        thread["turns"].append(turn)
        active[native] = turn
        save()
        reply(rid)
        notify("turn/started", threadId=native, turn=dict(turn))
        item = {"type": "contextCompaction", "id": "compact-" + turn["id"]}
        turn["items"].append(item)
        notify("item/started", threadId=native, turnId=turn["id"], item=item)
        if mode != "compact-no-boundary":
            notify("item/completed", threadId=native, turnId=turn["id"], item=item)
        if mode == "compact-hold":
            continue
        turn.update(status="failed" if mode == "compact-error" else "completed", completedAt=int(time.time()))
        save()
        notify("turn/completed", threadId=native, turn=turn)
    elif method == "turn/start":
        native = params["threadId"]
        if native in unmaterialized:
            Path(threads[native]["path"]).touch()
            unmaterialized.remove(native)
        thread = threads[native]
        turn_id = str(uuid.uuid4())
        text = next((part["text"] for part in params["input"] if part["type"] == "text"), "")
        thread["model"] = params.get("model", thread["model"])
        user = {"type": "userMessage", "id": "user-" + turn_id, "clientId": params["clientUserMessageId"],
                "content": params["input"]}
        turn = {"id": turn_id, "status": "inProgress", "startedAt": int(time.time()) + len(thread["turns"]), "items": [user]}
        thread["turns"].append(turn)
        thread["updatedAt"] += 1
        save()
        active[native] = turn
        reply(rid, turn=dict(turn, status="futureStatus" if text == "bad-start" else "inProgress", items=[]))
        notify("turn/started", threadId=native, turn=dict(turn, items=[]))
        if text == "malformed":
            send(["invalid frame"])
            continue
        if text in ("approval", "unsafe-approval", "stdin-approval", "file-approval", "outside-file",
                    "permissions", "unknown-request"):
            request_method = {"file-approval": "item/fileChange/requestApproval",
                              "outside-file": "item/fileChange/requestApproval",
                              "permissions": "item/permissions/requestApproval", "unknown-request": "item/future/requestApproval"}.get(
                                  text, "item/commandExecution/requestApproval")
            details = {"kind": "writeStdin" if text == "stdin-approval" else "command", "environmentId": None,
                       "cwd": thread["cwd"], "startedAtMs": int(time.time() * 1000)}
            if text == "approval":
                details["command"] = "git status"
                details["proposedExecpolicyAmendment"] = ["git", "status"]
            if text == "permissions":
                details["permissions"] = {"network": {"enabled": True}, "fileSystem": None}
            if text in ("file-approval", "outside-file"):
                target = Path(thread["cwd"]) if text == "file-approval" else Path(thread["cwd"]).parent
                item = {"type": "fileChange", "id": "approval-item", "status": "inProgress",
                        "changes": [{"path": str(target / "fixture.dart"), "kind": {"type": "update"},
                                     "diff": "fixture change"}]}
                turn["items"].append(item)
                notify("item/started", threadId=native, turnId=turn_id, item=item)
            send({"id": "server-approval", "method": request_method,
                  "params": {"threadId": native, "turnId": turn_id, "itemId": "approval-item", **details}})
            continue
        if text == "write-workspace":
            assert params["cwd"] == str(Path(thread["cwd"]).resolve())
            if params["sandboxPolicy"]["type"] == "readOnly":
                turn.update(status="failed", error={"message": "private fixture detail", "codexErrorInfo": "sandboxError"})
                save()
                notify("turn/completed", threadId=native, turn=turn)
                continue
            (Path(params["cwd"]) / "codex-workspace-fixture").write_text("written by fixture")
        tool = {"type": "commandExecution", "id": "tool-" + turn_id, "command": "fixture-read", "cwd": thread["cwd"],
                "commandActions": [], "status": "inProgress", "aggregatedOutput": ""}
        turn["items"].append(tool)
        notify("item/started", threadId=native, turnId=turn_id, item=tool)
        notify("item/commandExecution/outputDelta", threadId=native, turnId=turn_id, itemId=tool["id"], delta="fixture output")
        tool.update(status="completed", aggregatedOutput="fixture output")
        notify("item/completed", threadId=native, turnId=turn_id, item=tool)
        item = {"type": "agentMessage", "id": "answer-" + turn_id, "text": "", "phase": "final_answer"}
        turn["items"].append(item)
        notify("item/started", threadId=native, turnId=turn_id, item=item)
        notify("item/agentMessage/delta", threadId=native, turnId=turn_id, itemId=item["id"], delta="Fixture answer")
        item["text"] = "Fixture answer"
        notify("item/completed", threadId=native, turnId=turn_id, item=item)
        if text == "hold":
            save()
            continue
        turn.update(status="completed", completedAt=turn["startedAt"] + 1)
        save()
        completion = turn
        if text in ("summary", "notLoaded"):
            completion = dict(turn, itemsView=text, items=[item] if text == "summary" else [])
        elif VERSION in ("0.177.3", "0.177.4"):
            completion = dict(turn, itemsView="summary", items=[])
        notify("turn/completed", threadId=native, turn=completion)
    elif method == "turn/interrupt":
        native = params["threadId"]
        turn = active[native]
        assert params["turnId"] == turn["id"]
        turn.update(status="interrupted", completedAt=turn["startedAt"] + 1)
        save()
        reply(rid)
        notify("turn/completed", threadId=native, turn=turn)
    elif rid == "server-approval":
        for native, turn in active.items():
            if turn["status"] == "inProgress":
                for tool in turn["items"]:
                    if tool.get("status") == "inProgress":
                        tool["status"] = "declined" if row.get("result", {}).get("decision") in ("decline", "cancel") else "completed"
                        notify("item/completed", threadId=native, turnId=turn["id"], item=tool)
                item = {"type": "agentMessage", "id": "approval-answer-" + turn["id"], "text": "Fixture approval handled", "phase": "final_answer"}
                turn["items"].append(item)
                notify("item/started", threadId=native, turnId=turn["id"], item=item)
                notify("item/completed", threadId=native, turnId=turn["id"], item=item)
                turn.update(status="completed", completedAt=int(time.time()))
                save()
                notify("turn/completed", threadId=native, turn=turn)
    elif method:
        send({"id": rid, "error": {"code": -32601, "message": "Unknown fixture method"}})
