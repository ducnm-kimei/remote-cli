import base64
import http.client
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
import uuid
from unittest import mock

from test_bridge import ROOT, rc, wait_for


class BridgeCase(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="h-", dir=ROOT / "bridge")
        self.work = Path(self.temp.name)
        self.repo = self.work / "r"
        self.repo.mkdir()
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        self.home = self.work / "h"
        for name in (".claude", ".claude-other"):
            (self.home / name / "projects").mkdir(parents=True)
        self.fake = self.work / "claude"
        self.fake.write_text((ROOT / "bridge/tests/fake_handoff_claude.py").read_text().replace(
            "#!/usr/bin/env python3", "#!" + sys.executable, 1))
        self.fake.chmod(0o700)
        self.clock = 1700000000.0
        self.bridge = None
        self.server = None
        self.open_bridge()

    def open_bridge(self):
        self.bridge = rc.Bridge("fixture", state=self.work / "s", home=self.home, alias_output="",
                                binary=str(self.fake), agy_binary=False, auto_archive_minutes=0,
                                clock=lambda: self.clock, resume_poll_seconds=0)
        self.server = rc.BridgeHTTPServer(0, self.bridge)
        self.thread = threading.Thread(target=lambda: self.server.serve_forever(poll_interval=0.01), daemon=True)
        self.thread.start()

    def stop_bridge(self):
        if self.server:
            self.server.shutdown()
            self.server.server_close()
            self.thread.join(timeout=3)
            self.server = None
        if self.bridge:
            self.bridge.close()
            self.bridge = None

    def tearDown(self):
        self.stop_bridge()
        self.temp.cleanup()

    def restart(self):
        self.stop_bridge()
        self.open_bridge()

    def request(self, method, path, body=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=10)
        try:
            connection.request(method, path, body=json.dumps(body) if body is not None else None,
                               headers={"Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode()})
            response = connection.getresponse()
            return response.status, json.loads(response.read())
        finally:
            connection.close()

    def create(self):
        return self.bridge.create({"backend": "claude", "directory": str(self.repo)})["id"]

    def send(self, sid, text, pid="p"):
        self.bridge.prompt(sid, {"id": pid, "text": text})
        wait_for(lambda: self.bridge.runtimes[sid].status != "busy")


class UsageLimitTest(BridgeCase):
    def test_contract_fixtures(self):
        fixtures = json.loads((ROOT / "bridge/tests/fixtures/usage_limit_contract.json").read_text())
        for fixture in fixtures:
            with self.subTest(fixture["name"]):
                result = rc.usage_limit(fixture["input"])
                self.assertEqual(result["code"], "usage_limit")
                self.assertEqual(result["resetsAt"], fixture["reset"])
                self.assertEqual(result["scope"], fixture["scope"])
                self.assertEqual(result.get("warning", False), fixture.get("warning", False))

    def test_auth_overload_network_and_quoted_assistant_are_not_limits(self):
        for value in ("HTTP 401 invalid API key", "HTTP 529 overloaded_error", "ECONNRESET", "429 too many requests",
                      {"type": "assistant", "message": {"content": "usage limit reached|1893456000"}},
                      {"type": "result", "is_error": True, "errors": ["HTTP 529 usage limit reached"]}):
            self.assertIsNone(rc.usage_limit(value))
        self.assertIsNone(rc.usage_limit("usage limit reached|1893456000", "antigravity"))
        self.assertFalse(self.request("GET", "/info?auth=false")[1]["backends"][1]["usageLimit"]["supported"])

    def test_real_pipe_result_event_and_stderr_stop_session_and_persist_error(self):
        for mode in ("limit-result", "limit-event", "limit-stderr"):
            with self.subTest(mode):
                sid = self.create()
                self.send(sid, mode)
                session = self.bridge.session(sid)
                self.assertEqual(session["state"], "stopped")
                self.assertEqual(session["error"]["code"], "usage_limit")
                self.assertEqual(session["error"]["resetsAt"], "2030-01-01T00:00:00.000000Z")
                self.restart()
                self.assertEqual(self.bridge.session(sid)["error"], session["error"])

    def test_account_limit_survives_restart_expires_and_emits_only_on_change(self):
        aid = self.bridge.default_account
        listener = self.bridge.bus.subscribe()
        error = rc.usage_limit("usage limit reached|1893456000")
        self.bridge.set_account_limit(aid, error)
        self.bridge.set_account_limit(aid, error)
        event = listener.get_nowait()
        self.assertEqual(event["type"], "account.limit")
        self.assertTrue(event["data"]["limit"]["blocked"])
        self.assertTrue(listener.empty())
        self.restart()
        accounts = self.request("GET", "/accounts?auth=false")[1]
        self.assertTrue(next(a for a in accounts if a["id"] == aid)["limit"]["blocked"])
        self.assertFalse(next(a for a in accounts if a["id"] != aid)["limit"]["blocked"])
        listener = self.bridge.bus.subscribe()
        self.clock = 1893456001
        info = self.request("GET", "/info?auth=false")[1]
        self.assertFalse(next(a for a in info["backends"][0]["accounts"] if a["id"] == aid)["limit"]["blocked"])
        self.assertEqual(listener.get_nowait()["data"]["limit"]["blocked"], False)

    def test_success_clears_block_and_allowed_warning_does_not_stop(self):
        sid = self.create()
        self.send(sid, "limit-result")
        aid = self.bridge.default_account
        self.assertTrue(self.bridge.account_limit(aid)["blocked"])
        self.send(sid, "pong", "next")
        self.assertFalse(self.bridge.account_limit(aid)["blocked"])
        self.assertNotIn("error", self.bridge.session(sid))
        self.send(sid, "warning", "warning")
        self.assertEqual(self.bridge.session(sid)["state"], "finished")
        self.assertTrue(self.bridge.account_limit(aid)["warning"])
        self.assertFalse(self.bridge.account_limit(aid)["blocked"])

    def test_native_terminal_limit_is_exposed_and_registered_without_running_cli(self):
        native = str(uuid.uuid4())
        project = self.home / ".claude/projects/project"
        project.mkdir()
        path = project / (native + ".jsonl")
        rows = [{"type": "user", "uuid": "user", "cwd": str(self.repo), "message": {"content": "Continue"}},
                {"type": "result", "is_error": True, "result": "usage limit reached|1893456000"}]
        path.write_text("".join(json.dumps(row) + "\n" for row in rows))
        os.utime(path, (self.clock, self.clock))
        session = self.bridge.session(self.bridge.default_account + ":" + native)
        self.assertEqual(session["error"]["code"], "usage_limit")
        self.assertEqual(session["state"], "stopped")
        self.assertTrue(self.bridge.account_limit(self.bridge.default_account)["blocked"])


class ResumeTest(BridgeCase):
    def schedule(self, sid, seconds=5):
        return self.bridge.schedule_resume(sid, {"at": rc.timestamp(self.clock + seconds), "prompt": "Continue exactly"})

    def count(self):
        path = self.work / "prompt-count"
        return len(path.read_text().splitlines()) if path.exists() else 0

    def test_due_once_after_restart_and_cancel_and_replace(self):
        sid = self.create()
        self.schedule(sid)
        self.restart()
        self.bridge.run_due_resumes()
        self.assertEqual(self.count(), 0)
        self.clock += 6
        self.bridge.run_due_resumes()
        wait_for(lambda: self.count() == 1)
        self.bridge.run_due_resumes()
        self.restart()
        self.bridge.run_due_resumes()
        self.assertEqual(self.count(), 1)
        first = self.schedule(sid)
        second = self.schedule(sid)
        self.assertNotEqual(first["id"], second["id"])
        self.assertEqual(self.request("DELETE", "/sessions/" + sid + "/resume-at")[0], 200)
        self.clock += 10
        self.bridge.run_due_resumes()
        self.assertEqual(self.count(), 1)

    def test_limit_requeues_at_new_until_at_most_three_times(self):
        sid = self.create()
        self.schedule(sid, 0)
        aid = self.bridge.default_account
        for retry in range(3):
            until = self.clock + 100
            self.bridge.set_account_limit(aid, {"resetsAt": rc.timestamp(until), "scope": "weekly"})
            self.bridge.run_due_resumes()
            with self.bridge.lock:
                row = self.bridge.db.execute("SELECT at,retries,state FROM resume_jobs WHERE session=?", (sid,)).fetchone()
            self.assertEqual(row, (until, retry + 1, "pending"))
            self.clock = until
        self.bridge.set_account_limit(aid, {"resetsAt": rc.timestamp(self.clock + 100), "scope": "weekly"})
        listener = self.bridge.bus.subscribe()
        self.bridge.run_due_resumes()
        self.assertEqual(listener.get_nowait()["type"], "session.resume_failed")
        self.assertEqual(self.count(), 0)
        self.clock += 1000
        self.bridge.run_due_resumes()
        self.assertEqual(self.count(), 0)

    def test_unknown_reset_requeues_and_reset_sends_when_unblocked(self):
        sid = self.create()
        self.schedule(sid, 0)
        self.bridge.set_account_limit(self.bridge.default_account, {"resetsAt": None, "scope": "unknown"})
        self.bridge.run_due_resumes()
        self.clock += 60
        self.bridge.set_account_limit(self.bridge.default_account, None)
        self.bridge.run_due_resumes()
        wait_for(lambda: self.count() == 1)

    def test_restart_between_acceptance_and_job_update_never_resends(self):
        sid = self.create()
        job = self.schedule(sid, 0)
        self.send(sid, "Continue exactly", job["id"])
        with self.bridge.lock:
            self.bridge.db.execute("UPDATE resume_jobs SET state='sending' WHERE session=?", (sid,))
            self.bridge.db.commit()
        self.restart()
        self.bridge.run_due_resumes()
        self.assertEqual(self.count(), 1)

    def test_timer_works_without_http_client(self):
        sid = self.create()
        self.schedule(sid, 0)
        self.bridge.resume_poll_seconds = 0.01
        timer = threading.Thread(target=self.bridge._resume_tick, daemon=True)
        timer.start()
        wait_for(lambda: self.count() == 1)
        self.stop_bridge()
        timer.join(timeout=3)
        self.assertFalse(timer.is_alive())

    def test_resume_endpoint_validates_time(self):
        sid = self.create()
        endpoint = "/sessions/" + sid + "/resume-at"
        self.assertEqual(self.request("POST", endpoint, {"at": "2030-01-01T01:00:00", "prompt": "x"})[0], 400)
        self.assertEqual(self.request("POST", endpoint, {"at": rc.timestamp(self.clock + 10), "prompt": "x"})[0], 200)


if __name__ == "__main__":
    unittest.main()
