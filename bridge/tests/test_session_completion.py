"""Only verified generated sessions may archive after successful completion."""
import base64
import http.client
import json
import os
from pathlib import Path
import sys
import threading
import unittest
from unittest import mock

import test_bridge as bridge_tests
import test_auto_archive as archive_tests
import test_antigravity as agy_tests

rc, wait_for = bridge_tests.rc, bridge_tests.wait_for


class ProcessIdentityTest(unittest.TestCase):
    def test_linux_ticks_and_pid_reuse_and_legacy_epoch(self):
        with mock.patch.object(rc.sys, "platform", "linux"), mock.patch.object(
                rc, "process_start_ticks", return_value=166360918):
            self.assertTrue(rc.matches_process_start(143330, "166360918", 1796573122))
            self.assertFalse(rc.matches_process_start(143330, "166360917", 1796573122))
            self.assertFalse(rc.matches_process_start(143330, "166360918", None))
            for value in (1796573122, "1796573122", 1796573122000):
                self.assertTrue(rc.matches_process_start(143330, value, 1796573122))

    def test_macos_utc_local_seconds_and_milliseconds(self):
        actual = 1796573122
        utc = rc.datetime.datetime.fromtimestamp(actual, rc.datetime.timezone.utc)
        local = rc.datetime.datetime.fromtimestamp(actual)
        values = (actual, actual * 1000, utc.isoformat(),
                  utc.strftime("%a %b %d %H:%M:%S %Y"),
                  local.strftime("%a %b %d %H:%M:%S %Y"))
        with mock.patch.object(rc.sys, "platform", "darwin"):
            for value in values:
                with self.subTest(value=value):
                    self.assertTrue(rc.matches_process_start(1, value, actual))
                    self.assertFalse(rc.matches_process_start(1, value, actual + 30))

    def test_linux_stat_parser_handles_parentheses_and_spaces(self):
        fields = ["S"] + ["0"] * 18 + ["166360918", "0", "0"]
        with mock.patch.object(rc.sys, "platform", "linux"), mock.patch.object(
                Path, "read_text", return_value="143330 (claude (bg) worker) " + " ".join(fields)):
            self.assertEqual(rc.process_start_ticks(143330), 166360918)
        with mock.patch.object(rc.sys, "platform", "darwin"), mock.patch.object(Path, "read_text") as read:
            self.assertIsNone(rc.process_start_ticks(1))
            read.assert_not_called()

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux procfs identity")
    def test_current_linux_process_matches_real_registry_format(self):
        ticks = rc.process_start_ticks(os.getpid())
        self.assertIsNotNone(ticks)
        self.assertTrue(rc.matches_process_start(os.getpid(), str(ticks), rc.process_started(os.getpid())))
        self.assertFalse(rc.matches_process_start(os.getpid(), str(ticks + 1), rc.process_started(os.getpid())))


class SessionCompletionTest(unittest.TestCase):
    setUp = archive_tests.AutoArchiveTest.setUp
    open = archive_tests.AutoArchiveTest.open
    transcript = archive_tests.AutoArchiveTest.transcript
    flag = archive_tests.AutoArchiveTest.flag
    value = archive_tests.AutoArchiveTest.value
    scan = archive_tests.AutoArchiveTest.scan

    def test_complete_without_inactivity_and_late_flush_cannot_restore(self):
        sid, path = self.transcript(age=0)
        before = path.read_bytes(), path.stat().st_mtime_ns
        original = self.value(sid)
        result = self.bridge.archive(sid, {"archived": True, "reason": "completed",
                                         "expectedUpdatedAt": original["updatedAt"]})
        self.assertTrue(result["archived"])
        self.assertEqual(result["archivedBy"], "auto")
        self.assertEqual(self.flag(sid)["archiveReason"], "completed")
        self.assertEqual((path.read_bytes(), path.stat().st_mtime_ns), before)
        self.clock += 1
        with path.open("a") as stream:
            stream.write('{"type":"custom-title","customTitle":"Late metadata"}\n')
        os.utime(path, (self.clock, self.clock))
        self.assertTrue(self.value(sid)["archived"])
        self.scan()
        self.assertTrue(self.flag(sid)["archived"])
        self.bridge.close()
        self.open()
        self.assertTrue(self.value(sid)["archived"])
        self.assertEqual(self.bridge.sessions(archived=False), [])

    def test_status_and_history_reads_hold_inactivity_archiving(self):
        server = rc.BridgeHTTPServer(0, self.bridge)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            for suffix in ("", "/messages"):
                with self.subTest(suffix=suffix):
                    sid, _ = self.transcript(age=0)
                    connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=5)
                    try:
                        connection.request("GET", "/sessions/" + sid + suffix, headers={
                            "Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode()})
                        response = connection.getresponse()
                        self.assertEqual(response.status, 200)
                        response.read()
                    finally:
                        connection.close()
                    self.assertEqual(self.flag(sid)["viewedAt"], self.clock)
                    self.assertFalse(self.bridge.session_links.check(
                        "claude:" + sid, self.bridge.relation_closed)["hasChildren"])
                    # Observe successful completion at the same clock instant as
                    # the GET. Polling metadata must not add a quiet-time window.
                    self.bridge.poll_completed_sessions()
                    self.assertFalse(self.flag(sid).get("archived", False))
                    self.clock += 360
                    self.scan()
                    self.assertTrue(self.flag(sid)["archived"])
                    self.assertEqual(self.flag(sid)["archiveReason"], "inactive")
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)

    def test_explicit_app_protections_still_hold_child_and_parent(self):
        parent, _ = self.transcript(age=0)
        child, _ = self.transcript(age=0)
        self.bridge.session_links.add("claude:" + parent, "claude:" + child)
        self.bridge.view_session(child)
        for pinned, until in ((True, None), (False, self.clock + 300)):
            with self.subTest(pinned=pinned, until=until):
                self.bridge.session_links.protect("claude:" + child, pinned, until)
                for sid in (child, parent):
                    with self.assertRaises(rc.ApiError):
                        self.bridge.complete_session(sid)
                    self.assertFalse(self.flag(sid).get("archived", False))
        self.bridge.session_links.protect("claude:" + child, False, None)
        self.assertTrue(self.bridge.complete_session(child)["archived"])
        with self.assertRaises(rc.ApiError):
            self.bridge.complete_session(parent)
        self.clock += 300
        self.assertTrue(self.bridge.complete_session(parent)["archived"])

    def test_actual_new_user_turn_restores_completed_session(self):
        sid, path = self.transcript(age=0)
        self.bridge.complete_session(sid)
        self.clock += 1
        with path.open("a") as stream:
            stream.write(json.dumps({"type": "user", "timestamp": rc.now(),
                                     "message": {"content": "Continue"}}) + "\n")
        os.utime(path, (self.clock, self.clock))
        self.assertFalse(self.value(sid)["archived"])

    def test_working_job_and_inflight_work_protect_even_with_final_text(self):
        sid, _ = self.transcript(age=600)
        job = self.config / "jobs" / "fixture"
        job.mkdir(parents=True)
        for state, work in (("working", {}), ("done", {"tasks": 1}), ("done", {"queued": 1}),
                            ("done", {"drainableMonitors": 1}), ("blocked", {})):
            (job / "state.json").write_text(json.dumps({"sessionId": sid.split(":")[-1],
                                                       "state": state, "inFlight": work}))
            with self.subTest(state=state, work=work), self.assertRaises(rc.ApiError):
                self.bridge.complete_session(sid)
            self.assertFalse(self.flag(sid).get("archived", False))
        (job / "state.json").write_text(json.dumps({"sessionId": sid.split(":")[-1], "state": "done"}))
        self.assertTrue(self.bridge.complete_session(sid)["archived"])

    def test_macos_and_linux_live_busy_and_idle_interactive_sessions_stay_open(self):
        directory = self.config / "sessions"
        directory.mkdir()
        for platform, start in (("darwin", 1799999999000), ("linux", "166360918")):
            sid, transcript = self.transcript(age=0, automated=False)
            native = sid.split(":")[-1]
            self.ps = {123: {"ppid": 1, "started": 1799999999}}
            path = directory / "123.json"
            row = {"pid": 123, "procStart": start, "sessionId": native,
                   "status": "busy", "kind": "interactive", "cwd": str(self.work)}
            before = transcript.read_bytes()
            with self.subTest(platform=platform), mock.patch.object(rc.sys, "platform", platform), mock.patch.object(
                    rc, "process_start_ticks", return_value=166360918):
                path.write_text(json.dumps(row))
                with self.assertRaises(rc.ApiError):
                    self.bridge.complete_session(sid)
                self.assertFalse(self.flag(sid).get("archived", False))
                row["status"] = "idle"
                path.write_text(json.dumps(row))
                # A live terminal's freshly flushed transcript remains busy for
                # takeover protection, even after its registry switches to idle.
                with self.assertRaises(rc.ApiError):
                    self.bridge.complete_session(sid)
                self.clock += 11
                with self.assertRaises(rc.ApiError):
                    self.bridge.complete_session(sid)
                self.assertFalse(self.value(sid)["archived"])
                self.assertEqual(transcript.read_bytes(), before)

    def test_changed_version_pending_permission_failed_probe_and_dry_run_refuse(self):
        sid, _ = self.transcript(age=0)
        with self.assertRaises(rc.ApiError):
            self.bridge.complete_session(sid, rc.timestamp(self.clock - 1))
        self.bridge.pending["p"] = {"request": {"sessionId": sid}}
        with self.assertRaises(rc.ApiError):
            self.bridge.complete_session(sid)
        self.bridge.pending.clear()
        self.ps = rc.ProcessSnapshot()
        self.ps.available = False
        with self.assertRaises(rc.ApiError):
            self.bridge.complete_session(sid)
        self.ps = {}
        self.bridge.auto_archive_dry_run = True
        with self.assertRaises(rc.ApiError):
            self.bridge.complete_session(sid)
        self.assertFalse(self.flag(sid).get("archived", False))

    def test_manually_restored_completed_session_stays_open(self):
        sid, _ = self.transcript(age=0)
        self.bridge.complete_session(sid)
        self.bridge.archive(sid, {"archived": False})
        self.clock += 10
        with self.assertRaises(rc.ApiError):
            self.bridge.complete_session(sid)
        self.assertFalse(self.value(sid)["archived"])

    def test_owned_process_closes_outside_lock_before_archive(self):
        sid, _ = self.transcript(age=0)
        runtime = mock.Mock(status="idle", stopping=False, successful_completion=True)
        runtime.process.pid = 1234
        runtime.process.poll.return_value = None
        runtime.turn_done.is_set.return_value = True
        self.bridge.runtimes[sid] = runtime
        def close():
            self.assertFalse(self.bridge.lock._is_owned())
            self.assertFalse(self.flag(sid).get("archived", False))
            runtime.process.poll.return_value = 0
        runtime.stop.side_effect = close
        result = self.bridge.complete_session(sid)
        self.assertTrue(result["archived"])
        self.assertNotIn(sid, self.bridge.runtimes)
        runtime.stop.assert_called_once()

    def test_next_prompt_waits_for_owned_close_without_false_busy(self):
        sid, _ = self.transcript(age=0)
        runtime = mock.Mock(status="idle", stopping=False, successful_completion=True)
        runtime.process.pid = 1234
        runtime.process.poll.return_value = None
        runtime.turn_done.is_set.return_value = True
        self.bridge.runtimes[sid] = runtime
        closing, release, sending = threading.Event(), threading.Event(), threading.Event()
        results, errors = [], []
        def stop():
            closing.set()
            if not release.wait(20):
                raise AssertionError("Owned process close was not released")
            runtime.process.poll.return_value = 0
        runtime.stop.side_effect = stop
        def complete():
            try:
                self.bridge.complete_session(sid)
            except Exception as error:
                errors.append(error)
        def prompt():
            try:
                sending.set()
                results.append(self.bridge.prompt(sid, {"id": "next", "text": "Continue"}))
            except Exception as error:
                errors.append(error)
        with mock.patch.object(self.bridge, "_prompt", return_value={"accepted": True}) as send:
            closer = threading.Thread(target=complete)
            sender = threading.Thread(target=prompt)
            closer.start()
            try:
                self.assertTrue(closing.wait(20), "Owned process did not start closing")
                sender.start()
                self.assertTrue(sending.wait(20), "Next prompt did not start")
                send.assert_not_called()
            finally:
                release.set()
                closer.join(20)
                if sender.ident is not None:
                    sender.join(20)
            self.assertFalse(closer.is_alive())
            self.assertFalse(sender.is_alive())
            self.assertEqual(errors, [])
            self.assertEqual(results, [{"accepted": True}])
            send.assert_called_once()

    def test_manual_restore_racing_process_close_wins(self):
        sid, _ = self.transcript(age=0)
        runtime = mock.Mock(status="idle", stopping=False, successful_completion=True)
        runtime.process.pid = 1234
        runtime.process.poll.return_value = None
        runtime.turn_done.is_set.return_value = True
        self.bridge.runtimes[sid] = runtime
        def close():
            self.clock += 1
            self.bridge.archive(sid, {"archived": False})
            runtime.process.poll.return_value = 0
        runtime.stop.side_effect = close
        with self.assertRaises(rc.ApiError):
            self.bridge.complete_session(sid)
        self.assertFalse(self.value(sid)["archived"])

    def test_acp_close_is_requested_only_after_success_and_before_eof(self):
        runtime = rc.AntigravityACPProcess.__new__(rc.AntigravityACPProcess)
        runtime.stopping = False
        runtime.supports_close = True
        runtime.successful_completion = True
        runtime.turn_done = threading.Event()
        runtime.turn_done.set()
        runtime.native = "conversation"
        runtime.worker = None
        runtime.client = mock.Mock()
        runtime.stop()
        self.assertEqual(runtime.client.mock_calls, [
            mock.call.call("session/close", {"sessionId": "conversation"}), mock.call.close()])

    def test_background_watcher_archives_generated_session_without_phone(self):
        sid, path = self.transcript(age=0)
        self.value(sid)  # A known native session, without a bridge-owned process.
        channel = self.bridge.bus.subscribe()
        before = path.read_bytes(), path.stat().st_mtime_ns
        self.bridge.poll_completed_sessions()
        self.assertFalse(self.flag(sid).get("archived", False))
        self.clock += 360
        self.scan()
        self.assertTrue(self.flag(sid)["archived"])
        events = []
        while not channel.empty():
            events.append(channel.get_nowait())
        self.assertTrue(any(row["data"].get("archived") for row in events if row["type"] == "session.updated"))
        self.assertEqual((path.read_bytes(), path.stat().st_mtime_ns), before)

    def test_native_opencode_process_exit_publishes_idle_without_workflow(self):
        sid = "ses_headless"
        self.ps = {123: {"ppid": 1, "started": self.clock,
                         "backend": "opencode", "headless": True, "nativeId": sid}}
        self.bridge.sessions(backend="opencode")
        self.assertIn(sid, self.bridge.opencode_watch)
        channel = self.bridge.bus.subscribe()
        self.ps = {}
        self.bridge.poll_completed_sessions()
        event = channel.get_nowait()
        self.assertEqual((event["backend"], event["type"], event["sessionId"]),
                         ("opencode", "session.status", sid))
        self.assertEqual(event["data"], {"status": "idle", "state": "idle"})
        self.assertNotIn(sid, self.bridge.opencode_watch)
        self.assertTrue(self.bridge.session(sid)["autoArchiveEligible"])
        self.bridge.close()
        self.open(auto_archive_minutes=0)
        self.assertTrue(self.bridge.sessions("opencode")[0]["autoArchiveEligible"])
        self.bridge.view_session(sid, interactive=True)
        self.assertFalse(self.bridge.session(sid)["autoArchiveEligible"])
        self.assertEqual(self.bridge.sessions("opencode"), [])

    def test_error_cancel_and_partial_tool_are_not_completed(self):
        sid, path = self.transcript(age=0)
        rows = [
            {"type": "result", "is_error": True},
            {"type": "assistant", "message": {"stop_reason": "max_tokens", "content": [{"type": "text", "text": "Partial"}]}},
            {"type": "assistant", "message": {"stop_reason": "tool_use", "content": [{"type": "tool_use", "id": "t"}]}},
            {"type": "interrupted"},
        ]
        for index, row in enumerate(rows):
            path.write_text(json.dumps({"type": "user", "cwd": str(self.work), "entrypoint": "sdk-cli"}) + "\n" + json.dumps(row) + "\n")
            self.clock += 1
            os.utime(path, (self.clock, self.clock))
            with self.subTest(index=index), self.assertRaises(rc.ApiError):
                self.bridge.complete_session(sid)
            self.assertFalse(self.flag(sid).get("archived", False))

    def test_user_and_unknown_sessions_archive_after_inactivity(self):
        for entrypoint in ("cli", "claude-desktop", None, "unknown"):
            sid, path = self.transcript(age=3600, automated=False, prime=False)
            path.write_text(json.dumps({"type": "user", "cwd": str(self.work), "entrypoint": entrypoint}) +
                            '\n{"type":"result","subtype":"success"}\n')
            os.utime(path, (self.clock - 3600, self.clock - 3600))
            with self.subTest(entrypoint=entrypoint):
                self.assertFalse(self.value(sid)["autoArchiveEligible"])
                self.scan()
                self.bridge.poll_completed_sessions()
                self.assertTrue(self.value(sid)["archived"])
                self.assertEqual(self.flag(sid)["archiveReason"], "inactive")

    def test_worker_job_requires_success_and_keeps_unfinished_todos(self):
        sid, path = self.transcript(age=0, prime=False)
        path.write_text(json.dumps({"type": "user", "cwd": str(self.work)}) + '\n{"type":"result"}\n')
        directory = self.config / "jobs" / "worker"
        directory.mkdir(parents=True)
        (directory / "state.json").write_text(json.dumps({"sessionId": sid.split(":")[-1], "state": "done"}))
        todos = self.config / "todos"
        todos.mkdir()
        todo = todos / (sid.split(":")[-1] + ".json")
        for status in ("pending", "in_progress", "unknown"):
            todo.write_text(json.dumps([{"content": "Remaining work", "status": status}]))
            with self.subTest(status=status), self.assertRaises(rc.ApiError):
                self.bridge.complete_session(sid)
            self.assertFalse(self.value(sid)["archived"])
        todo.write_text('[{"status":"completed"}]')
        self.assertTrue(self.bridge.complete_session(sid)["archived"])

    def test_external_print_launch_is_durable_but_resume_and_app_ownership_are_not_eligible(self):
        for kind in ("oneshot", "resume", "app", "interactive", "ambiguous"):
            sid, path = self.transcript(age=0, prime=False)
            native = sid.split(":")[-1]
            path.write_text(json.dumps({"type": "user", "cwd": str(self.work)}) + '\n{"type":"result"}\n')
            self.ps = {123: {"ppid": 1, "started": self.clock - 1, "backend": "claude",
                             "nativeId": None if kind == "ambiguous" else native,
                             "headless": kind != "interactive", "resumed": kind == "resume"}}
            if kind == "app":
                with self.bridge.lock, self.bridge.db:
                    self.bridge.db.execute("INSERT INTO prompts VALUES (?,?,?,?)", (sid, "app-turn", "digest", "uuid"))
            self.scan()
            self.value(sid)
            self.ps = {}
            self.bridge.last_live.clear()
            self.bridge.missing_since.clear()
            self.scan()
            with self.subTest(kind=kind):
                self.assertEqual(self.value(sid)["autoArchiveEligible"], kind == "oneshot")
                if kind == "oneshot":
                    self.bridge.close()
                    self.open(auto_archive_minutes=0)
                    self.assertTrue(self.value(sid)["autoArchiveEligible"])
                    self.assertTrue(self.bridge.complete_session(sid)["archived"])
                else:
                    with self.assertRaises(rc.ApiError):
                        self.bridge.complete_session(sid)
                    self.assertFalse(self.value(sid)["archived"])

    def test_interactive_history_cannot_become_generated_after_headless_resume(self):
        sid, path = self.transcript(age=0, automated=False)
        with path.open("a") as stream:
            stream.write('{"type":"user","entrypoint":"sdk-cli"}\n{"type":"result"}\n')
        self.clock += 1
        os.utime(path, (self.clock, self.clock))
        self.assertFalse(self.value(sid)["autoArchiveEligible"])
        with self.assertRaises(rc.ApiError):
            self.bridge.complete_session(sid)

    def test_worker_done_cannot_override_a_failed_or_incomplete_final_turn(self):
        sid, path = self.transcript(age=0)
        directory = self.config / "jobs" / "failed-worker"
        directory.mkdir(parents=True)
        (directory / "state.json").write_text(json.dumps({"sessionId": sid.split(":")[-1], "state": "done"}))
        for final in ({"type": "result", "is_error": True},
                      {"type": "interrupted"},
                      {"type": "assistant", "message": {"stop_reason": "max_tokens", "content": [{"type": "text", "text": "Partial"}]}},
                      {"type": "assistant", "message": {"stop_reason": "tool_use", "content": [{"type": "tool_use", "id": "pending"}]}}):
            self.clock += 1
            path.write_text(json.dumps({"type": "user", "entrypoint": "sdk-cli", "cwd": str(self.work)}) + "\n" +
                            json.dumps(final) + "\n")
            os.utime(path, (self.clock, self.clock))
            with self.subTest(final=final), self.assertRaises(rc.ApiError):
                self.bridge.complete_session(sid)
            self.assertFalse(self.value(sid)["archived"])

    def test_unfinished_todowrite_keeps_successful_generated_session_open(self):
        sid, path = self.transcript(age=0)
        with path.open("a") as stream:
            stream.write(json.dumps({"type": "assistant", "message": {"content": [
                {"type": "tool_use", "name": "TodoWrite", "id": "todo", "input": {"todos": [{"status": "pending"}]}}
            ]}}) + '\n{"type":"result","subtype":"success"}\n')
        self.clock += 1
        os.utime(path, (self.clock, self.clock))
        with self.assertRaises(rc.ApiError):
            self.bridge.complete_session(sid)
        self.assertFalse(self.value(sid)["archived"])

    def test_acp_only_end_turn_is_successful(self):
        for reason in ("end_turn", "cancelled", "max_tokens", "refusal", "max_turn_requests"):
            runtime = rc.AntigravityACPProcess.__new__(rc.AntigravityACPProcess)
            runtime.client = mock.Mock()
            runtime.client.call.return_value = {"stopReason": reason}
            runtime.bridge = self.bridge
            runtime.stopping = False
            runtime.finish = mock.Mock()
            runtime.turn_done = threading.Event()
            runtime._run(1)
            runtime.finish.assert_called_once_with(interrupted=reason != "end_turn")


class CompletionPipeTest(unittest.TestCase):
    backend = "claude"
    setUp = bridge_tests.BridgeTest.setUp
    tearDown = bridge_tests.BridgeTest.tearDown
    request = bridge_tests.BridgeTest.request
    create = bridge_tests.BridgeTest.create
    prompt = bridge_tests.BridgeTest.prompt

    def test_real_app_owned_pipe_keeps_completed_chat_and_history(self):
        sid = self.create()
        self.assertEqual(self.prompt(sid)[0], 202)
        with self.bridge.lock:
            runtime = self.bridge.runtimes[sid]
            process = runtime.process
        wait_for(runtime.turn_done.is_set, description="owned process to finish its turn")
        session = self.request("GET", "/sessions/" + sid)[1]
        status, result = self.request("PATCH", "/sessions/" + sid, {
            "archived": True, "reason": "completed", "expectedUpdatedAt": session["updatedAt"]})
        self.assertEqual(status, 409, result)
        self.assertFalse(session["autoArchiveEligible"])
        def archived():
            with self.bridge.lock:
                return self.bridge.flag(sid).get("archived")
        self.assertFalse(archived())
        self.assertIsNone(process.poll())
        self.assertTrue(self.request("GET", "/sessions?backend=" + self.backend)[1])
        history = self.request("GET", "/sessions/" + sid + "/messages")[1]
        self.assertTrue(any(part.get("text", "").strip() == "pong" for row in history for part in row["parts"]))
        self.assertEqual(self.prompt(sid, text="wait")[0], 202)
        self.assertFalse(archived())
        self.request("POST", "/sessions/" + sid + "/interrupt")


class AgyCompletionPipeTest(CompletionPipeTest):
    backend = "antigravity"
    setUp = agy_tests.AntigravityTest.setUp
    start = agy_tests.AntigravityTest.start
    create = agy_tests.AntigravityTest.create

    def test_real_app_owned_pipe_keeps_completed_chat_and_history(self):
        (self.work / "agy-auth").write_text("true")
        super().test_real_app_owned_pipe_keeps_completed_chat_and_history()


if __name__ == "__main__":
    unittest.main()
