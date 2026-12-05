#!/usr/bin/env python3
"""Capture sanitized wire fixtures from an isolated OpenCode 2.4.4 process."""

import base64
import json
import os
import re
from pathlib import Path
import secrets
import socket
import shutil
import subprocess
import threading
import tempfile
import time
import urllib.error
import urllib.request


def main():
    app = Path(__file__).resolve().parent.parent
    runtime = app / "tool" / ".v2-runtime"
    home = Path(tempfile.mkdtemp(prefix="capture-", dir=runtime))
    fixtures = app / "test" / "fixtures" / "opencode_v2"
    fixtures.mkdir(parents=True, exist_ok=True)
    binary = os.environ.get("OC_V2_BIN", str(runtime / "opencode"))
    password = secrets.token_urlsafe(32)
    environment = dict(os.environ, HOME=str(home))
    for name, suffix in {
        "CONFIG": ".config", "DATA": ".local/share",
        "STATE": ".local/state", "CACHE": ".cache",
    }.items():
        environment[f"XDG_{name}_HOME"] = str(home / suffix)
    environment["OPENCODE_SERVER_PASSWORD"] = password
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
    process = subprocess.Popen(
        [binary, "serve", "--hostname", "127.0.0.1", "--port", str(port)],
        cwd=home, env=environment, stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    authorization = "Basic " + base64.b64encode(
        f"opencode:{password}".encode()
    ).decode()
    frames = []
    stream = None

    def sanitize(value):
        if isinstance(value, str):
            normalized = value.replace(str(home), "/home/user").replace(
                str(app.parent), "/home/user/workspace"
            )
            return re.sub(r'/Users/[^/\s"<>]+', '/home/user', normalized)
        if isinstance(value, list):
            return [sanitize(item) for item in value]
        if isinstance(value, dict):
            return {
                key: sanitize(item) for key, item in value.items()
                if key.lower() not in {
                    "headers", "authorization", "key", "apikey", "password",
                    "token", "access_token", "refresh_token", "body", "native",
                } or (key == "key" and (value.get("type") in {
                    "string", "number", "integer", "boolean", "multiselect", "external",
                } or value.get("op") in {"eq", "neq"}))
            }
        return value

    def save(name, value):
        (fixtures / f"{name}.json").write_text(
            json.dumps(sanitize(value), ensure_ascii=False, indent=2) + "\n"
        )

    def request(method, path, body=None, name=None):
        data = None if body is None else json.dumps(body).encode()
        req = urllib.request.Request(
            f"http://127.0.0.1:{port}/api{path}", data=data, method=method,
            headers={"Authorization": authorization,
                     "Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=15) as response:
            raw = response.read()
            value = json.loads(raw) if raw else None
        if name:
            save(name, value)
        return value

    try:
        for attempt in range(150):
            try:
                request("GET", "/info", name="info")
                break
            except (OSError, urllib.error.URLError):
                time.sleep(0.2)
        req = urllib.request.Request(
            f"http://127.0.0.1:{port}/api/event",
            headers={"Authorization": authorization},
        )
        stream = urllib.request.urlopen(req, timeout=60)

        def events():
            try:
                for line in stream:
                    if line.startswith(b"data: "):
                        frames.append(json.loads(line[6:]))
            except (OSError, ValueError):
                pass

        threading.Thread(target=events, daemon=True).start()
        session = request("POST", "/session", {
            "title": "v2-wire-fixture", "location": {"directory": str(home)},
            "permissions": [{"action": "*", "resource": "*", "effect": "ask"}],
        }, "session")["data"]
        session_id = session["id"]
        prefix = f"/session/{session_id}"
        for path, name in [
            ("/agent", "agents"), ("/model", "models"),
            ("/model/default", "default_model"), ("/provider", "providers"),
            ("/config", "config"),
        ]:
            request("GET", path, name=name)
        request("POST", prefix + "/permission", {
            "action": "bash", "resources": ["pwd"], "save": ["pwd"],
            "metadata": {"command": "pwd"},
        }, "permission_created")
        permissions = request("GET", prefix + "/permission", name="permissions")
        request("GET", "/permission/request", name="global_permissions")
        for permission in permissions["data"]:
            request("POST", prefix + f'/permission/{permission["id"]}/reply',
                    {"decision": "once"})
        fields = [
            {"key": "choice", "type": "string", "title": "Chọn cách chạy",
             "required": True, "options": [{"value": "safe", "label": "An toàn"}]},
            {"key": "tags", "type": "multiselect", "title": "Nhãn",
             "options": [{"value": "unit", "label": "Unit"}], "custom": True},
            {"key": "confirmed", "type": "boolean", "title": "Xác nhận"},
            {"key": "count", "type": "integer", "title": "Số lượt", "minimum": 1},
            {"key": "ratio", "type": "number", "title": "Tỷ lệ"},
            {"key": "note", "type": "string", "title": "Ghi chú"},
        ]
        form = request("POST", prefix + "/form", {
            "title": "Câu hỏi thử nghiệm", "fields": fields,
        }, "form_created")["data"]
        request("GET", prefix + "/form", name="forms")
        request("GET", "/form", name="global_forms")
        answer = {"choice": "safe", "tags": ["unit"], "confirmed": True,
                  "count": 2, "ratio": 0.5, "note": "ok"}
        request("POST", prefix + f'/form/{form["id"]}/reply', {"answer": answer})
        save("form_reply", {"answer": answer})
        form2 = request("POST", prefix + "/form", {
            "title": "Huỷ", "fields": [{"key": "text", "type": "string"}],
        })["data"]
        request("DELETE", prefix + f'/form/{form2["id"]}')
        conditional = request("POST", prefix + "/form", {
            "title": "Điều kiện", "fields": [
                {"key": "enabled", "type": "boolean", "required": True},
                {"key": "details", "type": "string", "required": True,
                 "when": [{"key": "enabled", "op": "eq", "value": True}]},
                {"key": "hidden", "type": "integer", "hidden": True, "default": 3},
                {"key": "external", "type": "external", "url": "https://example.com/verify"},
            ],
        }, "conditional_form")["data"]
        request("DELETE", prefix + f'/form/{conditional["id"]}')
        models = request("GET", "/model")["data"]
        enabled = [model for model in models if model.get("enabled")]
        default = request("GET", "/model/default")["data"]
        if default:
            request("POST", prefix + "/model", {
                "model": {"id": default["id"], "providerID": default["providerID"]},
            })
        agents = request("GET", "/agent")["data"]
        agent = next((a for a in agents if a["mode"] != "subagent" and not a["hidden"]), None)
        if agent:
            request("POST", prefix + "/agent", {"agent": agent["id"]})
        queued = request("POST", prefix + "/prompt", {
            "id": "msg_fixture_queued", "text": "Chỉ trả lời pong.", "resume": False,
        }, "queued_prompt")
        request("POST", prefix + "/prompt", {
            "id": queued["data"]["id"], "text": "Chỉ trả lời pong.", "resume": False,
        }, "retried_prompt")
        if enabled:
            request("PUT", prefix.replace("/session/", "/experimental/session/") +
                    "/instructions/entries/remote-cli-system",
                    {"value": "Follow the user request. Keep the final answer short."})
            request("POST", prefix + "/prompt", {
                "id": "msg_fixture_run", "text": "Run pwd using the bash tool, then reply pong.",
            }, "prompt")
            deadline = time.time() + 45
            while time.time() < deadline:
                for permission in request("GET", prefix + "/permission")["data"]:
                    save("model_permission", permission)
                    request("POST", prefix + f'/permission/{permission["id"]}/reply',
                            {"decision": "once"})
                active = request("GET", "/session/active")
                if active["data"]:
                    save("active", active)
                if not active["data"] and any(
                    f["type"].startswith("session.execution.") and
                    f["type"] != "session.execution.started" for f in frames
                ):
                    break
                time.sleep(0.2)
        request("POST", prefix + "/interrupt")
        request("DELETE", prefix.replace("/session/", "/experimental/session/") +
                "/instructions/entries/remote-cli-system")
        history = request("GET", prefix + "/message?order=desc&limit=2", name="messages")
        cursor = history["cursor"].get("next")
        if cursor:
            request("GET", prefix + "/message?cursor=" + urllib.parse.quote(cursor, safe=""),
                    name="older_messages")
        request("GET", prefix + "/message?order=asc&limit=100", name="all_messages")
        for message in history["data"]:
            request("GET", prefix + f'/message/{message["id"]}', name="message_" + message["type"])
        if enabled:
            failed = request("POST", "/session", {
                "location": {"directory": str(home)}, "title": "failed-fixture",
                "model": {"providerID": "opencode", "id": "missing-fixture-model"},
            })["data"]
            failed_prefix = f'/session/{failed["id"]}'
            request("POST", failed_prefix + "/prompt", {"id": "msg_fixture_failed", "text": "ping"})
            deadline = time.time() + 10
            while time.time() < deadline:
                if any(f["type"] == "session.execution.failed" and
                       f["data"].get("sessionID") == failed["id"] for f in frames):
                    break
                time.sleep(0.1)
            request("GET", failed_prefix + "/message?order=asc", name="failed_messages")
            request("DELETE", failed_prefix)
            stopping = request("POST", "/session", {
                "location": {"directory": str(home)}, "title": "interrupt-fixture",
            })["data"]
            stopping_prefix = f'/session/{stopping["id"]}'
            request("POST", stopping_prefix + "/prompt", {
                "id": "msg_fixture_interrupt", "text": "Use the shell tool to run sleep 30.",
            })
            request("POST", stopping_prefix + "/interrupt")
            request("GET", stopping_prefix + "/message?order=asc", name="interrupted_messages")
            request("DELETE", stopping_prefix)
        request("PATCH", f"/session/{session_id}", {"title": "Renamed", "archived": True})
        request("GET", f"/session/{session_id}", name="archived_session")
        request("PATCH", f"/session/{session_id}", {"archived": False})
        request("GET", "/session/active", name="idle")
        for path, name in [
            ("/agent", "agents"), ("/model", "models"),
            ("/model/default", "default_model"), ("/provider", "providers"),
        ]:
            request("GET", path, name=name)
        request("DELETE", f"/session/{session_id}")
        time.sleep(0.2)
        save("events", frames)
        print("CAPTURE: OK; enabled models:", len(enabled))
        print("Event types:", ", ".join(sorted({f["type"] for f in frames})))
    finally:
        process.terminate()
        try:
            process.wait(timeout=5)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait()
        if stream:
            stream.close()
        shutil.rmtree(home)


if __name__ == "__main__":
    main()
