import base64
import faulthandler
import http.client
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import importlib.util
import hashlib
import json
import os
from pathlib import Path
import queue
import secrets
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
from unittest import mock

import isolate_env  # noqa: F401  (must run before the bridge is used)

faulthandler.enable()

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("rc_bridge", str(ROOT / "bridge/rc_bridge.py"))
rc = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(rc)


def wait_for(predicate, timeout=20, *, description=None):
    description = description or getattr(predicate, "__qualname__", repr(predicate))
    deadline = time.monotonic() + timeout
    while True:
        value = predicate()
        if value:
            return value
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise AssertionError("Timed out after %gs waiting for %s" % (timeout, description))
        time.sleep(min(0.01, remaining))


def wait_file(path, predicate, timeout=20, *, decode=str, description=None):
    """Read a child-written file only once a complete, expected value is visible."""
    result = []

    def ready():
        try:
            value = decode(path.read_text())
        except (FileNotFoundError, json.JSONDecodeError, UnicodeDecodeError):
            return False
        if predicate(value):
            result[:] = [value]
            return True
        return False

    condition = description or getattr(predicate, "__qualname__", repr(predicate))
    wait_for(ready, timeout, description=path.name + ": " + condition)
    return result[0]


def wait_json(path, predicate, timeout=20, *, description=None):
    return wait_file(path, predicate, timeout, decode=json.loads, description=description)


def wait_rows(path, predicate=None, timeout=20, *, count=None, description=None):
    """Wait for complete JSONL records and an explicit row count/content condition."""
    if count is None and predicate is None:
        raise ValueError("Specify the expected row count or content")

    def decode(text):
        if text and not text.endswith("\n"):
            raise json.JSONDecodeError("Incomplete JSONL record", text, len(text))
        return [json.loads(line) for line in text.splitlines()]

    def expected(rows):
        return (count is None or len(rows) == count) and (predicate is None or predicate(rows))

    condition = description or ("%d complete rows" % count if predicate is None else
                                getattr(predicate, "__qualname__", repr(predicate)))
    return wait_file(path, expected, timeout, decode=decode, description=condition)


def wait_frames(channel, predicate, timeout=20, *, description=None):
    """Accumulate events across polls instead of losing frames while waiting."""
    frames = []

    def ready():
        while True:
            try:
                frames.append(channel.get_nowait())
            except queue.Empty:
                break
        return predicate(frames)

    condition = description or getattr(predicate, "__qualname__", repr(predicate))
    wait_for(ready, timeout, description=condition)
    return frames


def isolate_bridge_home(test, home):
    """All fixture discovery sources stay in its worktree-owned profile."""
    environment = mock.patch.dict(os.environ, {"HOME": str(home),
        "XDG_DATA_HOME": str(home / ".local/share"), "RC_OPENCODE_URL": "http://127.0.0.1:0"})
    environment.start()
    test.addCleanup(environment.stop)


def lock_database(test):
    # Audit the actual connection used by HTTP and every background worker.
    # Retain failures swallowed by periodic loops and audit retired instances too.
    from test_database import LockedConnection
    bridge = test.bridge
    with bridge.lock:
        if isinstance(bridge.db, LockedConnection):
            return
        connection = LockedConnection(bridge.db, bridge.lock)
        bridge.db = connection
        for files in bridge.file_accounts.values():
            files.db = connection
    test.addCleanup(lambda: test.assertEqual(connection.violations, []))


class BridgeTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="t-", dir=str(ROOT / "bridge"))
        self.work = Path(self.temp.name)
        self.state = self.work / "s"
        isolate_bridge_home(self, self.work / "home")
        fake = self.work / "claude"
        fake.write_text((ROOT / "bridge/tests/fake_claude.py").read_text().replace(
            "#!/usr/bin/env python3", "#!" + sys.executable, 1))
        fake.chmod(0o700)
        self.password = secrets.token_urlsafe(32)
        self.bridge = rc.Bridge(self.password, state=self.state, projects=self.work / "projects", binary=str(fake),
                                heartbeat_seconds=0.05, agy_binary=False, home=self.work / "home")
        lock_database(self)
        self.server = rc.BridgeHTTPServer(0, self.bridge)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.auth = "Basic " + base64.b64encode(("rc:" + self.password).encode()).decode()
        self.connections = []

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.bridge.close()
        self.thread.join(timeout=3)
        for connection in self.connections:
            connection.close()
        self.temp.cleanup()

    def request(self, method, path, body=None, auth=True):
        # Match the app's REST deadline: cold ACP capability/auth/session probes
        # can exceed five seconds on a busy host. Timeout-specific tests keep
        # their own short budgets. Auth probes may take 20 seconds.
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=30)
        self.connections.append(connection)
        headers = {"Authorization": self.auth} if auth else {}
        connection.request(method, path, body=None if body is None else json.dumps(body), headers=headers)
        response = connection.getresponse()
        value = json.loads(response.read())
        connection.close()
        return response.status, value

    def create(self):
        status, session = self.request("POST", "/sessions", {"backend": "claude", "directory": str(self.work), "model": "haiku"})
        self.assertEqual(status, 201)
        return session["id"]

    def prompt(self, sid, text="pong", pid=None):
        return self.request("POST", "/sessions/" + sid + "/prompt", {"id": pid or str(uuid.uuid4()), "text": text})

    def idle(self, sid):
        def finished():
            # Observe the final state after finish()/fail() release the shared lock.
            with self.bridge.lock:
                runtime = self.bridge.runtimes.get(sid)
                if runtime is not None:
                    return runtime.status != "busy"
                # Automatic completion may have already closed the successful
                # child. A fresh/unsent idle session is not a completed turn.
                row = self.bridge.db.execute("SELECT value FROM sessions WHERE id=?", (sid,)).fetchone()
                value = json.loads(row[0]) if row else {}
                return value.get("state") == "finished" and value.get("status") == "idle"
        return wait_for(finished, description="session %s to finish its turn" % sid)

    def test_auth_errors_and_info(self):
        for path in ("/info", "/sessions", "/events", "/permissions"):
            status, body = self.request("GET", path, auth=False)
            self.assertEqual(status, 401)
            self.assertEqual(body["error"]["code"], "unauthorized")
        status, body = self.request("GET", "/info")
        self.assertEqual(status, 200)
        # The app restarts a bridge whose loaded code differs from its bundled copy.
        script = Path(__file__).resolve().parents[1] / "rc_bridge.py"
        self.assertEqual(body["scriptSha256"], hashlib.sha256(script.read_bytes()).hexdigest())
        def discovered():
            value = self.request("GET", "/info")[1]
            return value if value["backends"][0]["capabilities"].get("compact") else None
        body = wait_for(discovered, description="native headless compact command discovery")
        self.assertEqual(body["backends"][0]["version"], "2.1.337")
        self.assertTrue(body["backends"][0]["loggedIn"])
        image_input = body["backends"][0]["capabilities"].pop("imageInput")
        self.assertTrue(image_input)
        self.assertNotIn("imageInputReason", body["backends"][0]["capabilities"])
        self.assertEqual(body["backends"][0]["capabilities"], {
            "sessions": True, "prompt": True, "interrupt": True, "models": True,
            "stream": True, "resume": True, "permissions": True, "history": True, "permissionMode": "interactive",
            "archive": True, "complete": True, "forceArchive": True, "diskCleanup": True,
            "compact": True, "terminalQueue": True, "messageQueue": True, "bgAttach": True,
            "sessionTree": True, "permissionAutomation": True,
            "automationRules": True})

    def test_info_reports_opencode_versions_and_throttles_checks(self):
        installed = self.work / "installed"
        installed.write_text("v2.5.1+local\n")
        calls = self.work / "calls"
        binary = self.work / "opencode"
        binary.write_text('#!/bin/sh\n[ "$1" = --version ] || exit 1\n'
                          'printf "call\\n" >> "$RC_TEST_VERSION_CALLS"\ncat "$RC_TEST_VERSION_FILE"\n')
        binary.chmod(0o700)
        password = secrets.token_urlsafe(32)
        auth = "Basic " + base64.b64encode(("opencode:" + password).encode()).decode()
        password_file = self.work / ".local/state/remote-cli/opencode.password"
        password_file.parent.mkdir(parents=True)
        password_file.touch(mode=0o600)
        password_file.write_text(password + "\n")
        running = "2.5.1"

        class Health(BaseHTTPRequestHandler):
            def do_GET(self):
                if self.path == "/api/info" and self.headers.get("Authorization") == auth:
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(json.dumps({"version": running}).encode())
                elif self.path == "/global/health" and running.startswith("1."):
                    self.send_response(200)
                    self.end_headers()
                    self.wfile.write(json.dumps({"version": running, "healthy": True}).encode())
                else:
                    self.send_response(404)
                    self.end_headers()

            def log_message(self, *args):
                pass

        upstream = ThreadingHTTPServer(("127.0.0.1", 0), Health)
        thread = threading.Thread(target=upstream.serve_forever, daemon=True)
        thread.start()
        clock = 0
        self.bridge.opencode_versions = rc.OpencodeVersionCache(self.work, clock=lambda: clock)
        with mock.patch.dict(os.environ, {
            "RC_OPENCODE_URL": "http://127.0.0.1:%d" % upstream.server_port,
            "OPENCODE_SERVER_PASSWORD": "",
            "RC_TEST_VERSION_FILE": str(installed), "RC_TEST_VERSION_CALLS": str(calls),
            "PATH": str(self.work) + os.pathsep + os.environ["PATH"],
        }):
            def report():
                status, body = self.request("GET", "/info?auth=false")
                self.assertEqual(status, 200)
                return body["opencode"]

            try:
                current = {"installed": "2.5.1+local", "running": "2.5.1", "state": "current"}
                self.assertEqual(report(), current)
                clock, running = 299, "1.19.6"
                self.assertEqual(report(), current)
                self.assertEqual(calls.read_text().splitlines(), ["call"])
                clock = 300
                self.assertEqual(report(), {**current, "running": "1.19.6", "state": "stale"})
                self.assertEqual(calls.read_text().splitlines(), ["call", "call"])
            finally:
                upstream.shutdown()
                upstream.server_close()
                thread.join(timeout=3)
            clock = 600
            self.assertEqual(report(), {**current, "running": None, "state": "unknown"})
        self.assertEqual(self.request("GET", "/missing")[0], 404)
        self.assertEqual(self.request("POST", "/sessions", {"backend": "other"})[0], 400)
        self.assertEqual(self.request("POST", "/sessions", {"backend": "claude", "directory": "relative"})[0], 400)
        self.assertEqual(self.request("GET", "/sessions?backend=other")[0], 400)
        self.assertEqual(self.request("GET", "/sessions/absent/messages")[0], 404)
        self.assertEqual(self.request("GET", "/sessions/absent/messages?limit=no")[0], 400)
        self.assertEqual(self.request("POST", "/permissions/missing/reply", {"decision": "bad"})[0], 400)

    def test_health_does_not_wait_for_auth_or_populate_the_auth_cache(self):
        with mock.patch.object(self.bridge.credentials, "status", side_effect=AssertionError("Health attempted an auth probe")) as status:
            code, body = self.request("GET", "/info?auth=false")
            self.assertEqual(code, 200)
            self.assertNotIn("loggedIn", body["backends"][0])
            status.assert_not_called()
        self.assertTrue(self.request("GET", "/info")[1]["backends"][0]["loggedIn"])

    def test_info_includes_startup_session_and_keychain_in_cached_and_health_responses(self):
        self.bridge.login_session = {"session": "Background", "keychain": False}
        for endpoint in ("/info?auth=false", "/info", "/info", "/info?auth=false"):
            code, body = self.request("GET", endpoint)
            self.assertEqual(code, 200)
            self.assertEqual(body["session"], "Background")
            self.assertIs(body["keychain"], False)

    def test_sse_history_idempotency_and_second_turn(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=20)
        self.connections.append(connection)
        connection.request("GET", "/events", headers={"Authorization": self.auth})
        response = connection.getresponse()
        self.assertEqual(response.status, 200)
        self.assertEqual(response.readline(), b": hb\n")
        response.readline()
        sid = self.create()
        # Keep the pipe available while testing reuse; completion/EOF has its own tests.
        completion = mock.patch.object(self.bridge, "completion_protected", return_value=True)
        completion.start()
        self.addCleanup(completion.stop)
        pid = str(uuid.uuid4())
        self.assertEqual(self.prompt(sid, pid=pid)[0], 202)
        events = []
        while not any(event["type"] == "message.completed" for event in events):
            line = response.readline()
            if line.startswith(b"data: "):
                events.append(json.loads(line[6:]))
        self.idle(sid)
        self.assertTrue(all(event["backend"] == "claude" and event["sessionId"] == sid and event["id"] for event in events))
        self.assertIn("session.created", [event["type"] for event in events])
        self.assertEqual([event["data"]["delta"] for event in events if event["type"] == "part.delta"], ["Think", "pong"])
        self.assertTrue(any(event["type"] == "part.updated" and event["data"]["part"]["status"] == "completed" for event in events))
        status, duplicate = self.prompt(sid, pid=pid)
        self.assertEqual(status, 202)
        self.assertTrue(duplicate["duplicate"])
        self.assertEqual(self.prompt(sid, text="different", pid=pid)[0], 409)
        self.assertEqual(wait_file(self.work / "prompts.count", lambda text: text.splitlines() == ["1"],
                                   description="one accepted prompt").splitlines(), ["1"])
        status, messages = self.request("GET", "/sessions/" + sid + "/messages")
        self.assertEqual(status, 200)
        self.assertEqual(len(messages), 2)
        self.assertEqual(messages[0]["id"], pid)
        tool = messages[1]["parts"][2]
        self.assertEqual((tool["status"], tool["output"]), ("completed", "file contents"))
        page = self.request("GET", "/sessions/" + sid + "/messages?limit=1&before=" + messages[1]["id"])[1]
        self.assertEqual([row["id"] for row in page], [pid])
        process = self.bridge.runtimes[sid].process
        self.assertEqual(self.prompt(sid)[0], 202)
        self.idle(sid)
        self.assertIs(self.bridge.runtimes[sid].process, process)
        response.close()

    def test_interrupt_busy_exit_idle_reaper_and_durable_id(self):
        sid = self.create()
        pid = str(uuid.uuid4())
        self.prompt(sid, "wait", pid)
        wait_file(self.work / "prompts.count", lambda text: text.splitlines() == ["1"],
                  description="the waiting prompt to reach Claude")
        self.assertEqual(self.prompt(sid)[0], 409)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/interrupt")[0], 200)
        self.assertEqual(wait_file(self.work / "interrupted", lambda text: text == "SIGINT",
                                   description="Claude to handle SIGINT"), "SIGINT")
        self.assertEqual(self.request("GET", "/sessions")[1][0]["status"], "idle")
        self.prompt(sid, "crash")
        self.idle(sid)
        self.assertEqual(self.bridge.runtimes[sid].status, "error")
        self.bridge.idle_seconds = 0.01
        wait_for(lambda: sid not in self.bridge.runtimes, description="idle Claude runtime to be reaped")
        # Acceptance and message IDs survive the daemon itself restarting.
        self.server.shutdown()
        self.thread.join()
        self.server.server_close()
        self.bridge.close()
        self.bridge = rc.Bridge(self.password, state=self.state, projects=self.work / "projects", binary=str(self.work / "claude"), agy_binary=False)
        lock_database(self)
        self.server = rc.BridgeHTTPServer(0, self.bridge)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.assertTrue(self.prompt(sid, "wait", pid)[1]["duplicate"])

    def test_mcp_permission_once_always_reject_and_timeout(self):
        sid = self.create()
        for decision in ("once", "reject", "always"):
            self.prompt(sid, "permission")
            pending = wait_for(lambda: self.request("GET", "/permissions")[1])
            request = pending[0]
            self.assertEqual(request["tool"], "Bash")
            self.assertEqual(self.request("POST", "/permissions/" + request["id"] + "/reply", {"decision": decision})[0], 200)
            self.idle(sid)
            behavior = "deny" if decision == "reject" else "allow"
            result = wait_json(self.work / "permission.decision", lambda row: row.get("behavior") == behavior,
                               description="Claude permission behavior=" + behavior)
            self.assertEqual(result["behavior"], "deny" if decision == "reject" else "allow")
        self.prompt(sid, "permission")
        self.idle(sid)
        self.assertEqual(self.request("GET", "/permissions")[1], [])
        self.bridge.always.clear()
        self.bridge.permission_seconds = 0.1
        self.prompt(sid, "permission")
        self.idle(sid)
        self.assertEqual(wait_json(self.work / "permission.decision", lambda row: row.get("behavior") == "deny",
                                   description="timed-out permission to be denied")["behavior"], "deny")

    def test_pending_permission_is_rejected_on_interrupt(self):
        sid = self.create()
        events = self.bridge.bus.subscribe()
        self.prompt(sid, "permission")
        pending = wait_for(self.bridge.permissions)
        self.request("POST", "/sessions/" + sid + "/interrupt")
        self.assertEqual(self.bridge.permissions(), [])
        self.assertEqual(self.request("POST", "/permissions/" + pending[0]["id"] + "/reply", {"decision": "once"})[0], 404)
        frames = wait_frames(events, lambda rows: any(row["type"] == "permission.resolved" and
                             row["data"]["id"] == pending[0]["id"] for row in rows),
                             description="interrupted permission.resolved event")
        self.assertTrue(any(frame["type"] == "permission.resolved" and frame["data"]["decision"] == "reject" for frame in frames))

    def restart_bridge(self):
        self.server.shutdown()
        self.thread.join()
        self.server.server_close()
        self.bridge.close()
        self.bridge = rc.Bridge(self.password, state=self.state, projects=self.work / "projects",
                                binary=str(self.work / "claude"), agy_binary=False)
        lock_database(self)
        self.server = rc.BridgeHTTPServer(0, self.bridge)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def test_sse_gap_loses_event_but_pending_survives_and_restart_denies(self):
        sid = self.create()
        channel = self.bridge.bus.subscribe()
        self.bridge.bus.unsubscribe(channel)  # Phone drops before Claude asks.
        self.prompt(sid, "permission")
        pending = wait_for(lambda: self.request("GET", "/permissions")[1])
        self.assertEqual(len(pending), 1)
        self.assertTrue(channel.empty())
        self.assertEqual(self.bridge.runtimes[sid].status, "busy")
        self.assertEqual(self.prompt(sid)[0], 409)
        self.restart_bridge()
        self.assertEqual(wait_json(self.work / "permission.decision", lambda row: row.get("behavior") == "deny",
                                   description="restart to deny the pending Claude permission")["behavior"], "deny")
        self.assertEqual(self.request("GET", "/permissions")[1], [])
        self.assertEqual(self.request("GET", "/sessions/" + sid)[1]["status"], "idle")
        self.assertEqual(self.request("POST", "/permissions/" + pending[0]["id"] + "/reply", {"decision": "once"})[0], 404)
        self.assertEqual(self.prompt(sid)[0], 202)
        self.idle(sid)
        self.assertEqual(self.bridge.runtimes[sid].status, "idle")

    def orphan_transcript(self, sid):
        project = self.work / "projects/project"
        project.mkdir(parents=True, exist_ok=True)
        path = project / (sid + ".jsonl")
        rows = [
            {"type": "user", "uuid": "old-user", "cwd": str(self.work), "timestamp": rc.now(),
             "message": {"content": [{"type": "text", "text": "Continue my work"}]}},
            {"type": "assistant", "uuid": "old-assistant", "cwd": str(self.work), "timestamp": rc.now(),
             "message": {"id": "old-assistant", "content": [
                 {"type": "tool_use", "id": "orphan-1", "name": "Bash", "input": {"command": "private-placeholder"}}]}},
        ]
        path.write_text("".join(json.dumps(row) + "\n" for row in rows))
        return path

    def test_orphan_preflight_keeps_history_and_recovers_without_editing_jsonl(self):
        sid = self.create()
        path = self.orphan_transcript(sid)
        original = path.read_bytes()
        self.assertTrue(self.request("GET", "/sessions/" + sid)[1]["needsRecovery"])
        self.assertEqual(len(self.request("GET", "/sessions/" + sid + "/messages")[1]), 2)
        with self.bridge.lock:
            self.assertNotIn("needsRecovery", self.stored_session(sid))
        (self.work / "capture-recovery").touch()
        self.assertEqual(self.prompt(sid, "next", "recovered-prompt")[0], 202)
        self.idle(sid)
        self.assertEqual(self.bridge.runtimes[sid].status, "idle")
        received = wait_json(self.work / "received.json", lambda row:
                             row.get("uuid") == str(uuid.uuid5(uuid.NAMESPACE_URL, sid + ":recovered-prompt")),
                             description="recovered prompt to reach Claude")
        self.assertNotEqual(received["session_id"], sid)
        self.assertIn("Continue my work", received["message"]["content"])
        self.assertNotIn("private-placeholder", received["message"]["content"])
        self.assertIsInstance(received["message"]["content"], str)
        self.assertNotIn("tool_use", received["message"]["content"])
        native_id = self.stored_session(sid)["nativeId"]
        self.assertTrue(self.prompt(sid, "next", "recovered-prompt")[1]["duplicate"])
        self.assertEqual(self.stored_session(sid)["nativeId"], native_id)
        self.assertEqual((self.work / "prompts.count").read_text().splitlines(), ["1"])
        self.assertEqual(path.read_bytes(), original)
        self.restart_bridge()
        self.assertEqual(len(self.request("GET", "/sessions/" + sid + "/messages")[1]), 4)
        older = self.request("GET", "/sessions/" + sid + "/messages?before=recovered-prompt")[1]
        self.assertEqual([message["id"] for message in older], ["old-user", "old-assistant"])
        self.assertFalse(self.request("GET", "/sessions/" + sid)[1]["needsRecovery"])
        self.assertEqual(self.prompt(sid)[0], 202)
        self.idle(sid)
        self.assertEqual(path.read_bytes(), original)
        self.assertNotIn("private-placeholder", (self.state / "bridge.log").read_text())

    def test_orphan_cli_400_is_caught_and_failed_prompt_can_retry_after_recovery(self):
        sid = self.create()
        self.orphan_transcript(sid)
        # Bypass preflight to exercise a CLI version that detects the error later.
        with mock.patch.object(self.bridge.files, "orphaned_tools", side_effect=[set(), set(), {"orphan-1"}]):
            self.assertEqual(self.prompt(sid, "next", "retry-orphan")[0], 202)
            self.idle(sid)
        self.assertEqual(self.bridge.runtimes[sid].status, "error")
        self.assertTrue(self.request("GET", "/sessions/" + sid)[1]["needsRecovery"])
        self.assertFalse(self.prompt(sid, "next", "retry-orphan")[1]["duplicate"])
        self.idle(sid)
        self.assertEqual(self.bridge.runtimes[sid].status, "idle")
        self.assertTrue(self.prompt(sid, "next", "retry-orphan")[1]["duplicate"])

    def stored_session(self, sid):
        with self.bridge.lock:
            return json.loads(self.bridge.db.execute("SELECT value FROM sessions WHERE id=?", (sid,)).fetchone()[0])

    def recovery_hint(self, sid, **values):
        with self.bridge.lock:
            session = self.stored_session(sid)
            session.update(needsRecovery=True, **values)
            self.bridge.db.execute("UPDATE sessions SET value=? WHERE id=?", (json.dumps(session), sid))
            self.bridge.db.commit()

    def resolve_orphan(self, path):
        with path.open("a") as stream:
            stream.write(json.dumps({"type": "user", "message": {"content": [
                {"type": "tool_result", "tool_use_id": "orphan-1", "content": "denied", "is_error": True}]}}) + "\n")

    def test_clean_transcript_clears_stale_hint_for_send_get_and_list(self):
        for operation in ("send", "get", "list"):
            with self.subTest(operation=operation):
                sid = self.create()
                path = self.orphan_transcript(sid)
                self.resolve_orphan(path)
                self.recovery_hint(sid)
                if operation == "send":
                    self.assertEqual(self.prompt(sid)[0], 202)
                    self.idle(sid)
                elif operation == "get":
                    self.assertFalse(self.request("GET", "/sessions/" + sid)[1]["needsRecovery"])
                else:
                    values = self.request("GET", "/sessions")[1]
                    self.assertFalse(next(value for value in values if value["id"] == sid)["needsRecovery"])
                self.assertFalse(self.stored_session(sid)["needsRecovery"])
                self.assertFalse(self.request("GET", "/sessions/" + sid)[1]["needsRecovery"])
                self.assertFalse(next(value for value in self.request("GET", "/sessions")[1]
                                      if value["id"] == sid)["needsRecovery"])
                log = (self.state / "bridge.log").read_text()
                self.assertIn("claude.recovery_flag_cleared session=" + sid[:8], log)
                self.assertNotIn("session=" + sid, log)

    def test_orphan_auto_recovery_preserves_live_and_busy_safety_blocks(self):
        sid = self.create()
        self.orphan_transcript(sid)
        for live in ({"liveOnTerminal": True, "liveKind": "interactive"},
                     {"liveOnTerminal": False, "liveKind": "headless"}):
            with self.subTest(live=live), self.bridge.lock:
                session = dict(self.bridge.session(sid), **live)
                expected = ((False, "terminal_busy"), (True, "terminal_busy")) if live["liveOnTerminal"] else (
                    (False, "session_active"), (True, "claude_resume_incomplete"))
                with mock.patch.object(self.bridge, "inspect_session"), mock.patch.object(
                        self.bridge, "_session", return_value=session):
                    for confirmed, code in expected:
                        with self.assertRaises(rc.ApiError) as error:
                            self.bridge._prompt(session, {"confirmActive": confirmed}, "blocked", "next", None, [])
                        self.assertEqual((error.exception.status, error.exception.code), (409, code))
                self.assertEqual(self.stored_session(sid)["nativeId"], sid)
                self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM prompts").fetchone()[0], 0)
        self.assertEqual(self.prompt(sid)[0], 202)
        self.idle(sid)
        self.assertEqual(self.prompt(sid, "wait")[0], 202)
        wait_for(lambda: len((self.work / "prompts.count").read_text().splitlines()) == 2)
        self.assertEqual(self.prompt(sid)[1]["error"]["code"], "session_busy")

    def test_manual_recovery_remains_available_to_older_clients(self):
        sid = self.create()
        self.orphan_transcript(sid)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/recover")[0], 200)
        self.assertFalse(self.request("GET", "/sessions/" + sid)[1]["needsRecovery"])
        self.assertEqual(self.prompt(sid)[0], 202)
        self.idle(sid)

    def test_dead_busy_runtime_is_discarded_before_orphan_recovery_once(self):
        sid = self.create()
        path = self.orphan_transcript(sid)
        original = path.read_bytes()
        runtime = mock.Mock(backend="claude", status="busy", stopping=False)
        runtime.process.poll.return_value = 2
        runtime.process.pid = 987653
        self.bridge.runtimes[sid] = runtime
        self.assertEqual(self.prompt(sid, "next", "dead-busy")[0], 202)
        self.idle(sid)
        native = self.stored_session(sid)["nativeId"]
        receipt = self.prompt(sid, "next", "dead-busy")[1]
        self.assertTrue(receipt["duplicate"])
        self.assertTrue(receipt["recovered"])
        self.assertEqual(self.stored_session(sid)["nativeId"], native)
        self.assertEqual(path.read_bytes(), original)
        runtime.stop.assert_called_once()

    def test_live_permission_and_workflow_job_never_auto_recover(self):
        sid = self.create()
        self.orphan_transcript(sid)
        with self.bridge.lock:
            aid = self.bridge.default_account
            for job in ({"state": "running"}, {"state": "blocked", "needs": "permission"},
                        {"inFlight": {"tasks": 1}}):
                self.bridge.signal_snapshots[aid] = (True, {}, {sid: job})
                session = self.bridge.session(sid)
                with mock.patch.object(self.bridge, "inspect_session"), self.assertRaises(rc.ApiError) as failure:
                    self.bridge._prompt(session, {}, "blocked-job", "next", None, [])
                self.assertEqual(failure.exception.code, "claude_resume_incomplete")
            self.bridge.signal_snapshots[aid] = (True, {}, {})
            pending = {"request": {"sessionId": sid}}
            self.bridge.pending["live"] = pending
            with self.assertRaises(rc.ApiError) as failure:
                self.bridge._prompt(self.bridge.session(sid), {}, "blocked-permission", "next", None, [])
            self.assertEqual(failure.exception.code, "claude_resume_incomplete")
            self.bridge.pending.clear()

    def test_tool_in_flight_never_persists_a_derived_recovery_flag(self):
        sid = self.create()
        self.assertEqual(self.prompt(sid, "wait")[0], 202)
        wait_for(lambda: (self.work / "prompts.count").exists())
        path = self.orphan_transcript(sid)
        self.assertFalse(self.request("GET", "/sessions/" + sid)[1]["needsRecovery"])
        self.assertFalse(next(value for value in self.request("GET", "/sessions")[1]
                              if value["id"] == sid)["needsRecovery"])
        self.assertFalse(self.stored_session(sid).get("needsRecovery", False))
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/recover")[1]["error"]["code"], "session_busy")
        self.resolve_orphan(path)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/interrupt")[0], 200)
        self.assertFalse(self.bridge.session(sid)["needsRecovery"])
        self.assertNotIn("recoveryHistory", self.stored_session(sid))

    def test_only_pairing_api_error_with_remaining_orphan_sets_hint(self):
        rows = [
            {"type": "result", "is_error": True, "errors": ["400: tool_use ids were found without tool_result blocks"]},
            {"type": "assistant", "isApiErrorMessage": True, "message": {"content": [
                {"type": "text", "text": "unexpected `tool_use_id` found in `tool_result` blocks"}]}},
            {"type": "stream_event", "event": {"type": "error", "error": {
                "message": "tool_use ids were found without tool_result blocks"}}},
            {"type": "error", "message": "Network failed while reading tool_use and tool_result counters"},
            {"type": "error", "message": "Network failed", "input": {
                "text": "tool_use ids were found without tool_result blocks"}},
            {"type": "error", "message": "Unexpected tool_use_id counter while reading tool_result statistics"},
        ]
        for orphan in (False, True):
            for index, row in enumerate(rows):
                with self.subTest(orphan=orphan, row=index):
                    sid = self.create()
                    path = self.orphan_transcript(sid)
                    if not orphan:
                        self.resolve_orphan(path)
                    runtime = rc.ClaudeProcess.__new__(rc.ClaudeProcess)
                    runtime.bridge, runtime.sid, runtime.status = self.bridge, sid, "busy"
                    runtime.reusable = True
                    with self.bridge.lock, mock.patch.object(runtime, "finish"):
                        runtime.consume(row)
                    expected = orphan and index < 3
                    self.assertEqual(self.stored_session(sid).get("needsRecovery", False), expected)
                    self.assertEqual(runtime.reusable, not expected)
                    self.assertEqual(runtime.status, "error")
                    self.assertEqual(self.bridge.session(sid)["needsRecovery"], orphan)

    def test_startup_clears_only_clean_inactive_hints(self):
        clean, missing, orphan, busy, live = [self.create() for _ in range(5)]
        for sid in (clean, orphan, busy, live):
            path = self.orphan_transcript(sid)
            if sid != orphan:
                self.resolve_orphan(path)
        for sid in (clean, missing, orphan, busy, live):
            self.recovery_hint(sid)
        self.recovery_hint(busy, status="busy", state="running")
        processes = {987654: {"ppid": 1, "started": int(time.time()), "backend": "claude",
                              "nativeId": live, "headless": True}}
        with mock.patch.object(rc, "process_snapshot", return_value=processes):
            self.restart_bridge()
        for sid in (clean, missing):
            self.assertFalse(self.stored_session(sid)["needsRecovery"])
        for sid in (orphan, busy, live):
            self.assertTrue(self.stored_session(sid)["needsRecovery"])
        log = (self.state / "bridge.log").read_text()
        self.assertIn("sessions.recovery_flags_cleared count=2", log)
        self.assertNotIn("private-placeholder", log)

    def test_recovery_cache_reuses_signature_for_get_list_and_send_and_invalidates(self):
        sid = self.create()
        path = self.orphan_transcript(sid)
        self.bridge.refresh_snapshot()
        self.assertTrue(self.bridge.session(sid)["needsRecovery"])
        with mock.patch.object(rc, "json_rows", side_effect=AssertionError("Unchanged transcript reread")):
            self.assertTrue(self.bridge.session(sid)["needsRecovery"])
            self.assertTrue(next(value for value in self.bridge.sessions() if value["id"] == sid)["needsRecovery"])
        original = path.stat()
        self.resolve_orphan(path)
        os.utime(path, ns=(original.st_atime_ns, original.st_mtime_ns))
        self.assertFalse(self.bridge.session(sid)["needsRecovery"])
        with mock.patch.object(rc, "json_rows", side_effect=AssertionError("Unchanged transcript reread")):
            self.assertEqual(self.prompt(sid)[0], 202)
            self.idle(sid)
        with self.bridge.lock, mock.patch.object(rc, "json_rows", side_effect=AssertionError("Durable cache missed")):
            self.bridge.files.orphan_cache.clear()
            self.assertFalse(self.bridge.files.orphaned_tools(path))
        os.utime(path, ns=(original.st_atime_ns, original.st_mtime_ns + 1000000))
        with self.bridge.lock, mock.patch.object(rc, "json_rows", wraps=rc.json_rows) as scan:
            self.assertFalse(self.bridge.files.orphaned_tools(path))
            self.assertEqual(scan.call_count, 1)

    def test_cold_list_shares_transcript_open_with_exact_recovery_scan(self):
        sid = self.create()
        path = self.orphan_transcript(sid)
        user, orphan = path.read_text().splitlines()
        padding = (json.dumps({"type": "progress", "padding": "x" * 2000}) + "\n") * 32
        # Neither metadata window contains the orphan in this large transcript.
        path.write_text(user + "\n" + padding + orphan + "\n" + padding)
        original_open, opens = Path.open, []

        def tracked(target, *args, **kwargs):
            if target == path:
                opens.append(target)
            return original_open(target, *args, **kwargs)

        with mock.patch.object(Path, "open", tracked):
            session = next(value for value in self.bridge.sessions() if value["id"] == sid)
            self.assertTrue(session["needsRecovery"])
            self.assertTrue(self.bridge.session(sid)["needsRecovery"])
        self.assertEqual(opens, [path])
        self.bridge.files.cache.clear()
        self.bridge.files.orphan_cache.clear()
        with mock.patch.object(Path, "open", tracked):
            self.assertTrue(self.bridge.session(sid)["needsRecovery"])
        self.assertEqual(opens, [path])

    def test_recovery_ignores_unfinished_tail_across_reverse_chunks(self):
        sid = self.create()
        path = self.orphan_transcript(sid)
        original = path.read_bytes()
        unfinished_result = json.dumps({"type": "user", "message": {"content": [
            {"type": "tool_result", "tool_use_id": "orphan-1", "content": "done"}]}}).encode()
        for prefix in (b"", b"x" * 70000):
            with self.subTest(tail_size=len(prefix) + len(unfinished_result)):
                path.write_bytes(original + prefix + unfinished_result)
                session = next(value for value in self.bridge.sessions() if value["id"] == sid)
                self.assertTrue(session["needsRecovery"])
                self.assertTrue(self.bridge.session(sid)["needsRecovery"])

    def test_log_is_private_and_never_contains_prompt_or_password(self):
        sid = self.create()
        text = "private-prompt-" + secrets.token_hex(24)
        self.prompt(sid, text)
        self.idle(sid)
        self.request("GET", "/" + self.password)
        log = self.state / "bridge.log"
        self.assertEqual(log.stat().st_mode & 0o777, 0o600)
        self.assertNotIn(self.password, log.read_text())
        self.assertNotIn(text, log.read_text())

    def test_credentials_reach_claude_and_restart_idle_children(self):
        # Keep the pipe alive for credential-driven restart assertions, as in
        # the pipe-reuse test; completion/EOF is covered independently.
        completion = mock.patch.object(self.bridge, "completion_protected", return_value=True)
        completion.start()
        self.addCleanup(completion.stop)
        sid = self.create()
        previous = None
        for key in (secrets.token_urlsafe(32), secrets.token_urlsafe(32), None):
            self.bridge.credentials.save("claude", key)
            original_popen = rc.subprocess.Popen
            with mock.patch.object(rc.subprocess, "Popen", wraps=original_popen) as launch:
                self.request("GET", "/info")
                self.assertEqual(self.prompt(sid)[0], 202)
                self.idle(sid)
            process = self.bridge.runtimes[sid].process
            if previous is not None:
                self.assertIsNot(previous, process)
                self.assertIsNotNone(previous.poll())
            previous = process
            calls = [call for call in launch.call_args_list if call.args[0][0] == str(self.work / "claude")]
            self.assertTrue(calls)
            for call in calls:
                environment = call.kwargs["env"]
                if key is None:
                    self.assertNotIn("ANTHROPIC_API_KEY", environment)
                    self.assertNotIn("CLAUDE_CODE_OAUTH_TOKEN", environment)
                else:
                    self.assertTrue(environment.get("ANTHROPIC_API_KEY") == key)
            if key is not None:
                self.assertNotIn(key, (self.state / "bridge.log").read_text())

    def test_auth_rejection_preserves_outbox_id_and_allows_retry_after_login(self):
        for text in ("auth-json", "auth-401", "auth-login", "auth-stderr"):
            sid = self.create()
            channel = self.bridge.bus.subscribe()
            pid = str(uuid.uuid4())
            self.assertEqual(self.prompt(sid, text, pid)[0], 202)
            wait_for(lambda: self.bridge.runtimes[sid].status == "error")
            with self.bridge.lock:
                frames = []
                while not channel.empty():
                    frames.append(channel.get_nowait())
                failures = [frame for frame in frames if frame["type"] == "session.error"]
                self.assertEqual(failures[-1]["data"], {"code": "auth_required",
                    "message": "Claude Code trên server chưa đăng nhập", "promptId": pid})
                self.assertFalse(any(frame["type"] == "message.created" and frame["data"]["role"] == "user" for frame in frames))
            self.assertEqual(self.request("GET", "/sessions/" + sid + "/messages")[1], [])
            self.assertEqual(self.prompt(sid, "different", pid)[0], 409)
            (self.work / "auth-enabled").touch()
            status, receipt = self.prompt(sid, text, pid)
            self.assertEqual(status, 202)
            self.assertFalse(receipt["duplicate"])
            # Wait for confirmation before checking the finished session stays available.
            wait_for(lambda: any(row["id"] == pid and not row.get("pending") for row in
                                 self.request("GET", "/sessions/" + sid + "/messages")[1]),
                     description="retried prompt to be confirmed in history")
            self.idle(sid)
            self.assertFalse(self.request("GET", "/sessions/" + sid)[1].get("archived"))
            self.assertTrue(self.prompt(sid, text, pid)[1]["duplicate"])
            messages = self.request("GET", "/sessions/" + sid + "/messages")[1]
            self.assertEqual(len([row for row in messages if row["id"] == pid]), 1)
            self.assertTrue(any(row["role"] == "assistant" for row in messages))
            (self.work / "auth-enabled").unlink()
        log = (self.state / "bridge.log").read_text()
        self.assertNotIn("Please run /login", log)

    def test_pending_user_history_cannot_confirm_an_unfinished_auth_check(self):
        sid = self.create()
        self.prompt(sid, "wait", "pending")
        rows = self.request("GET", "/sessions/" + sid + "/messages")[1]
        self.assertTrue(rows[0]["pending"])

    def test_auth_rejection_hides_native_history_and_preserves_retry_after_restart(self):
        sid = self.create()
        self.prompt(sid, "auth-json", "retry-native")
        wait_for(lambda: self.bridge.runtimes[sid].status == "error")
        with self.bridge.lock:
            native_id = self.bridge.db.execute("SELECT uuid FROM prompts WHERE session=?", (sid,)).fetchone()[0]
        project = self.work / "projects/project"
        project.mkdir(parents=True)
        rows = [
            {"type": "user", "uuid": native_id, "cwd": str(self.work), "message": {"content": "auth-json"}},
            {"type": "assistant", "error": "authentication_failed", "message": {"id": "auth-failure",
                "content": [{"type": "text", "text": "Please run /login"}]}},
        ]
        (project / (sid + ".jsonl")).write_text("".join(json.dumps(row) + "\n" for row in rows))
        self.assertEqual(self.request("GET", "/sessions/" + sid + "/messages")[1], [])
        self.server.shutdown()
        self.thread.join()
        self.server.server_close()
        self.bridge.close()
        self.bridge = rc.Bridge(self.password, state=self.state, projects=self.work / "projects",
                                binary=str(self.work / "claude"), agy_binary=False)
        lock_database(self)
        self.server = rc.BridgeHTTPServer(0, self.bridge)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.assertEqual(self.request("GET", "/sessions/" + sid + "/messages")[1], [])
        self.assertEqual(self.prompt(sid, "different", "retry-native")[0], 409)
        (self.work / "auth-enabled").touch()
        self.assertFalse(self.prompt(sid, "auth-json", "retry-native")[1]["duplicate"])
        self.idle(sid)
        with self.bridge.lock:
            retried_native = self.bridge.db.execute("SELECT uuid FROM prompts WHERE session=?", (sid,)).fetchone()[0]
        self.assertNotEqual(retried_native, native_id)
        messages = self.request("GET", "/sessions/" + sid + "/messages")[1]
        self.assertEqual(len([row for row in messages if row["id"] == "retry-native"]), 1)

    def test_real_stream_fixture_normalizes_like_history(self):
        sid = self.create()
        self.prompt(sid)
        self.idle(sid)
        runtime = self.bridge.runtimes[sid]
        events = self.bridge.bus.subscribe()
        with self.bridge.lock:
            runtime.begin()
            for row in rc.json_rows(ROOT / "bridge/tests/fixtures/claude_stream.jsonl"):
                if runtime.status != "busy":
                    runtime.begin()
                runtime.consume(row)
            self.assertEqual(runtime.status, "idle")
            messages = [json.loads(row[0]) for row in self.bridge.db.execute(
                "SELECT value FROM messages WHERE session=?", (sid,))]
        tools = [part for message in messages for part in message["parts"] if part["type"] == "tool" and part["id"].startswith("toolu_")]
        self.assertEqual(len(tools), 1)
        self.assertEqual(tools[0]["input"], {"file_path": "/home/user/project/sample.txt"})
        self.assertEqual(tools[0]["status"], "completed")
        self.assertIn("fixture-pong", tools[0]["output"])


class HistoryTest(unittest.TestCase):
    def test_real_fixtures_and_lazy_pagination(self):
        fixtures = ROOT / "bridge/tests/fixtures"
        path = fixtures / "claude_session.jsonl"
        if not path.exists():
            self.skipTest("Real CLI fixture is not available")
        files = rc.ClaudeFiles(fixtures)
        messages = files.messages(path, 100)
        self.assertTrue(any(p["type"] == "text" for m in messages for p in m["parts"]))
        self.assertTrue(any(p["type"] == "tool" and p["status"] == "completed" for m in messages for p in m["parts"]))
        with tempfile.TemporaryDirectory(prefix="h-", dir=str(ROOT / "bridge")) as directory:
            project = Path(directory) / "project"
            project.mkdir()
            sid = str(uuid.uuid4())
            target = project / (sid + ".jsonl")
            target.write_text(path.read_text())
            session = rc.ClaudeFiles(directory).sessions()[sid][0]
            self.assertEqual(session["directory"], "/home/user/project")
            with target.open("a") as stream:
                for i in range(2000):
                    stream.write(json.dumps({"type": "user", "uuid": "u" + str(i), "cwd": "/home/user/project",
                        "message": {"content": "message" + str(i)}, "timestamp": "2026-12-05T00:00:00Z"}) + "\n")
                stream.write('{"incomplete":')
            page = files.messages(target, 2)
            self.assertEqual([m["id"] for m in page], ["u1998", "u1999"])
            self.assertEqual(files.messages(target, 1, "u1998")[0]["id"], "u1997")

    def test_command_line_modes_and_asset_matches(self):
        script = ROOT / "bridge/rc_bridge.py"
        for arg, expected in (("--version", rc.VERSION), ("--self-test", "self-test: OK")):
            result = subprocess.run([sys.executable, str(script), arg], capture_output=True, text=True, timeout=10)
            self.assertEqual(result.returncode, 0)
            self.assertIn(expected, result.stdout)
        import gzip
        self.assertEqual(gzip.decompress((ROOT / "app/assets/rc_bridge.gz").read_bytes()), script.read_bytes())
        self.assertIn("- assets/rc_bridge.gz", (ROOT / "app/pubspec.yaml").read_text())

    def test_restart_command_identity_is_strict(self):
        script = "/home/user/.local/share/remote-cli/bridge/rc_bridge.py"
        for interpreter in ("python3", "python3.9", "/usr/bin/python3", "python", "Python",
                            "/opt/custom/bin/python", "/opt/custom/bin/python3.13",
                            "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/"
                            "Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"):
            for options, port in ((" --port 4097", 4097), ("", 4097), (" --port 14097", 14097)):
                with self.subTest(interpreter=interpreter, options=options):
                    self.assertTrue(rc.is_bridge_command(interpreter + " " + script + options, script, port))
        for command in ("python3 other.py --port 4097", "sh -c 'python3 " + script + " --port 4097'",
                        "python3 " + script + " --port 4096", "python3 -c 'print(1)' " + script,
                        "node " + script + " --port 4097", "python3 " + script + " --self-test",
                        "vim " + script, "python3 " + script + " --port 4097 --verbose",
                        "python3 " + script + " --port 4097 --port 4097",
                        "python3 " + script + " --port=4097", "python3 " + script + ".old --port 4097",
                        "python3 ./rc_bridge.py --port 4097", "python3 rc_bridge.py --port 4097",
                        "python3.9-config " + script, "PythonHelper " + script,
                        "python2 " + script, "python3 '" + script, "python3", ""):
            with self.subTest(command=command):
                self.assertFalse(rc.is_bridge_command(command, script, 4097))
        self.assertFalse(rc.is_bridge_command("python3 rc_bridge.py", "rc_bridge.py", 4097))
        self.assertFalse(rc.is_bridge_command("python3 " + script, script, 14097))
        spaced = "/home/user/bridge folder/rc_bridge.py"
        self.assertTrue(rc.is_bridge_command('"/opt/Python Tools/Python" "' + spaced + '" --port 4097', spaced, 4097))

    def test_fixture_contains_no_personal_paths_or_credentials(self):
        paths = list((ROOT / "bridge/tests/fixtures").glob("*.jsonl")) + list((ROOT / "bridge/tests/fixtures").glob("*.json"))
        for path in paths:
            text = path.read_text()
            self.assertNotIn("/Users/", text)
            self.assertNotIn("nguyenduc", text)
            self.assertNotIn("sk-ant-", text)
            self.assertNotIn("accessToken", text)

    def test_restart_refuses_foreign_or_reused_pid_before_any_signal(self):
        with mock.patch.object(rc, "listener_pids", return_value=[123]), mock.patch.object(rc.subprocess, "run") as probe, mock.patch.object(rc.os, "kill") as kill:
            probe.return_value = subprocess.CompletedProcess([], 0, "python3 other.py --port 4097\n", "")
            self.assertEqual(rc.manage_listener(4097, True), 73)
            kill.assert_not_called()
            valid = "python3 " + str(Path(rc.__file__).absolute()) + " --port 4097"
            probe.side_effect = [subprocess.CompletedProcess([], 0, valid, ""),
                                 subprocess.CompletedProcess([], 0, "/usr/bin/python3\n", ""),
                                 subprocess.CompletedProcess([], 0, "", ""),  # process-tree snapshot (ps -A)
                                 subprocess.CompletedProcess([], 0, "python3 other.py", "")]
            self.assertEqual(rc.manage_listener(4097, True), 73)
            kill.assert_not_called()

    def test_restart_requires_python_executable_as_well_as_strict_argv(self):
        valid = "Python " + str(Path(rc.__file__).absolute()) + " --port 4097"
        for executable, exit_code in (("vim", 0), ("sh", 0), ("", 0), ("Python", 1)):
            with self.subTest(executable=executable, exit_code=exit_code):
                with mock.patch.object(rc, "listener_pids", return_value=[123]), mock.patch.object(rc.subprocess, "run") as probe, mock.patch.object(rc.os, "kill") as kill:
                    probe.side_effect = [subprocess.CompletedProcess([], 0, valid, ""),
                                         subprocess.CompletedProcess([], exit_code, executable, "")]
                    self.assertEqual(rc.manage_listener(4097, True), 73)
                    kill.assert_not_called()

    def test_check_and_stop_accept_macos_python_and_recheck_before_signalling(self):
        executable = "/Applications/Xcode.app/Contents/Developer/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"
        valid = executable + " " + str(Path(rc.__file__).absolute()) + " --port 4097"
        def inspect(command, **kwargs):
            return subprocess.CompletedProcess(command, 0, valid if command[-1] == "command=" else executable, "")
        with mock.patch.object(rc, "listener_pids", return_value=[123]), mock.patch.object(rc.subprocess, "run", side_effect=inspect) as probe, mock.patch.object(rc.os, "kill") as kill:
            self.assertEqual(rc.manage_listener(4097, False), 0)
            kill.assert_not_called()
            probe.reset_mock()
            kill.side_effect = [None, ProcessLookupError()]
            self.assertEqual(rc.manage_listener(4097, True), 0)
            # identity (2) + process-tree snapshot (1) + re-verify before SIGTERM (2)
            self.assertEqual(probe.call_count, 5)
            self.assertEqual(probe.call_args_list[2].args[0][:3], ["ps", "-A", "-o"])
            self.assertEqual(kill.call_args_list, [mock.call(123, rc.signal.SIGTERM), mock.call(123, 0)])


if __name__ == "__main__":
    unittest.main()
