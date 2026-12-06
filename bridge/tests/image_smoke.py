"""Real, small image prompts over authenticated bridge HTTP/SSE.

Run once after verify: zsh -lic 'python3 bridge/tests/image_smoke.py'.
All scratch files/HOME/configs stay in this worktree. Existing environment auth
and CLI-managed keyring access are permitted; no credential files are copied.
Claude's release flag is overridden only inside this smoke so it can be verified
before enabling the feature. One small image/short answer per backend (agy only
when logged in); Claude is capped at USD 0.05. No login or installation is attempted.
"""
import base64
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import struct
import tempfile
import threading
import time
from unittest import mock
import uuid
import zlib

import test_bridge as helpers

rc, ROOT = helpers.rc, helpers.ROOT


def sample_png():
    # Visual facts are intentionally absent from the filename and model prompt.
    width, height = 240, 120
    pixels = bytearray()
    for y in range(height):
        pixels.append(0)
        for x in range(width):
            color = (255, 255, 255)
            if 20 <= x < 80 and 30 <= y < 90:
                color = (235, 25, 25)
            if (x - 170) ** 2 + (y - 60) ** 2 <= 32 ** 2:
                color = (25, 65, 235)
            pixels.extend(color)
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data) & 0xffffffff)
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(bytes(pixels))) + chunk(b"IEND", b"")


def smoke(backend, work):
    real_binary = shutil.which("claude" if backend == "claude" else "agy")
    if not real_binary:
        return {"backend": backend, "status": "not_installed", "imageInput": False}
    home = work / "home"
    home.mkdir()
    scratch = dict(HOME=str(home), TMPDIR=str(work), ZDOTDIR=str(home),
                   XDG_CONFIG_HOME=str(home / ".config"), XDG_CACHE_HOME=str(home / ".cache"),
                   XDG_DATA_HOME=str(home / ".local/share"), CLAUDE_CODE_TMPDIR=str(work),
                   CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1")
    environment = dict(os.environ, **scratch)
    wrapper = work / "cli"
    wrapper.write_text("#!/usr/bin/env python3\nimport os,sys\n"
        "environment = dict(os.environ)\nenvironment.update(" + repr(scratch) + ")\n"
        "arguments = sys.argv[1:]\n"
        + ("if '-p' in arguments:\n    arguments += ['--no-session-persistence', '--setting-sources', '', "
           "'--tools', '', '--max-budget-usd', '0.05', '--system-prompt', "
           "'Describe the attached image briefly. Do not use tools.']\n" if backend == "claude" else "")
        + "os.execve(" + repr(real_binary) + ", [" + repr(real_binary) + "] + arguments, environment)\n")
    wrapper.chmod(0o700)
    bridge = rc.Bridge(secrets.token_urlsafe(32), state=work / "s", projects=work / "claude/projects",
                       home=home, binary=str(wrapper) if backend == "claude" else False,
                       agy_binary=str(wrapper) if backend == "antigravity" else False, agy_env=environment)
    # Claude also receives the inherited auth environment, but uses a private
    # config directory and disables transcript persistence.
    server = rc.BridgeHTTPServer(0, bridge)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    auth = {"Authorization": "Basic " + base64.b64encode(("rc:" + bridge.password).encode()).decode()}
    response, connection = None, None

    def request(method, path, body=None):
        client = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=30)
        try:
            client.request(method, path, body=json.dumps(body) if body is not None else None, headers=auth)
            reply = client.getresponse()
            value = json.loads(reply.read())
            return reply.status, value
        finally:
            client.close()

    report = {"backend": backend, "status": "unknown"}
    costs = []
    consume = rc.ClaudeProcess.consume
    def capture_cost(runtime, row):
        if row.get("type") == "result" and isinstance(row.get("total_cost_usd"), (float, int)):
            costs.append(row["total_cost_usd"])
        return consume(runtime, row)

    try:
        _, info = request("GET", "/info")
        info = next(row for row in info["backends"] if row["id"] == backend)
        report.update(version=info.get("version"), loggedIn=info.get("loggedIn"),
                      imageInput=info["capabilities"]["imageInput"])
        if backend == "antigravity" and info.get("loggedIn") is not True:
            report["status"] = "not_authenticated_in_scoped_home"
            return report
        if backend == "antigravity" and not info["capabilities"]["imageInput"]:
            report["status"] = "image_not_advertised"
            return report
        _, session = request("POST", "/sessions", {"backend": backend, "directory": str(work),
            **({"model": "haiku"} if backend == "claude" else {})})
        sid = session["id"]
        token = base64.urlsafe_b64encode((backend + ":" + sid).encode()).decode().rstrip("=")
        folder = work / ".remotecli-attachments" / token
        folder.mkdir(parents=True)
        image = folder / "sample.png"
        data = sample_png()
        image.write_bytes(data)
        connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=10)
        connection.request("GET", "/events", headers=auth)
        response = connection.getresponse()
        response.readline()
        response.readline()
        with mock.patch.object(rc, "CLAUDE_IMAGE_INPUT", True), mock.patch.object(rc.ClaudeProcess, "consume", capture_cost):
            status, receipt = request("POST", "/sessions/" + sid + "/prompt", {
                "id": str(uuid.uuid4()), "text": "Mô tả ảnh này. Nêu các hình và màu sắc từ trái sang phải. Không dùng công cụ. Trả lời ngắn bằng tiếng Việt.",
                "attachments": [{"path": str(image), "mime": "image/png", "name": "sample.png"}]})
            if status != 202:
                report.update(status="rejected", error=receipt.get("error", {}).get("code"))
                return report
            text, completed, failure = "", False, None
            deadline = time.monotonic() + 90
            while time.monotonic() < deadline:
                line = response.readline()
                if not line:
                    break
                if not line.startswith(b"data: "):
                    continue
                event = json.loads(line[6:])
                if event["sessionId"] != sid:
                    continue
                kind, payload = event["type"], event["data"]
                if kind == "part.delta" and payload["type"] == "text":
                    text += payload["delta"]
                elif kind == "message.completed":
                    completed = True
                elif kind == "session.error":
                    failure = payload.get("code")
                    break
                elif kind == "permission.requested":
                    request("POST", "/permissions/" + payload["id"] + "/reply", {"decision": "reject"})
                elif kind == "session.status" and payload["status"] == "idle" and completed:
                    break
            visual = all(re.search(pattern, text, re.I) for pattern in (
                r"vuông|square", r"đỏ|red", r"tròn|circle", r"xanh|blue"))
            report.update(status="passed" if completed and visual and failure is None else "failed",
                          imageBytes=len(data), completed=completed, visualFactsMatched=visual,
                          answer=text[:2000], error=failure)
            if failure in ("auth_required", "agy_auth_required"):
                report["status"] = "blocked_auth"
            if costs:
                report["costUsd"] = sum(costs)
            request("POST", "/sessions/" + sid + "/interrupt")
            return report
    finally:
        if response:
            response.close()
        if connection:
            connection.close()
        server.shutdown()
        server.server_close()
        bridge.close()
        thread.join(timeout=3)


def main():
    for backend in ("claude", "antigravity"):
        with tempfile.TemporaryDirectory(prefix="im-", dir=str(ROOT / "bridge")) as temporary:
            try:
                report = smoke(backend, Path(temporary))
            except Exception as error:
                # Exception text may contain a private path or CLI diagnostic.
                report = {"backend": backend, "status": "smoke_error", "errorType": type(error).__name__}
            print(json.dumps(report, ensure_ascii=False), flush=True)


if __name__ == "__main__":
    main()
