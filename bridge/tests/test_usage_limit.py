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

from test_bridge import ROOT, rc, wait_for, lock_database

LIMIT_FIXTURES = json.loads((ROOT / "bridge/tests/fixtures/usage_limit_contract.json").read_text())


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
        lock_database(self)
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
    def send_frame(self, sid, frame):
        (self.work / "stdout-frame.json").write_text(json.dumps(frame, ensure_ascii=False))
        self.send(sid, "fixture-frame")

    def test_contract_fixtures(self):
        self.assertEqual(len([f for f in LIMIT_FIXTURES if f["source"] == "capture"]), 3)
        for fixture in LIMIT_FIXTURES:
            with self.subTest(fixture["name"]):
                self.assertIn(fixture["source"], ("capture", "synthetic"))
                result = rc.usage_limit(fixture["input"], at=rc.timestamp_seconds(fixture.get("at")) or self.clock)
                self.assertEqual(result["code"], "usage_limit")
                self.assertEqual(result["resetsAt"], fixture["reset"])
                self.assertEqual(result["scope"], fixture["scope"])
                self.assertEqual(result.get("warning", False), fixture.get("warning", False))

    def test_captured_markers_primary_metadata_and_quota_fallback(self):
        capture = LIMIT_FIXTURES[0]
        expected = rc.usage_limit(capture["input"])
        # The explicit API marker is sufficient even without text/error flags.
        bare = {"type": "assistant", "apiError": "usage_limit_reached",
                "apiErrorParams": capture["input"]["apiErrorParams"]}
        self.assertEqual(rc.usage_limit(bare), expected)
        frame = json.loads(json.dumps(capture["input"]))
        frame.pop("apiError")
        self.assertEqual(rc.usage_limit(frame), expected)  # rate_limit + rejected
        frame["apiErrorParams"]["rate_limit_info"]["status"] = "allowed"
        frame["message"] = {}
        frame["apiErrorParams"].pop("plan_limit_line")
        self.assertIsNone(rc.usage_limit(frame))
        quota_only = {"type": "assistant", "apiError": "usage_limit_reached", "quotaLimits": capture["input"]["quotaLimits"]}
        self.assertEqual(rc.usage_limit(quota_only), expected)
        frame = json.loads(json.dumps(capture["input"]))
        frame["quotaLimits"].update(resetsAt=1893456000, rateLimitType="seven_day")
        # Even an expired explicit epoch wins over quota/text/future clock.
        self.assertEqual(rc.usage_limit(frame, at=1893456001), expected)
        for reset in (1796212800000, "2026-12-02T19:00:00+07:00"):
            bare["apiErrorParams"] = {"rate_limit_info": {"resetsAt": reset, "rateLimitType": "five_hour"}}
            self.assertEqual(rc.usage_limit(bare), expected)
        bare["apiErrorParams"]["rate_limit_info"]["rateLimitType"] = "seven_day_opus_extra"
        self.assertEqual(rc.usage_limit(bare)["scope"], "opus")

    def test_text_reset_uses_printed_timezone_and_strictly_next_occurrence(self):
        reference = rc.timestamp_seconds("2026-12-02T10:00:00Z")
        cases = (("7pm", reference, "2026-12-02T12:00:00.000000Z"),
                 ("6am", reference, "2026-12-02T23:00:00.000000Z"),
                 ("11:30pm", reference, "2026-12-02T16:30:00.000000Z"),
                 ("12:40pm", reference, "2026-12-03T05:40:00.000000Z"),
                 ("12am", reference, "2026-12-02T17:00:00.000000Z"),
                 ("12pm", reference, "2026-12-03T05:00:00.000000Z"),
                 ("7pm", rc.timestamp_seconds("2026-12-02T12:00:00Z"), "2026-12-03T12:00:00.000000Z"),
                 ("7pm", rc.timestamp_seconds("2026-12-02T13:00:00Z"), "2026-12-03T12:00:00.000000Z"))
        for clock, at, expected in cases:
            with self.subTest(clock=clock, at=at):
                result = rc.usage_limit("You've hit your 5-hour limit · resets " + clock + " (Asia/Saigon)", at=at)
                self.assertEqual(result["resetsAt"], expected)
                self.assertGreater(rc.timestamp_seconds(result["resetsAt"]), at)
                self.assertEqual(result["scope"], "five_hour")
        with mock.patch.object(rc.time, "time", return_value=reference):
            self.assertEqual(rc.usage_limit("You've hit your 5-hour limit · resets 7pm (Asia/Saigon)")["resetsAt"], cases[0][2])

    def test_text_reset_unknown_or_missing_timezone_and_unavailable_zoneinfo(self):
        for text in ("resets 7pm (Not/A_Timezone)", "resets 7pm", "resets 13pm (Asia/Saigon)",
                     "resets 11:75pm (Asia/Saigon)", "resets 2026-12-02T19:00:00"):
            with self.subTest(text):
                self.assertIsNone(rc.usage_limit("You've hit your 5-hour limit · " + text)["resetsAt"])
        with mock.patch.object(rc, "ZoneInfo", None):
            self.assertIsNone(rc.usage_limit(LIMIT_FIXTURES[2]["input"])["resetsAt"])
            self.assertEqual(rc.usage_limit(LIMIT_FIXTURES[0]["input"])["resetsAt"], LIMIT_FIXTURES[0]["reset"])

    def test_result_and_errors_accept_capture_text_with_and_without_epoch(self):
        for capture in LIMIT_FIXTURES[:2]:
            text = capture["input"]["message"]["content"][0]["text"]
            for key in ("result", "errors"):
                for with_epoch in (False, True):
                    with self.subTest(capture=capture["name"], field=key, epoch=with_epoch):
                        frame = {"type": "result", "is_error": True, key: [text] if key == "errors" else text}
                        if with_epoch:
                            frame["apiErrorParams"] = capture["input"]["apiErrorParams"]
                        result = rc.usage_limit(frame, at=rc.timestamp_seconds(capture["at"]))
                        expected = capture["reset"] if with_epoch or capture["scope"] == "five_hour" else "2026-12-02T23:00:00.000000Z"
                        self.assertEqual(result["resetsAt"], expected)
                        self.assertEqual(result["scope"], capture["scope"])
        for descriptor, scope in (("5-hour", "five_hour"), ("five-hour", "five_hour"),
                                  ("weekly", "weekly"), ("7-day", "weekly"), ("seven-day", "weekly"), ("opus", "opus")):
            self.assertEqual(rc.usage_limit("You've hit your " + descriptor + " limit · resets 7pm")["scope"], scope)

    def test_auth_overload_network_and_quoted_assistant_are_not_limits(self):
        for value in ("HTTP 401 invalid API key", "HTTP 529 overloaded_error", "ECONNRESET", "429 too many requests",
                      {"type": "assistant", "message": {"content": "usage limit reached|1893456000"}},
                      {"type": "assistant", "message": LIMIT_FIXTURES[0]["input"]["message"]},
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

    def test_captured_stdout_stops_session_blocks_account_and_emits_sse(self):
        for capture in (f for f in LIMIT_FIXTURES if f["source"] == "capture"):
            with self.subTest(capture["name"]):
                self.clock = rc.timestamp_seconds(capture["at"])
                aid = self.bridge.default_account
                self.bridge.set_account_limit(aid, None)
                listener = self.bridge.bus.subscribe()
                sid = self.create()
                self.send_frame(sid, capture["input"])
                session = self.request("GET", "/sessions/" + sid)[1]
                self.assertEqual(session["state"], "stopped")
                self.assertEqual(session["error"]["code"], "usage_limit")
                self.assertEqual(session["error"]["resetsAt"], capture["reset"])
                self.assertEqual(session["error"]["scope"], capture["scope"])
                expected = {"blocked": True, "until": capture["reset"], "scope": capture["scope"]}
                accounts = self.request("GET", "/accounts?auth=false")[1]
                self.assertEqual(next(a for a in accounts if a["id"] == aid)["limit"], expected)
                events = []
                while not listener.empty():
                    events.append(listener.get_nowait())
                self.assertEqual([e["data"] for e in events if e["type"] == "account.limit"], [{"account": aid, "limit": expected}])
                self.assertTrue(any(e["type"] == "session.error" and e["data"]["code"] == "usage_limit" for e in events))
                self.restart()
                self.assertEqual(self.bridge.session(sid)["error"], session["error"])
                self.assertEqual(self.bridge.account_limit(aid), expected)

    def test_stdout_auth_529_and_generic_429_never_block_account(self):
        frames = [{"type": "assistant", "isApiErrorMessage": True, "error": kind,
                   "message": {"content": [{"type": "text", "text": text}]}}
                  for kind, text in (("authentication_error", "API Error: 401 invalid API key"),
                                     ("overloaded_error", "API Error: 529 overloaded_error"),
                                     ("rate_limit", "API Error: 429 too many requests per minute"))]
        for frame in frames:
            with self.subTest(frame["error"]):
                self.assertIsNone(rc.usage_limit(frame))
                listener = self.bridge.bus.subscribe()
                sid = self.create()
                self.send_frame(sid, frame)
                session = self.bridge.session(sid)
                self.assertEqual(session["state"], "stopped")
                self.assertNotEqual(session.get("error", {}).get("code"), "usage_limit")
                self.assertFalse(self.bridge.account_limit(self.bridge.default_account)["blocked"])
                while not listener.empty():
                    event = listener.get_nowait()
                    self.assertNotEqual(event["type"], "account.limit")
                    if event["type"] == "session.error":
                        self.assertNotEqual(event["data"]["code"], "usage_limit")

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

    def test_native_capture_uses_only_existing_tail_read_and_replaces_old_metadata_cache(self):
        capture = LIMIT_FIXTURES[1]
        self.clock = rc.timestamp_seconds(capture["at"])
        aid = next(a for a in self.bridge.accounts if a != self.bridge.default_account)
        native = str(uuid.uuid4())
        project = Path(self.bridge.accounts[aid]["configDir"]) / "projects/project"
        project.mkdir()
        path = project / (native + ".jsonl")
        user = {"type": "user", "uuid": "user", "cwd": str(self.repo), "message": {"content": "Continue"}}
        filler = json.dumps({"type": "progress", "data": "x" * 1000}) + "\n"
        path.write_text(json.dumps(user) + "\n" + filler * 100 + json.dumps(capture["input"]) + "\n")
        os.utime(path, (self.clock, self.clock))
        info = path.stat()
        with self.bridge.lock:
            self.bridge.db.execute("INSERT INTO claude_metadata VALUES (?,?,?,?,?)", (
                str(path), info.st_mtime_ns, info.st_size, str(self.repo),
                json.dumps({"metadataVersion": 6, "origin": "terminal", "state": "idle"})))
            self.bridge.db.commit()
        self.bridge.set_account_limit(aid, {"warning": True, "resetsAt": capture["reset"], "scope": "weekly"})
        original_open, reads, opens = Path.open, [], []
        def tracked(target, *args, **kwargs):
            stream = original_open(target, *args, **kwargs)
            if target == path:
                opens.append(target)
                read = stream.read
                def read_window(size=-1):
                    reads.append(size)
                    return read(size)
                stream.read = read_window
            return stream
        with mock.patch.object(Path, "open", tracked), self.bridge.lock:
            session = self.bridge.session(aid + ":" + native, check_recovery=False)
        self.assertEqual(opens, [path])
        self.assertEqual(reads, [16384, 16384])
        self.assertEqual(session["state"], "stopped")
        self.assertEqual(session["error"]["resetsAt"], capture["reset"])
        self.assertEqual(self.bridge.account_limit(aid), {"blocked": True, "until": capture["reset"], "scope": "weekly"})
        self.assertFalse(self.bridge.account_limit(self.bridge.default_account)["blocked"])
        def cached_only(target, *args, **kwargs):
            if target == path:
                raise AssertionError("Reopened native transcript instead of reusing metadata")
            return original_open(target, *args, **kwargs)
        self.restart()
        with mock.patch.object(Path, "open", cached_only), self.bridge.lock:
            self.assertEqual(self.bridge.session(aid + ":" + native, check_recovery=False)["error"], session["error"])
        self.assertEqual(self.bridge.account_limit(aid)["until"], capture["reset"])

    def test_expired_terminal_epoch_or_text_capture_does_not_relock_account(self):
        project = self.home / ".claude/projects/project"
        project.mkdir()
        reference = rc.timestamp_seconds(LIMIT_FIXTURES[0]["at"])
        self.clock = rc.timestamp_seconds(LIMIT_FIXTURES[0]["reset"]) + 86400
        for capture in (LIMIT_FIXTURES[0], LIMIT_FIXTURES[2]):
            with self.subTest(capture["name"]):
                native = str(uuid.uuid4())
                path = project / (native + ".jsonl")
                user = {"type": "user", "uuid": "user", "cwd": str(self.repo), "message": {"content": "Continue"}}
                path.write_text(json.dumps(user) + "\n" + json.dumps(capture["input"]) + "\n")
                os.utime(path, (reference, reference))
                with self.bridge.lock:
                    session = self.bridge.session(self.bridge.default_account + ":" + native, check_recovery=False)
                self.assertEqual(session["error"]["resetsAt"], capture["reset"])
                self.assertFalse(self.bridge.account_limit(self.bridge.default_account)["blocked"])

    def test_successful_terminal_turn_after_capture_clears_tail_limit_evidence(self):
        capture = LIMIT_FIXTURES[0]
        self.clock = rc.timestamp_seconds(capture["at"])
        native = str(uuid.uuid4())
        project = self.home / ".claude/projects/project"
        project.mkdir()
        path = project / (native + ".jsonl")
        rows = [{"type": "user", "uuid": "user", "cwd": str(self.repo), "message": {"content": "Continue"}},
                capture["input"], {"type": "result", "is_error": False, "result": "success"}]
        path.write_text("".join(json.dumps(row) + "\n" for row in rows))
        os.utime(path, (self.clock, self.clock))
        with self.bridge.lock:
            session = self.bridge.session(self.bridge.default_account + ":" + native, check_recovery=False)
        self.assertNotIn("error", session)
        self.assertFalse(self.bridge.account_limit(self.bridge.default_account)["blocked"])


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

    def test_delete_dispatch_keeps_account_hide_and_resume_cancellation_independent(self):
        sid = self.create()
        aid = next(a for a in self.bridge.accounts if a != self.bridge.default_account)
        job = self.schedule(sid)
        self.assertEqual(self.request("DELETE", "/accounts/" + aid)[0], 200)
        with self.bridge.lock:
            self.assertEqual(self.bridge.db.execute("SELECT prompt_id FROM resume_jobs WHERE session=?", (sid,)).fetchone(),
                             (job["id"],))
        endpoint = "/sessions/" + sid + "/resume-at"
        self.assertEqual(self.request("DELETE", endpoint), (200, {"ok": True}))
        self.assertEqual(self.request("DELETE", endpoint), (200, {"ok": True}))
        self.assertTrue(self.bridge.accounts[aid]["hidden"])
        self.assertEqual(self.request("DELETE", "/sessions/" + sid)[0], 404)
        self.restart()
        self.clock += 10
        self.bridge.run_due_resumes()
        with self.bridge.lock:
            self.assertIsNone(self.bridge.db.execute("SELECT 1 FROM resume_jobs WHERE session=?", (sid,)).fetchone())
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
