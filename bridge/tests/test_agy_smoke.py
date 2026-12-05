"""Opt-in real agy: RC_BRIDGE_AGY_SMOKE=1 python3 -m unittest discover bridge/tests -p test_agy_smoke.py -v"""
import base64
import http.client
import json
import os
from pathlib import Path
import secrets
import tempfile
import threading
import time
import unittest
import uuid

import test_bridge as helpers

rc, ROOT = helpers.rc, helpers.ROOT


@unittest.skipUnless(os.environ.get("RC_BRIDGE_AGY_SMOKE") == "1", "Set RC_BRIDGE_AGY_SMOKE=1 for real Antigravity")
class RealAntigravitySmoke(unittest.TestCase):
    def test_authenticated_http_sse_and_continuation(self):
        with tempfile.TemporaryDirectory(prefix="g-", dir=str(ROOT / "bridge")) as directory:
            work = Path(directory)
            agy_env = None
            if os.environ.get("RC_BRIDGE_AGY_HOME"):
                profile = Path(os.environ["RC_BRIDGE_AGY_HOME"])
                agy_env = dict(os.environ, HOME=str(profile), TMPDIR=str(work), ZDOTDIR=str(profile),
                               XDG_CONFIG_HOME=str(profile / ".config"), XDG_CACHE_HOME=str(profile / ".cache"),
                               XDG_DATA_HOME=str(profile / ".local/share"))
            password = secrets.token_urlsafe(32)
            bridge = rc.Bridge(password, state=work / "s", projects=work / "projects", binary=False,
                               agy_binary=os.environ.get("RC_BRIDGE_AGY_BINARY"), agy_env=agy_env)
            server = rc.BridgeHTTPServer(0, bridge)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            headers = {"Authorization": "Basic " + base64.b64encode(("rc:" + password).encode()).decode()}
            connections = []

            def request(method, path, body=None):
                connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=30)
                connections.append(connection)
                connection.request(method, path, body=json.dumps(body) if body else None, headers=headers)
                response = connection.getresponse()
                value = json.loads(response.read())
                self.assertLess(response.status, 300, value)
                connection.close()
                return value

            try:
                backend = next(row for row in request("GET", "/info")["backends"] if row["id"] == "antigravity")
                if not backend["installed"] or backend.get("loggedIn") is not True:
                    self.skipTest("A real agy with cached login is required; no interactive login is attempted")
                self.assertTrue(backend["capabilities"]["permissions"])
                self.assertEqual(backend["capabilities"]["permissionMode"], "interactive")
                connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=90)
                connections.append(connection)
                connection.request("GET", "/events", headers=headers)
                response = connection.getresponse()
                self.assertEqual(response.status, 200)
                response.readline()
                response.readline()
                body = {"backend": "antigravity", "directory": str(work)}
                if os.environ.get("RC_BRIDGE_AGY_MODEL"):
                    body["model"] = os.environ["RC_BRIDGE_AGY_MODEL"]
                sid = request("POST", "/sessions", body)["id"]
                prompts = ["Reply exactly pong. Do not use tools."]
                if backend["capabilities"]["resume"]:
                    prompts.append("What word did you just reply with? Reply with just that word. Do not use tools.")
                for index, prompt in enumerate(prompts):
                    if index:
                        # Force continuation through the durable native ID in a new process.
                        request("POST", "/sessions/" + sid + "/interrupt")
                    receipt = request("POST", "/sessions/" + sid + "/prompt", {"id": str(uuid.uuid4()), "text": prompt})
                    self.assertTrue(receipt["accepted"])
                    text, completed = "", False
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
                        self.assertEqual(event["backend"], "antigravity")
                        if event["type"] == "part.delta" and event["data"]["type"] == "text":
                            text += event["data"]["delta"]
                        elif event["type"] == "message.completed":
                            completed = True
                        elif event["type"] == "session.error":
                            self.fail(event["data"])
                        elif event["type"] == "session.status" and event["data"]["status"] == "idle" and completed:
                            break
                    self.assertTrue(completed)
                    self.assertEqual(text.strip().lower(), "pong")
                history = request("GET", "/sessions/" + sid + "/messages")
                self.assertEqual(len(history), 2 * len(prompts))
                self.assertEqual(request("GET", "/permissions"), [])
                request("POST", "/sessions/" + sid + "/interrupt")
                print("RC_BRIDGE_AGY_SMOKE: agy " + backend.get("version", "unknown") +
                      " auth=OK create=OK SSE=pong continuation=OK history=OK interrupt=OK", flush=True)
                response.close()
            finally:
                bridge.close()
                server.shutdown()
                server.server_close()
                thread.join(timeout=3)
                for connection in connections:
                    connection.close()
