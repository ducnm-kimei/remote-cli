"""Opt-in real Claude integration. RC_BRIDGE_SMOKE=1 python3 -m unittest discover bridge/tests -p test_smoke.py -v"""
import base64
import http.client
import importlib.util
import json
import os
from pathlib import Path
import secrets
import tempfile
import threading
import time
import unittest
import uuid

import isolate_env  # noqa: F401  (must run before the bridge is used)

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("bridge_smoke", str(ROOT / "bridge/rc_bridge.py"))
rc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rc)


@unittest.skipUnless(os.environ.get("RC_BRIDGE_SMOKE") == "1", "Set RC_BRIDGE_SMOKE=1 for real Claude")
class RealSmoke(unittest.TestCase):
    def test_pong_over_authenticated_http_and_sse(self):
        with tempfile.TemporaryDirectory(prefix="sm-", dir=str(ROOT / "bridge")) as directory:
            work = Path(directory)
            password = secrets.token_urlsafe(32)
            bridge = rc.Bridge(password, state=work / "s", projects=work / "projects", agy_binary=False)
            server = rc.BridgeHTTPServer(0, bridge)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            auth = {"Authorization": "Basic " + base64.b64encode(("rc:" + password).encode()).decode()}
            connections = []
            def request(method, path, body=None):
                connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=30)
                connections.append(connection)
                connection.request(method, path, body=json.dumps(body) if body else None, headers=auth)
                response = connection.getresponse()
                value = json.loads(response.read())
                self.assertLess(response.status, 300, value)
                connection.close()
                return value
            try:
                info = request("GET", "/info")
                backend = info["backends"][0]
                self.assertTrue(backend["installed"])
                self.assertTrue(backend.get("loggedIn"), "Real Claude must be logged in")
                # Keep any CLI-created artifacts in the task workspace; this wrapper
                # only limits fixture/smoke customization and disables persistence.
                wrapper = work / "claude"
                wrapper.write_text("#!/usr/bin/env python3\nimport os,sys\nos.execv(" + repr(bridge.binary) + ", [" + repr(bridge.binary) + "] + sys.argv[1:] + "
                    "['--no-session-persistence','--setting-sources','','--system-prompt','Reply exactly pong to the user.'])\n")
                wrapper.chmod(0o700)
                bridge.binary = str(wrapper)
                connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=90)
                connections.append(connection)
                connection.request("GET", "/events", headers=auth)
                response = connection.getresponse()
                self.assertEqual(response.status, 200)
                response.readline()
                response.readline()
                session = request("POST", "/sessions", {"backend": "claude", "directory": str(work), "model": "haiku"})
                sid = session["id"]
                receipt = request("POST", "/sessions/" + sid + "/prompt", {"id": str(uuid.uuid4()), "text": "pong"})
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
                    if event["type"] == "part.delta" and event["data"]["type"] == "text":
                        text += event["data"]["delta"]
                    elif event["type"] == "message.completed":
                        completed = True
                    elif event["type"] == "session.error":
                        self.fail(event["data"])
                    elif event["type"] == "session.status" and event["data"]["status"] == "idle" and completed:
                        break
                self.assertEqual(text.strip().lower(), "pong")
                self.assertTrue(completed)
                request("POST", "/sessions/" + sid + "/interrupt")
                print("RC_BRIDGE_SMOKE: Claude " + backend["version"] + " model=haiku auth=OK create=OK text.delta=pong message.completed=OK interrupt=OK", flush=True)
                response.close()
            finally:
                bridge.close()
                server.shutdown()
                server.server_close()
                thread.join(timeout=3)
                for connection in connections:
                    connection.close()
