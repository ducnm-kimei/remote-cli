#!/usr/bin/env python3
"""Isolated real OpenCode probe. No model call, shared listener or real config."""
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import time
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.error import HTTPError, URLError
from urllib.request import Request, urlopen


def main():
    with tempfile.TemporaryDirectory(prefix="links-probe-", dir=Path(__file__).parent) as temporary:
        root = Path(temporary).resolve()
        plugin = root
        (root / "home").mkdir()
        (plugin / "links.mjs").write_text('export const Links = async () => ({"shell.env": async (input, output) => { output.env.RC_OPENER = "opencode:" + input.sessionID; output.env.RC_OWNER_BACKEND = "opencode"; }});\n')
        class Provider(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_POST(self):
                value = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                done = any(row.get("role") == "tool" for row in value.get("messages", []))
                message = {"role": "assistant", "content": "probe done" if done else ""}
                if not done:
                    message["tool_calls"] = [{"id": "probe_call", "type": "function", "function": {
                        "name": "bash", "arguments": json.dumps({"command": "printenv RC_OPENER", "description": "Read probe session identity"})}}]
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream" if value.get("stream") else "application/json")
                self.end_headers()
                if value.get("stream"):
                    delta = dict(message)
                    if "tool_calls" in delta:
                        delta["tool_calls"][0]["index"] = 0
                    for event in ({"id": "probe", "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": delta, "finish_reason": None}]},
                                  {"id": "probe", "object": "chat.completion.chunk", "choices": [{"index": 0, "delta": {}, "finish_reason": "stop" if done else "tool_calls"}]}):
                        self.wfile.write(("data: " + json.dumps(event) + "\n\n").encode())
                    self.wfile.write(b"data: [DONE]\n\n")
                else:
                    self.wfile.write(json.dumps({"id": "probe", "object": "chat.completion", "choices": [{"index": 0, "message": message, "finish_reason": "stop" if done else "tool_calls"}], "usage": {"prompt_tokens": 1, "completion_tokens": 1}}).encode())
        provider = ThreadingHTTPServer(("127.0.0.1", 0), Provider)
        threading.Thread(target=provider.serve_forever, daemon=True).start()
        (root / "opencode.json").write_text(json.dumps({"plugin": [(plugin / "links.mjs").as_uri()], "provider": {"fixture": {"npm": "@ai-sdk/openai-compatible", "options": {
            "baseURL": "http://127.0.0.1:" + str(provider.server_port) + "/v1", "apiKey": "fixture"},
            "models": {"probe": {"name": "probe", "limit": {"context": 10000, "output": 1000}}}}}, "permission": {"*": "allow"}}))
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            port = sock.getsockname()[1]
        env = dict(os.environ, HOME=str(root / "home"), XDG_CONFIG_HOME=str(root / "home/config"),
                   XDG_DATA_HOME=str(root / "home/data"), XDG_CACHE_HOME=str(root / "home/cache"),
                   XDG_STATE_HOME=str(root / "home/state"), OPENCODE_DISABLE_DEFAULT_PLUGINS="true")
        for key in list(env):
            if key.startswith(("OPENCODE_SERVER_", "ANTHROPIC_", "CLAUDE_", "OPENAI_")):
                env.pop(key)
        base = "http://127.0.0.1:" + str(port)

        def api(method, path, body=None):
            request = Request(base + path, method=method, headers={"Content-Type": "application/json"},
                              data=json.dumps(body).encode() if body is not None else None)
            with urlopen(request, timeout=45) as response:
                raw = response.read()
                return json.loads(raw) if raw else None

        with (root / "server.log").open("w") as log:
            process = subprocess.Popen([shutil.which("opencode"), "serve", "--hostname", "127.0.0.1", "--port", str(port)],
                                       cwd=root, env=env, stdout=log, stderr=log)
            try:
                deadline = time.monotonic() + 35
                while True:
                    try:
                        health = api("GET", "/global/health")
                        break
                    except (OSError, URLError):
                        if process.poll() is not None or time.monotonic() >= deadline:
                            raise RuntimeError("Isolated server did not start")
                        time.sleep(0.2)
                print("isolated health:", json.dumps(health), flush=True)
                parent = api("POST", "/session", {})
                edge = {"backend": "opencode", "id": parent["id"]}
                child = api("POST", "/session", {"metadata": {"rcParent": edge}})
                patched = api("PATCH", "/session/" + child["id"], {"metadata": {"rcParent": edge}})
                fetched = api("GET", "/session/" + child["id"])
                print("v1 POST/PATCH/GET metadata:", all(row.get("metadata", {}).get("rcParent") == edge for row in (child, patched, fetched)), flush=True)
                api("POST", "/session/" + child["id"] + "/prompt_async", {"model": {"providerID": "fixture", "modelID": "probe"}, "parts": [{"type": "text", "text": "Run the local environment probe."}]})
                found = False
                deadline = time.monotonic() + 45
                while time.monotonic() < deadline:
                    messages = api("GET", "/session/" + child["id"] + "/message")
                    if "opencode:" + child["id"] in json.dumps(messages):
                        found = True
                        break
                    if any(row.get("info", {}).get("error") for row in messages):
                        break
                    time.sleep(0.25)
                print("shell.env via real bash tool and local fixture provider:", found, flush=True)
                try:
                    v2 = api("POST", "/api/session", {"location": {"directory": str(root)}, "metadata": {"rcParent": edge}})
                    sid = v2.get("data", v2).get("id")
                    if sid:
                        api("PATCH", "/api/session/" + sid, {"metadata": {"rcParent": edge}})
                        value = api("GET", "/api/session/" + sid)
                        print("v2 metadata:", value.get("data", value).get("metadata", {}).get("rcParent") == edge, flush=True)
                    else:
                        print("v2 API unavailable", flush=True)
                except (HTTPError, ValueError):
                    print("v2 API unavailable on this binary", flush=True)
            finally:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)
                provider.shutdown()
                provider.server_close()


if __name__ == "__main__":
    main()
