"""Workflow detection/ownership and lightweight snapshots, in synthetic roots."""
import base64
import http.client
import json
import os
from pathlib import Path
import subprocess
import sys
import threading
import time
import unittest
import uuid
from unittest import mock

from test_bridge import rc, wait_for
import test_multi_account as fixtures


class HeadlessTest(unittest.TestCase):
    setUp = fixtures.MultiAccountTest.setUp
    tearDown = fixtures.MultiAccountTest.tearDown
    open_bridge = fixtures.MultiAccountTest.open_bridge
    stop_bridge = fixtures.MultiAccountTest.stop_bridge
    transcript = fixtures.MultiAccountTest.transcript

    def session_fixture(self, finished=True):
        sid = str(uuid.uuid4())
        path = self.transcript(self.configs[0], sid, age=0)
        if finished:
            with path.open("a") as stream:
                stream.write('{"type":"result","subtype":"success"}\n')
        return sid, path

    def process(self, sid, pid=123, ppid=1, backend="claude", headless=True):
        return {pid: {"ppid": ppid, "started": int(time.time()) - 1,
                      "backend": backend, "headless": headless, "nativeId": sid}}

    def scan(self, rows):
        self.bridge.scan_at = None
        with mock.patch.object(rc, "process_snapshot", return_value=rows):
            self.bridge.refresh_snapshot(refresh=True)

    def value(self, sid):
        with self.bridge.lock:
            return self.bridge.session(sid, check_recovery=False)

    def test_real_named_wrapper_lives_then_finishes_without_disclosing_prompt(self):
        sid, _ = self.session_fixture()
        wrapper = self.work / "fixture" / "claude"
        wrapper.parent.mkdir()
        wrapper.write_text("import sys\nsys.stdin.read()\n")
        marker = "fixture-private-" + uuid.uuid4().hex
        child = subprocess.Popen([sys.executable, str(wrapper), "-p", "--session-id", sid, marker],
                                 cwd=self.work, stdin=subprocess.PIPE)
        try:
            self.open_bridge()
            page = self.bridge.sessions("claude")
            value = next(row for row in page if row["nativeId"] == sid)
            self.assertEqual((value["state"], value["liveKind"], value["liveOnTerminal"], value["origin"]),
                             ("running", "headless", False, "workflow"))
            self.assertNotIn(marker, json.dumps(page))
            self.assertNotIn(marker, json.dumps(self.bridge.processes))
        finally:
            child.stdin.close()  # Keep it alive until inspection has completed, then release via EOF.
            try:
                child.wait(timeout=20)
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=20)
        self.scan({})
        self.bridge.missing_since[value["id"]] = time.monotonic() - 8
        self.assertEqual(self.value(sid)["state"], "finished")
        for path in (self.work / "state").glob("*.log*"):
            self.assertNotIn(marker, path.read_text())

    def test_projection_accepts_only_cli_and_adjacent_identifiers(self):
        sid = str(uuid.uuid4())
        for flag in ("--session-id", "--resume", "-r"):
            value = rc.process_identity("claude -p " + flag + " " + sid + ' "private prompt"')
            self.assertEqual(value, {"backend": "claude", "nativeId": sid, "headless": True})
        self.assertIsNone(rc.process_identity('claude -p "' + sid + '"')["nativeId"])
        self.assertEqual(rc.process_identity("other claude -p --resume " + sid), {})
        self.assertIsNone(rc.process_identity('claude -p "prompt --resume ' + sid + '"')["nativeId"])

    def test_direct_lookup_rejects_non_uuid_and_traversal_without_filesystem_access(self):
        files = rc.ClaudeFiles(self.configs[0] / "projects")
        with mock.patch.object(rc.os, "scandir", side_effect=AssertionError("Untrusted path accessed")):
            for sid in ("../outside", "../" + str(uuid.uuid4()), "not-a-session"):
                self.assertIsNone(files.find(sid))

    def test_parent_child_nearest_session_and_no_parent_field_for_root(self):
        parent, _ = self.session_fixture()
        child, _ = self.session_fixture()
        self.open_bridge()
        rows = {**self.process(parent, 120), 121: {"ppid": 120, "started": int(time.time())},
                **self.process(child, 122, 121)}
        self.scan(rows)
        value = self.value(child)
        self.assertEqual(value["parentSessionId"], self.bridge.default_account + ":" + parent)
        self.assertNotIn("parentSessionId", self.value(parent))
        with mock.patch.object(rc, "process_snapshot", return_value=rows):
            self.bridge.inspect_session(child, force=True)
        self.assertEqual(self.value(child)["parentSessionId"], value["parentSessionId"])

    def test_new_id_requires_unique_cwd_and_transcript_after_start(self):
        sid, path = self.session_fixture()
        self.open_bridge()
        row = self.process(None)
        with mock.patch.object(rc, "process_cwd", return_value=str(self.work)):
            self.scan(row)
            self.assertEqual(self.value(sid)["liveKind"], "headless")
            self.session_fixture()
            self.scan(row)
            self.assertNotIn("liveKind", self.value(sid))
            old = time.time() - 300
            os.utime(path, (old, old))
            self.scan(row)
            self.assertNotIn("liveKind", self.value(sid))

    def test_ps_timeout_or_failure_keeps_recent_unfinished_fallback(self):
        sid, _ = self.session_fixture(finished=False)
        self.open_bridge()
        for failure in (OSError(), subprocess.TimeoutExpired("ps", 2)):
            with mock.patch.object(rc.subprocess, "run", side_effect=failure):
                self.assertEqual(rc.process_snapshot(), {})
                self.assertIsNone(rc.process_cwd(123))
        self.scan({})
        self.assertEqual(self.value(sid)["state"], "running")
        self.assertNotIn("liveKind", self.value(sid))

    def test_new_ids_in_different_cwds_match_independently_but_shared_cwd_is_ambiguous(self):
        first, _ = self.session_fixture()
        second = str(uuid.uuid4())
        other = str(self.work / "other-project")
        self.transcript(self.configs[0], second, directory=other, age=0)
        self.open_bridge()
        rows = {**self.process(None), **self.process(None, pid=124)}
        with mock.patch.object(rc, "process_cwd", side_effect=lambda pid: str(self.work) if pid == 123 else other):
            self.scan(rows)
        for sid in (first, second):
            self.assertEqual(self.value(sid)["liveKind"], "headless")
        with mock.patch.object(rc, "process_cwd", return_value=str(self.work)):
            self.scan(rows)
        self.assertNotIn("liveKind", self.value(first))

    def test_recent_normal_result_is_finished_even_with_empty_interactive_registry(self):
        sid, _ = self.session_fixture()
        (self.configs[0] / "sessions").mkdir()
        self.open_bridge()
        self.scan({})
        self.assertEqual(self.value(sid)["state"], "finished")

    def app_runtime(self, status):
        self.open_bridge()
        session = self.bridge.create({"backend": "claude", "directory": str(self.work)})
        runtime = mock.Mock(status=status, process=mock.Mock(pid=200), stopping=False)
        runtime.process.poll.return_value = None
        self.bridge.runtimes[session["id"]] = runtime
        self.addCleanup(lambda: self.bridge and self.bridge.runtimes.clear())
        return session, runtime

    def test_app_busy_and_descendants_are_excluded(self):
        session, _ = self.app_runtime("busy")
        self.scan({**self.process(session["nativeId"], 200), **self.process(session["nativeId"], 201, 200)})
        value = self.value(session["id"])
        self.assertEqual((value["state"], value["origin"]), ("running", "app"))
        self.assertNotIn("liveKind", value)
        with self.bridge.lock, self.assertRaises(rc.ApiError) as error:
            self.bridge._prompt(value, {}, "p", "fixture", None, [])
        self.assertEqual(error.exception.code, "session_busy")

    def test_app_idle_retained_process_does_not_confirm_or_become_headless(self):
        session, runtime = self.app_runtime("idle")
        self.scan(self.process(session["nativeId"], 200))
        value = self.value(session["id"])
        self.assertEqual((value["state"], value["origin"]), ("idle", "app"))
        self.assertNotIn("liveKind", value)
        with mock.patch.object(self.bridge, "inspect_session"), mock.patch.object(
                self.bridge, "native_session", return_value=None), self.bridge.lock:
            # Stop at backend setup after the ownership guard; no CLI is started.
            runtime.auth_signature = self.bridge.account_credentials(self.bridge.default_account).signature("claude")
            runtime.model = None
            runtime.process.poll.return_value = None
            receipt = self.bridge._prompt(value, {}, "p", "fixture", None, [])
        self.assertTrue(receipt["accepted"])

    def test_workflow_resumes_app_session_requires_confirmation_and_preserves_origin(self):
        session, runtime = self.app_runtime("idle")
        self.scan({**self.process(session["nativeId"], 200), **self.process(session["nativeId"], 300)})
        value = self.value(session["id"])
        self.assertEqual((value["state"], value["liveKind"], value["origin"]), ("running", "headless", "app"))
        with self.bridge.lock, self.assertRaises(rc.ApiError) as error:
            self.bridge._prompt(value, {}, "p", "fixture", None, [])
        self.assertEqual(error.exception.code, "session_active")
        self.assertIn("workflow", error.exception.message)
        runtime.auth_signature = self.bridge.account_credentials(self.bridge.default_account).signature("claude")
        runtime.model = None
        runtime.process.poll.return_value = None
        with self.bridge.lock:
            self.assertTrue(self.bridge._prompt(value, {"confirmActive": True}, "p", "fixture", None, [])["accepted"])

    def test_restarted_bridge_treats_orphan_as_headless_without_signals(self):
        sid, _ = self.session_fixture()
        self.open_bridge()
        self.stop_bridge()
        self.open_bridge()
        with mock.patch.object(rc.os, "kill", side_effect=AssertionError("Sent a signal")):
            self.scan(self.process(sid))
            self.assertEqual(self.value(sid)["liveKind"], "headless")

    def test_handoff_gap_does_not_flash_finished(self):
        sid, _ = self.session_fixture()
        self.open_bridge()
        self.scan(self.process(sid))
        value = self.value(sid)
        self.scan({})
        self.assertEqual(self.value(sid)["state"], "running")
        self.scan(self.process(sid, 124))
        self.assertEqual(self.value(sid)["state"], "running")
        self.assertNotIn(value["id"], self.bridge.missing_since)

    def test_interactive_registry_still_overrides_weak_fallback(self):
        sid, path = self.session_fixture()
        os.utime(path, (time.time() - 20, time.time() - 20))
        directory = self.configs[0] / "sessions"
        directory.mkdir()
        started = int(time.time()) - 1
        (directory / "123.json").write_text(json.dumps({"pid": 123, "sessionId": sid, "procStart": started,
            "status": "idle", "kind": "interactive", "cwd": str(self.work)}))
        self.open_bridge()
        self.scan(self.process(sid, headless=False))
        value = self.value(sid)
        self.assertEqual((value["state"], value["liveOnTerminal"], value["liveKind"]), ("finished", True, "interactive"))

    def test_registered_headless_worker_is_not_taken_for_the_session_writing_in_its_cwd(self):
        # A cook phase runs `claude -p` in the task's directory while the task session keeps
        # writing its transcript there. The registry names the worker's own session, so the
        # same-cwd guess must not turn it into the task session.
        task, _ = self.session_fixture(finished=False)
        worker = str(uuid.uuid4())
        directory = self.configs[0] / "sessions"
        directory.mkdir()
        started = int(time.time()) - 1
        (directory / "123.json").write_text(json.dumps({"pid": 123, "sessionId": worker, "procStart": started,
            "status": "busy", "kind": "interactive", "entrypoint": "sdk-cli", "cwd": str(self.work)}))
        self.open_bridge()
        rows = {**self.process(None, 123), **self.process(task, 124, headless=False)}
        environment = {123: {"CLAUDE_CODE_SESSION_ID": task}}
        self.bridge.scan_at = None
        with mock.patch.object(rc, "process_snapshot", return_value=rows), \
                mock.patch.object(rc, "process_cwd", return_value=str(self.work)), \
                mock.patch.object(rc, "process_environments", return_value=environment):
            self.bridge.refresh_snapshot(refresh=True)
        self.assertNotEqual(self.value(task).get("liveKind"), "headless")
        self.assertIn(self.bridge.default_account + ":" + worker, self.bridge.background_suppressed |
                      {self.bridge.session_id(worker)})
        self.assertEqual(1, self.bridge.background_work_value(self.bridge.session_id(task))["count"])
        # Opening one session re-reads only that session's signals; it must not wipe the
        # grouping the full scan found for every other process.
        with mock.patch.object(rc, "process_snapshot", return_value=rows), \
                mock.patch.object(rc, "process_cwd", return_value=str(self.work)), \
                mock.patch.object(rc, "process_environments", return_value=environment):
            self.bridge.inspect_session(task, force=True)
        self.assertIn(self.bridge.session_id(worker), self.bridge.background_suppressed)
        self.assertEqual(1, self.bridge.background_work_value(self.bridge.session_id(task))["count"])

    def test_regular_http_reads_snapshot_header_without_process_agy_or_directory_scan(self):
        self.session_fixture()
        self.open_bridge()
        self.scan({})
        with mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("ps")), mock.patch.object(
                self.bridge.agy, "conversation_statuses", side_effect=AssertionError("agy")), mock.patch.object(
                rc.os, "scandir", side_effect=AssertionError("directory scan")):
            for _ in range(2):
                connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=3)
                connection.request("GET", "/sessions?backend=claude", headers={
                    "Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode()})
                response = connection.getresponse()
                self.assertEqual(response.status, 200)
                self.assertEqual(response.getheader("X-RC-Scanned-At"), self.bridge.scanned_at)
                self.assertEqual(len(json.loads(response.read())), 1)
                connection.close()

    def test_refresh_coalesces_throttles_and_timer_is_one_five_minute_tick(self):
        self.open_bridge()
        entered, release = threading.Event(), threading.Event()
        def probe():
            entered.set()
            if not release.wait(20):
                raise AssertionError("Snapshot probe was not released")
            return {}
        with mock.patch.object(rc, "process_snapshot", side_effect=probe) as ps:
            workers = [threading.Thread(target=lambda: self.bridge.refresh_snapshot(True)) for _ in range(4)]
            for worker in workers:
                worker.start()
            try:
                self.assertTrue(entered.wait(20), "Snapshot probe did not start")
                self.assertTrue(self.bridge.lock.acquire(timeout=5), "Snapshot probe held the common lock")
                self.bridge.lock.release()
            finally:
                release.set()
            for worker in workers:
                worker.join(20)
                self.assertFalse(worker.is_alive())
            self.assertEqual(ps.call_count, 1)
            self.bridge.refresh_snapshot(True)
            self.assertEqual(ps.call_count, 1)
            self.bridge.scan_at -= 3.01
            self.bridge.refresh_snapshot(True)
            self.assertEqual(ps.call_count, 2)
        self.assertEqual(self.bridge.scan_interval, 300)
        scanner = object.__new__(rc.Bridge)
        scanner.scan_interval = self.bridge.scan_interval
        scanner.closed = threading.Event()
        scanner.archive_batches = scanner.archive_input = None
        scanner._archive_tick = mock.Mock()
        scanner.refresh_snapshot = mock.Mock(side_effect=lambda **_: scanner.closed.set())
        scanner.scan_wake = mock.Mock()
        real_clock = rc.time
        caller = threading.get_ident()
        ticks = iter((0, 0, 300, 300))
        clock = mock.Mock(wraps=real_clock)
        clock.monotonic.side_effect = lambda: next(ticks) if threading.get_ident() == caller else real_clock.monotonic()
        with mock.patch.object(rc, "time", clock):
            scanner._scan_tick()
        scanner.scan_wake.wait.assert_called_once_with(300)
        scanner.refresh_snapshot.assert_called_once_with(refresh=True)

    def test_agy_and_opencode_run_use_process_signals_and_server_fallback(self):
        self.open_bridge()
        sid = str(uuid.uuid4())
        self.bridge.agy.native = [{"sessionId": sid, "cwd": str(self.work), "title": "Fixture"}]
        with mock.patch.object(self.bridge.agy, "list_native", return_value=self.bridge.agy.native):
            self.scan({**self.process(sid, backend="antigravity"),
                       **self.process("ses_fixture", pid=124, ppid=123, backend="opencode")})
        self.assertEqual(self.value("agy:" + sid)["liveKind"], "headless")
        row = self.bridge.session_page("opencode")[0][0]
        self.assertEqual((row["id"], row["state"], row["parentSessionId"]),
                         ("ses_fixture", "running", "antigravity:agy:" + sid))
        self.assertIsNone(rc.process_identity("opencode run --continue prompt")["nativeId"])


if __name__ == "__main__":
    unittest.main()
