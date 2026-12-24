"""Claude terminal takeover through HTTP, using isolated state and CLI fixtures."""
import base64
import http.client
import json
import os
import time
import unittest
import uuid
from unittest import mock

from test_bridge import rc, wait_for
import test_multi_account as fixtures


class TerminalTakeoverTest(unittest.TestCase):
    setUp = fixtures.MultiAccountTest.setUp
    tearDown = fixtures.MultiAccountTest.tearDown
    open_bridge = fixtures.MultiAccountTest.open_bridge
    stop_bridge = fixtures.MultiAccountTest.stop_bridge
    transcript = fixtures.MultiAccountTest.transcript

    def live(self, status="idle", registry=True, headless=False):
        self.native = str(uuid.uuid4())
        self.path = self.transcript(self.configs[0], self.native, age=60)
        self.started = int(time.time()) - 120
        self.pid = 910071
        self.processes = {self.pid: {"ppid": 1, "started": self.started, "backend": "claude",
                                     "nativeId": self.native, "headless": headless}}
        patch = mock.patch.object(rc, "process_snapshot", side_effect=lambda: self.processes)
        patch.start()
        self.addCleanup(patch.stop)
        if registry:
            self.registry(status)
        self.open_bridge()
        self.sid = self.bridge.sessions("claude")[0]["id"]
        return self.bridge.session(self.sid)

    def registry(self, status):
        directory = self.configs[0] / "sessions"
        directory.mkdir(exist_ok=True)
        (directory / (str(self.pid) + ".json")).write_text(json.dumps({
            "pid": self.pid, "procStart": self.started, "sessionId": self.native,
            "status": status, "kind": "interactive", "cwd": str(self.work)}))

    def prompt(self, confirmed=False, prompt_id="takeover"):
        client = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=10)
        try:
            client.request("POST", "/sessions/" + self.sid + "/prompt", json.dumps({
                "id": prompt_id, "text": "pong", "confirmActive": confirmed}),
                {"Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode()})
            response = client.getresponse()
            return response.status, json.loads(response.read())
        finally:
            client.close()

    def assert_blocked(self, expected, confirmed=True):
        with mock.patch.object(rc, "ClaudeProcess") as spawn:
            status, response = self.prompt(confirmed)
        self.assertEqual((status, response["error"]["code"]), (409, expected))
        spawn.assert_not_called()
        with self.bridge.lock:
            self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM prompts").fetchone()[0], 0)
        self.assertEqual(self.bridge.messages(self.sid, 100, None)[-1]["role"], "user")
        self.assertEqual(self.bridge.runtimes, {})

    def test_idle_requires_consent_then_resumes_and_returns_answer_without_signalling_terminal(self):
        session = self.live()
        self.assertEqual((session["state"], session["liveOnTerminal"]), ("idle", True))
        self.assert_blocked("session_active", confirmed=False)
        with mock.patch.object(rc.os, "kill", side_effect=AssertionError("Terminal received a signal")):
            self.assertEqual(self.prompt(confirmed=True)[0], 202)
            wait_for(lambda: self.bridge.runtimes[self.sid].status == "idle")
            launch = json.loads((self.work / "launch.json").read_text())
            self.assertEqual(launch["args"][launch["args"].index("--resume") + 1], self.native)
            self.assertTrue(any(m["role"] == "assistant" for m in self.bridge.messages(self.sid, 100, None)))
            # The original terminal remains live until its own process exits.
            self.assertTrue(self.bridge.session(self.sid)["liveOnTerminal"])
            self.bridge.interrupt(self.sid)  # Only the owned resume runtime stops.
            self.processes = {}
            self.bridge.inspect_session(self.sid, force=True)
            current = self.bridge.session(self.sid)
            self.assertEqual(current["origin"], "app")
            self.assertFalse(current["liveOnTerminal"])
            self.assertNotIn("liveKind", current)

    def test_busy_running_and_waiting_reject_even_confirmed_without_spawn(self):
        self.live(status="busy")
        for state in ("busy", "running", "waiting"):
            with self.subTest(state=state):
                self.registry(state)
                self.assert_blocked("terminal_busy")
                self.assert_blocked("terminal_busy", confirmed=False)

    def test_recent_transcript_overrides_idle_registry_then_expires(self):
        self.live()
        with self.path.open("a") as stream:
            stream.write('{"type":"result","subtype":"success"}\n')
        self.assert_blocked("terminal_busy")
        self.assertEqual(self.bridge.session(self.sid)["state"], "running")
        modified = time.time() - 11
        os.utime(self.path, (modified, modified))
        self.bridge.inspect_session(self.sid, force=True)
        self.assertEqual(self.bridge.session(self.sid)["state"], "finished")
        self.assertEqual(self.prompt(confirmed=True)[0], 202)

    def test_process_identity_alone_does_not_mark_idle_terminal_busy(self):
        session = self.live(registry=False)
        self.assertTrue(session["liveOnTerminal"])
        self.assertEqual((session["status"], session["state"]), ("idle", "idle"))
        self.assert_blocked("session_active", confirmed=False)
        self.assertEqual(self.prompt(confirmed=True)[0], 202)

    def test_busy_after_list_snapshot_is_rechecked(self):
        self.assertEqual(self.live()["state"], "idle")
        self.registry("busy")
        self.assert_blocked("terminal_busy")

    def test_waiting_job_blocks_an_otherwise_idle_terminal(self):
        self.live()
        directory = self.configs[0] / "jobs" / "takeover"
        directory.mkdir(parents=True)
        (directory / "state.json").write_text(json.dumps({
            "sessionId": self.native, "state": "blocked", "needs": "Duyệt tác vụ"}))
        self.assert_blocked("terminal_busy")

    def test_waiting_registry_wins_over_another_idle_process_for_the_same_session(self):
        self.live(status="waiting")
        other = self.pid + 1
        self.processes[other] = dict(self.processes[self.pid])
        (self.configs[0] / "sessions" / (str(other) + ".json")).write_text(json.dumps({
            "pid": other, "procStart": self.started, "sessionId": self.native,
            "status": "idle", "kind": "interactive", "cwd": str(self.work)}))
        self.assert_blocked("terminal_busy")

    def test_busy_during_backend_preparation_is_rechecked_before_spawn_and_acceptance(self):
        self.live()
        files = self.bridge.file_accounts[self.bridge.default_account]
        def new_busy_turn(path):
            self.registry("waiting")
            return False
        with mock.patch.object(files, "orphaned_tools", side_effect=new_busy_turn):
            self.assert_blocked("terminal_busy")

    def test_write_during_backend_preparation_is_rechecked_before_spawn(self):
        self.live()
        files = self.bridge.file_accounts[self.bridge.default_account]
        def new_write(path):
            with path.open("a") as stream:
                stream.write('{"type":"progress"}\n')
            return False
        with mock.patch.object(files, "orphaned_tools", side_effect=new_write):
            self.assert_blocked("terminal_busy")

    def test_headless_keeps_workflow_confirmation_even_when_running(self):
        session = self.live(registry=False, headless=True)
        self.assertEqual(session["liveKind"], "headless")
        self.assert_blocked("session_active", confirmed=False)
        self.assertEqual(self.prompt(confirmed=True)[0], 202)

    def test_accepted_retry_remains_idempotent_when_terminal_becomes_busy(self):
        self.live()
        self.assertEqual(self.prompt(confirmed=True)[0], 202)
        wait_for(lambda: self.bridge.runtimes[self.sid].status == "idle")
        self.registry("busy")
        with mock.patch.object(rc, "ClaudeProcess") as spawn:
            status, result = self.prompt(confirmed=True)
        self.assertEqual(status, 202)
        self.assertTrue(result["duplicate"])
        spawn.assert_not_called()
        self.assertEqual((self.work / "prompts.count").read_text().splitlines(), ["1"])


if __name__ == "__main__":
    unittest.main()
