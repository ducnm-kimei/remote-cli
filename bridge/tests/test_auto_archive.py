"""057: metadata-only archiving, using a fake clock and worktree-only data."""
import base64
import http.client
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import threading
import time
import unittest
import uuid
from unittest import mock

from test_bridge import ROOT, rc


class AutoArchiveTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="aa-", dir=ROOT / "bridge")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.config = self.home / ".claude"
        self.project = self.config / "projects" / "fixture"
        self.project.mkdir(parents=True)
        self.clock = 1800000000.125
        self.bridge = None
        self.ps = {}
        for patch in (mock.patch.object(rc.time, "time", side_effect=lambda: self.clock),
                      mock.patch.object(rc, "now", side_effect=lambda: rc.timestamp(self.clock)),
                       mock.patch.object(rc, "process_snapshot", side_effect=lambda: self.ps),
                      mock.patch.object(rc.OpenCodePermissions, "run", lambda worker: worker.bridge.closed.wait()),
                       mock.patch.object(rc.Bridge, "_scan_tick", lambda bridge: bridge.closed.wait())):
            patch.start()
            self.addCleanup(patch.stop)
        self.addCleanup(self.temp.cleanup)
        self.addCleanup(lambda: self.bridge and self.bridge.close())
        self.open()

    def open(self, **options):
        options.setdefault("auto_archive_minutes", 5)
        self.bridge = rc.Bridge("fixture", state=self.work / "state", home=self.home,
                                alias_output="", binary=False, agy_binary=False, **options)

    def transcript(self, age=600, sid=None, automated=True, prime=True):
        native = sid or str(uuid.uuid4())
        path = self.project / (native + ".jsonl")
        path.write_text(json.dumps({"type": "user", "cwd": str(self.work),
                                    "entrypoint": "sdk-cli" if automated else "cli",
                                    "message": {"content": "PRIVATE TITLE"}}) + '\n{"type":"result"}\n')
        os.utime(path, (self.clock - age, self.clock - age))
        scoped = self.bridge.default_account + ":" + native
        if prime:
            self.value(scoped)
        return scoped, path

    def scan(self, drain=True):
        self.bridge.scan_at = None
        self.bridge.refresh_snapshot(refresh=True)
        if drain:
            while self.bridge.archive_input is not None or self.bridge.archive_batches is not None:
                self.bridge._archive_tick()

    def flag(self, sid):
        with self.bridge.lock:
            return self.bridge.flag(sid)

    def value(self, sid):
        with self.bridge.lock:
            return self.bridge.session(sid, check_recovery=False)

    def logs(self):
        return (self.work / "state/bridge.log").read_text()

    def registry(self, pid, session_id, started, status="idle", kind="bg", account=None):
        root = Path(self.bridge.accounts[account or self.bridge.default_account]["configDir"]) / "sessions"
        root.mkdir(parents=True, exist_ok=True)
        (root / (str(pid) + ".json")).write_text(json.dumps({
            "pid": pid, "sessionId": session_id, "procStart": started,
            "status": status, "kind": kind, "cwd": str(self.work)}))

    def test_boundary_batch_idempotence_bytes_and_private_logs(self):
        old, path = self.transcript(age=300)
        recent, _ = self.transcript(age=299)
        original = path.read_bytes(), path.stat().st_mtime_ns
        self.scan()
        self.assertTrue(self.flag(old)["archived"])
        self.assertEqual(self.flag(old)["archivedBy"], "auto")
        at = self.flag(old)["archivedAt"]
        self.assertFalse(self.flag(recent).get("archived", False))
        self.scan()
        self.assertEqual(self.flag(old)["archivedAt"], at)
        self.assertEqual((path.read_bytes(), path.stat().st_mtime_ns), original)
        self.assertEqual(self.bridge.sessions(archived=True)[0]["archivedBy"], "auto")
        for log in (self.work / "state").glob("*.log*"):
            text = log.read_text()
            self.assertIn("sessions.auto_archive count=1", text)
            self.assertNotIn("PRIVATE TITLE", text)

    def test_default_archives_after_five_minutes_and_reaps_processes(self):
        self.bridge.close()
        self.bridge = rc.Bridge("fixture", state=self.work / "state", home=self.home,
                                alias_output="", binary=False, agy_binary=False)
        self.assertEqual(self.bridge.auto_archive_minutes, 5)
        sid, path = self.transcript(age=0, automated=False)
        before = path.read_bytes(), path.stat().st_mtime_ns
        self.scan()
        self.assertEqual(self.value(sid)["state"], "finished")
        self.clock += 3600
        self.scan()
        runtime = mock.Mock(sid=sid, status="idle", stopping=False,
                            successful_completion=True, last_used=time.monotonic() - 3600)
        runtime.turn_done.is_set.return_value = True
        runtime.process.poll.return_value = 0
        self.bridge.runtimes[sid] = runtime
        closed = mock.Mock()
        closed.is_set.return_value = False
        closed.wait.side_effect = [False, True]
        self.bridge.last_completion_poll = float("-inf")
        with mock.patch.object(self.bridge, "closed", closed), mock.patch.object(
                self.bridge, "complete_session") as complete, mock.patch.object(
                self.bridge, "poll_completed_sessions") as poll:
            self.bridge._reap()
        complete.assert_not_called()
        self.assertLessEqual(poll.call_count, 1)
        runtime.stop.assert_called_once()
        self.assertNotIn(sid, self.bridge.runtimes)
        self.assertTrue(self.flag(sid).get("archived", False))
        self.assertIn(sid, [row["id"] for row in self.bridge.sessions(archived=True)])
        self.assertEqual((path.read_bytes(), path.stat().st_mtime_ns), before)
        self.bridge.archive(sid, {"archived": True})
        self.assertEqual(self.flag(sid)["archivedBy"], "manual")
        self.bridge.archive(sid, {"archived": False})
        self.assertFalse(self.value(sid)["archived"])

    def test_live_registry_headless_runtime_turn_and_waiting_protect(self):
        registry, _ = self.transcript(age=5000)
        headless, _ = self.transcript(age=5000)
        busy, _ = self.transcript(age=5000)
        idle, _ = self.transcript(age=5000)
        held, _ = self.transcript(age=5000)
        waiting, _ = self.transcript(age=5000)
        jobs, _ = self.transcript(age=5000)
        sessions = self.config / "sessions"
        sessions.mkdir()
        (sessions / "123.json").write_text(json.dumps({"pid": 123, "sessionId": registry.split(":")[-1],
            "procStart": 100, "status": "idle", "cwd": str(self.work)}))
        self.ps = {123: {"ppid": 1, "started": 100}, 124: {"ppid": 1, "started": 100,
            "backend": "claude", "nativeId": headless.split(":")[-1], "headless": True}}
        for sid, status, alive, turn in ((busy, "busy", False, True), (idle, "idle", True, True),
                                         (held, "idle", False, False)):
            runtime = mock.Mock(status=status, stopping=False)
            runtime.process = mock.Mock(pid=200)
            runtime.process.poll.return_value = None if alive else 0
            runtime.turn_done.is_set.return_value = turn
            self.bridge.runtimes[sid] = runtime
        self.bridge.pending["p"] = {"request": {"sessionId": waiting}}
        job = self.config / "jobs" / "j"
        job.mkdir(parents=True)
        (job / "state.json").write_text(json.dumps({"sessionId": jobs.split(":")[-1], "state": "blocked"}))
        try:
            self.scan()
            for sid in (headless, busy, idle, held, waiting, jobs):
                self.assertFalse(self.flag(sid).get("archived", False), sid)
            # A registry entry with a live pid is process evidence even when idle.
            self.assertFalse(self.flag(registry).get("archived", False))
            with self.assertRaises(rc.ApiError):
                self.bridge.archive(idle, {"archived": True})
        finally:
            self.bridge.runtimes.clear()
            self.bridge.pending.clear()

    def test_live_registry_process_blocks_archive_even_when_idle(self):
        sid, _ = self.transcript(age=5000)
        self.registry(321, sid.split(":")[-1], 100, kind="bg")
        self.ps = {321: {"ppid": 1, "started": 100}}
        self.scan()
        self.assertFalse(self.flag(sid).get("archived", False))
        line = next(line for line in self.logs().splitlines() if "sessions.auto_archive" in line)
        self.assertIn("live_process=1", line)

    def test_registry_dead_pid_or_wrong_proc_start_still_archives_by_age(self):
        for pid, alive, proc_start in ((322, False, 100), (323, True, 999)):
            sid, _ = self.transcript(age=5000)
            self.registry(pid, sid.split(":")[-1], proc_start, kind="bg")
            self.ps = {pid: {"ppid": 1, "started": 100}} if alive else {}
            self.scan()
            self.assertTrue(self.flag(sid)["archived"], (pid, alive, proc_start))
            self.assertEqual(self.flag(sid)["archiveReason"], "inactive")

    def test_live_rcc_terminal_blocks_archive(self):
        sid, _ = self.transcript(age=5000)
        config = str(Path(self.bridge.accounts[self.bridge.default_account]["configDir"]).resolve())
        terminal = {"configDir": config, "socket": Path("/tmp/rcc.sock")}
        with mock.patch.object(self.bridge.terminal_queue, "terminals", return_value=[terminal]), \
                mock.patch.object(self.bridge.terminal_queue, "call",
                                  return_value={"ok": True, "session": sid.split(":")[-1]}):
            self.scan()
        self.assertFalse(self.flag(sid).get("archived", False))
        line = next(line for line in self.logs().splitlines() if "sessions.auto_archive" in line)
        self.assertIn("live_process=1", line)

    def test_auto_archived_session_restores_once_while_process_is_live(self):
        sid, _ = self.transcript(age=5000)
        self.scan()
        self.assertTrue(self.flag(sid)["archived"])
        self.assertEqual(self.flag(sid)["archivedBy"], "auto")
        self.registry(324, sid.split(":")[-1], 100, kind="bg")
        self.ps = {324: {"ppid": 1, "started": 100}}
        self.scan()
        flag = self.flag(sid)
        self.assertFalse(flag["archived"])
        self.assertIsNotNone(flag.get("restoredAt"))
        self.assertGreaterEqual(flag.get("restoreHold") or 0, self.clock)
        restored = flag["restoredAt"]
        self.scan()
        self.assertEqual(self.flag(sid)["restoredAt"], restored)
        self.assertFalse(self.flag(sid)["archived"])
        # The process is gone: the plain age rule takes over again.
        self.ps = {}
        self.clock += 301
        self.scan()
        self.assertTrue(self.flag(sid)["archived"])

    def test_manual_or_force_archive_is_never_restored_by_a_live_process(self):
        for force in (False, True):
            sid, _ = self.transcript(age=5000)
            if force:
                self.bridge.force_archive(sid)
            else:
                self.bridge.archive(sid, {"archived": True})
            self.assertTrue(self.flag(sid)["archived"])
            self.assertEqual(self.flag(sid)["archivedBy"], "manual")
            self.registry(325 + force, sid.split(":")[-1], 100, kind="bg")
            self.ps = {325 + force: {"ppid": 1, "started": 100}}
            self.scan()
            self.assertTrue(self.flag(sid)["archived"], force)
            self.assertIsNone(self.flag(sid).get("restoredAt"))

    def test_manual_restore_gets_a_new_five_minute_window_across_restart(self):
        sid, path = self.transcript()
        self.scan()
        self.bridge.archive(sid, {"archived": False})
        restored = self.flag(sid)["restoredAt"]
        self.clock += 299
        self.scan()
        self.assertFalse(self.flag(sid)["archived"])
        self.bridge.close()
        self.open()
        self.scan()
        self.assertEqual(self.flag(sid)["restoredAt"], restored)
        self.assertFalse(self.flag(sid)["archived"])
        self.clock += 1
        self.scan()
        self.assertTrue(self.flag(sid)["archived"])
        self.bridge.archive(sid, {"archived": False})
        self.clock += 200
        os.utime(path, (self.clock, self.clock))
        self.scan()
        self.assertFalse(self.flag(sid)["archived"])
        self.clock += 300
        self.scan()
        self.assertTrue(self.flag(sid)["archived"])

    def test_manual_archive_ignores_metadata_reads_scans_and_late_messages_after_restart(self):
        sid, path = self.transcript()
        self.bridge.archive(sid, {"archived": True})
        archived_at = self.flag(sid)["archivedAt"]
        self.clock += 1
        with path.open("a") as stream:
            stream.write('{"type":"custom-title","customTitle":"Metadata only"}\n')
        os.utime(path, (self.clock, self.clock))
        original = path.read_bytes(), path.stat().st_mtime_ns
        self.bridge.store_message(sid, {"id": "late", "role": "assistant", "createdAt": rc.now(), "parts": []})
        self.bridge.view_session(sid)
        self.bridge.messages(sid, 10, None)
        self.assertTrue(self.value(sid)["archived"])
        self.assertEqual(self.bridge.sessions(archived=False), [])
        self.scan()
        self.assertTrue(self.flag(sid)["archived"])
        self.bridge.close()
        self.open()
        self.scan()
        self.assertTrue(self.value(sid)["archived"])
        rows = self.bridge.sessions(archived=True)
        self.assertEqual([(row["id"], row["archivedBy"]) for row in rows], [(sid, "manual")])
        self.assertEqual(self.flag(sid)["archivedAt"], archived_at)
        self.assertEqual((path.read_bytes(), path.stat().st_mtime_ns), original)
        self.bridge.archive(sid, {"archived": False})
        self.assertFalse(self.value(sid)["archived"])

    def test_manual_archive_survives_metadata_change_first_seen_by_background_scan(self):
        sid, path = self.transcript()
        self.bridge.archive(sid, {"archived": True})
        self.clock += 1
        os.utime(path, (self.clock, self.clock))
        self.scan()
        self.assertTrue(self.flag(sid)["archived"])
        self.assertEqual(self.bridge.sessions(archived=False), [])

    def test_new_app_prompt_explicitly_restores_manual_archive(self):
        sid, _ = self.transcript()
        self.bridge.archive(sid, {"archived": True})
        self.clock += 1
        self.bridge.binary = "fixture"
        try:
            with mock.patch.object(rc, "ClaudeProcess") as process:
                response = self.bridge.prompt(sid, {"id": "new-turn", "text": "Continue"})
                self.assertTrue(response["accepted"])
                process.return_value.send.assert_called_once()
            self.assertFalse(self.flag(sid)["archived"])
            self.assertIsNotNone(self.flag(sid)["restoredAt"])
        finally:
            self.bridge.runtimes.clear()

    def test_completed_archive_ignores_late_mtime_and_legacy_still_restores(self):
        for legacy in (False, True):
            sid, path = self.transcript()
            self.bridge.complete_session(sid)
            self.scan()
            if legacy:
                with self.bridge.lock, self.bridge.db:
                    self.bridge.db.execute("UPDATE session_flags SET archived_by=NULL,archive_reason=NULL WHERE id=?", (sid,))
            self.clock += 1
            os.utime(path, (self.clock, self.clock))
            # Direct lookup also detects a resume before the next full scan.
            self.assertEqual(self.value(sid)["archived"], not legacy)
            if legacy:
                self.assertIsNotNone(self.flag(sid)["restoredAt"])
            self.clock += 300
            self.scan()
            self.assertTrue(self.flag(sid)["archived"])

    def test_late_app_message_receipt_does_not_restore_completed_archive(self):
        sid, _ = self.transcript()
        self.bridge.complete_session(sid)
        self.scan()
        self.clock += 1
        self.bridge.store_message(sid, {"id": "new", "role": "assistant", "createdAt": rc.now(), "parts": []})
        self.assertTrue(self.value(sid)["archived"])
        self.clock += 299
        self.scan()
        self.assertTrue(self.flag(sid)["archived"])
        self.clock += 1
        self.scan()
        self.assertTrue(self.flag(sid)["archived"])

    def test_view_heartbeat_get_session_and_messages_protect_without_becoming_activity(self):
        sid, _ = self.transcript()
        server = rc.BridgeHTTPServer(0, self.bridge)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            for method, suffix in (("POST", "/view"), ("GET", ""), ("GET", "/messages")):
                connection = http.client.HTTPConnection("127.0.0.1", server.server_port)
                connection.request(method, "/sessions/" + sid + suffix, headers={
                    "Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode()})
                response = connection.getresponse()
                self.assertEqual(response.status, 200, response.read())
                response.read()
                connection.close()
                self.scan()
                self.assertFalse(self.flag(sid).get("archived", False))
                self.assertIsNone(self.flag(sid)["activityAt"])
                self.clock += 120
            self.clock += 300
            self.scan()
            self.assertTrue(self.flag(sid)["archived"])
        finally:
            server.shutdown()
            server.server_close()
            thread.join()

    def test_disabled_and_dry_run_leave_flags_alone(self):
        sid, _ = self.transcript()
        self.bridge.auto_archive_minutes = 0
        self.scan()
        self.assertEqual(self.flag(sid), {})
        self.assertEqual(self.bridge.info(False)["autoArchiveMinutes"], 0)
        self.bridge.auto_archive_minutes = 5
        self.bridge.auto_archive_dry_run = True
        self.scan()
        self.assertEqual(self.flag(sid), {})
        self.bridge.auto_archive_dry_run = False
        self.scan()
        self.assertTrue(self.flag(sid)["archived"])

    def test_failed_process_probe_does_not_archive(self):
        sid, _ = self.transcript()
        self.ps = rc.ProcessSnapshot()
        self.ps.available = False
        self.scan()
        self.assertFalse(self.flag(sid).get("archived", False))

    def test_one_session_failure_does_not_abort_batch(self):
        bad, _ = self.transcript()
        good, _ = self.transcript()
        original = self.bridge.set_archive
        def archive(sid, *args, **kwargs):
            if sid == bad:
                raise sqlite3.OperationalError("PRIVATE TITLE")
            return original(sid, *args, **kwargs)
        with mock.patch.object(self.bridge, "set_archive", side_effect=archive):
            self.scan()
        self.assertFalse(self.flag(bad).get("archived", False))
        self.assertTrue(self.flag(good)["archived"])

    def test_agy_modified_metadata_postpones_archive_and_new_modified_restores(self):
        sid = str(uuid.uuid4())
        rows = [{"sessionId": sid, "cwd": str(self.work), "updatedAt": rc.timestamp(self.clock - 600)}]
        self.bridge.agy.native = rows
        header = "ID                                    STATUS  SIZE  MODIFIED             TITLE"
        modified = {}
        self.assertEqual(self.bridge.agy.parse_status_table(header + "\n" + sid +
            "  idle    123   1m ago               PRIVATE TITLE", modified), {sid: "idle"})
        self.bridge.agy.status_modified = modified
        with mock.patch.object(self.bridge.agy, "conversation_statuses"), mock.patch.object(
                self.bridge.agy, "list_native", return_value=rows):
            self.scan()
            self.assertFalse(self.flag("agy:" + sid).get("archived", False))
            self.clock += 301
            rounded = {}
            self.bridge.agy.parse_status_table(header + "\n" + sid +
                "  idle    123   6m ago               PRIVATE TITLE", rounded, modified)
            self.assertEqual(rounded, modified)
            self.bridge.agy.status_modified = rounded
            self.scan()
            self.assertTrue(self.flag("agy:" + sid).get("archived", False))
            self.bridge.agy.status_modified[sid] = rc.timestamp(self.clock)
            self.scan()
            self.assertFalse(self.flag("agy:" + sid).get("archived", False))

    def test_listener_identity_accepts_only_valid_archive_options(self):
        script = str(ROOT / "bridge/rc_bridge.py")
        for options in (" --auto-archive-minutes 5", " --port 4097 --auto-archive-minutes 0",
                        " --auto-archive-minutes 5 --auto-archive-dry-run --port 4097"):
            self.assertTrue(rc.is_bridge_command("python3 " + script + options, script, 4097))
        for options in (" --auto-archive-minutes -1", " --auto-archive-minutes 5 --auto-archive-minutes 0",
                        " --auto-archive-minutes nope", " --auto-archive-dry-run --other"):
            self.assertFalse(rc.is_bridge_command("python3 " + script + options, script, 4097))

    def test_reaper_keeps_process_owned_and_archive_protected_until_exit(self):
        sid, _ = self.transcript()
        runtime = mock.Mock(sid=sid, status="idle", stopping=False, last_used=time.monotonic() - 600)
        runtime.process.poll.return_value = None
        runtime.turn_done.is_set.return_value = True
        self.bridge.runtimes[sid] = runtime
        def stop():
            self.assertFalse(self.bridge.lock._is_owned())
            self.assertIs(self.bridge.runtimes[sid], runtime)
            self.assertTrue(self.bridge.archive_protected({"id": sid}))
            runtime.process.poll.return_value = 0
        runtime.stop.side_effect = stop
        closed = mock.Mock()
        closed.is_set.return_value = False
        closed.wait.side_effect = [False, True]
        try:
            with mock.patch.object(self.bridge, "closed", closed):
                self.bridge._reap()
            self.assertNotIn(sid, self.bridge.runtimes)
            runtime.stop.assert_called_once()
        finally:
            self.bridge.runtimes.clear()

    def test_agy_native_active_busy_waiting_and_process_protection(self):
        rows = []
        for state, status in (("finished", "idle"), ("running", "active"), ("waiting", "idle"), ("idle", "busy")):
            native = str(uuid.uuid4())
            rows.append({"sessionId": native, "cwd": str(self.work), "updatedAt": rc.timestamp(self.clock - 600),
                         "status": status, "state": state})
        self.bridge.agy.native = rows
        with mock.patch.object(self.bridge.agy, "conversation_statuses"), mock.patch.object(
                self.bridge.agy, "list_native", return_value=rows):
            self.scan()
        self.assertTrue(self.flag("agy:" + rows[0]["sessionId"]).get("archived", False))
        for row in rows[1:]:
            self.assertFalse(self.flag("agy:" + row["sessionId"]).get("archived", False))

    def test_agy_missing_time_neither_archives_nor_restores_without_new_metadata(self):
        native = str(uuid.uuid4())
        sid = "agy:" + native
        rows = [{"sessionId": native, "cwd": str(self.work)}]
        self.bridge.agy.native = rows
        with mock.patch.object(self.bridge.agy, "conversation_statuses"), mock.patch.object(
                self.bridge.agy, "list_native", return_value=rows):
            self.scan()
            self.assertFalse(self.flag(sid).get("archived", False))
            self.bridge.archive(sid, {"archived": True})
            self.clock += 600
            self.scan()
            self.assertTrue(self.value(sid)["archived"])
            rows[0]["updatedAt"] = rc.now()
            self.scan()
            self.assertTrue(self.flag(sid)["archived"])

    def test_legacy_schema_migrates_without_losing_flags(self):
        sid, _ = self.transcript()
        self.bridge.close()
        self.bridge = None
        db = sqlite3.connect(self.work / "state/bridge.sqlite3")
        db.executescript("DROP TABLE session_flags; CREATE TABLE session_flags(id TEXT PRIMARY KEY, archived INTEGER NOT NULL DEFAULT 0);")
        db.execute("INSERT INTO session_flags VALUES (?,1)", (sid,))
        db.commit()
        db.close()
        self.open()
        self.scan()
        self.assertTrue(self.value(sid)["archived"])
        self.assertIsNone(self.flag(sid)["archivedBy"])

    def test_10000_unclassified_entries_archive_in_bounded_metadata_only_batches(self):
        for i in range(10000):
            self.transcript(sid=str(uuid.UUID(int=i + 1)), automated=False, prime=False)
        original_open = Path.open
        def metadata_only(path, *args, **kwargs):
            if path.suffix == ".jsonl":
                raise AssertionError("Auto archive opened a transcript")
            return original_open(path, *args, **kwargs)
        with mock.patch.object(Path, "open", metadata_only), mock.patch.object(
                self.bridge, "set_archive", wraps=self.bridge.set_archive) as archive:
            start = time.perf_counter()
            self.scan(drain=False)
            cold = time.perf_counter() - start
            self.assertEqual(archive.call_count, 0)
            self.bridge._archive_tick()
            with self.bridge.lock:
                self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM session_flags WHERE archived=1").fetchone()[0], 12)
            self.assertEqual(archive.call_count, 12)
            with self.bridge.lock:
                self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM claude_metadata").fetchone()[0], 0)
            archive.reset_mock()
            start = time.perf_counter()
            self.bridge._archive_tick()
            warm = time.perf_counter() - start
            with self.bridge.lock:
                self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM session_flags WHERE archived=1").fetchone()[0], 24)
            self.assertEqual(archive.call_count, 12)
            with self.bridge.lock:
                self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM claude_metadata").fetchone()[0], 0)
        self.assertLess(max(cold, warm), 15)  # Hang guard; batch and read bounds are deterministic.


if __name__ == "__main__":
    unittest.main()
