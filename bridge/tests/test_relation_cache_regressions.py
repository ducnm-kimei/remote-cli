"""169 review: cached observations must not prove a live child/lease closed."""
import io
import json
import time
from types import SimpleNamespace
import unittest
import uuid
from unittest import mock

from test_bridge import rc
import test_superseded as fixtures
import test_auto_archive as archives


class RelationCacheRegressionTest(unittest.TestCase):
    def setUp(self):
        for patch in (mock.patch.object(rc.OpenCodePermissions, "run", lambda worker: worker.bridge.closed.wait()),
                      mock.patch.object(rc.Bridge, "_scan_tick", lambda bridge: bridge.closed.wait())):
            patch.start()
            self.addCleanup(patch.stop)
        fixtures.SupersededTest.setUp(self)

    seed = fixtures.SupersededTest.seed

    def store(self, value):
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("INSERT OR REPLACE INTO sessions VALUES (?,?)",
                                   (value["id"], rc.encode(value)))

    def test_cached_pid_reuse_keeps_live_leases_and_launches_protected(self):
        sid, _ = self.seed(archived=True)
        child, _ = self.seed(archived=True)
        key, child_key = "claude:" + sid, "claude:" + child
        links = self.bridge.session_links
        links.add(key, child_key)
        with links.connect() as db:
            db.execute("INSERT INTO leases VALUES (?,?,?)", (key, 123, 200))
            db.execute("INSERT INTO leases VALUES (?,?,?)", (child_key, 123, 200))

        @rc.relation_metadata_only
        def decisions(bridge):
            return (links.held(key), links.member_held(key),
                    links.check(key, lambda *_: True)["blocked"])

        for age, available, birth in ((1, True, 100), (30, True, 100),
                                      (30, True, 200), (1, False, 200), (None, True, 100)):
            with self.subTest(age=age, available=available, birth=birth):
                processes = rc.ProcessSnapshot({123: {"started": birth}})
                processes.available = available
                self.bridge.processes = processes
                observed = time.monotonic() - age if age is not None else 0
                self.bridge.signals_at = observed
                with mock.patch.object(rc.os, "kill", return_value=None), \
                        mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("per-node ps")) as ps:
                    self.assertEqual(decisions(self.bridge), (True, True, True))
                    # Launch records use the same fail-safe identity check.
                    with links.connect() as db:
                        db.execute("DELETE FROM leases")
                        db.execute("INSERT OR REPLACE INTO launches VALUES (?,?,?,?)",
                                   (key, "fixture", 123, 200))
                    self.assertTrue(launch_blocked(self.bridge, key))
                    self.assertEqual(ps.call_count, 0)
                self.assertEqual(self.bridge.signals_at, observed)
                with links.connect() as db:
                    db.execute("DELETE FROM launches")
                    db.executemany("INSERT OR REPLACE INTO leases VALUES (?,?,?)",
                                   [(key, 123, 200), (child_key, 123, 200)])

    def test_supersede_old_generation_retains_new_live_lease_on_reused_pid(self):
        old, _ = self.seed(updated=time.time() - 90)
        newer, _ = self.seed(started=time.time() - 50, updated=time.time() - 40)
        self.bridge.session_links.add_lineage("claude:" + old, "claude:" + newer)
        with self.bridge.session_links.connect() as db:
            db.execute("INSERT INTO leases VALUES (?,?,?)", ("claude:" + old, 123, 200))
        self.bridge.processes = rc.ProcessSnapshot({123: {"started": 100}})
        observed = self.bridge.signals_at
        with mock.patch.object(rc.os, "kill", return_value=None), \
                mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("ps")) as ps:
            self.assertEqual(self.bridge.supersede_sessions(), 0)
            self.assertLessEqual(ps.call_count, 1)
        self.assertEqual(self.bridge.signals_at, observed)
        self.assertFalse(self.bridge.flag(old).get("archived"))

    def test_stale_signals_skip_supersede_without_refreshing_their_age(self):
        old, _ = self.seed(updated=time.time() - 90)
        self.seed(started=time.time() - 50)
        for observed in (time.monotonic() - 16, 0, time.monotonic() + 5):
            self.bridge.signals_at = observed
            with mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("ps")) as ps:
                self.assertEqual(self.bridge.supersede_sessions(), 0)
                self.assertEqual(ps.call_count, 0)
            self.assertEqual(self.bridge.signals_at, observed)
        self.assertFalse(self.bridge.flag(old).get("archived"))

    def test_cached_mismatch_for_a_gone_pid_can_release_the_lease(self):
        sid, _ = self.seed()
        key = "claude:" + sid
        with self.bridge.session_links.connect() as db:
            db.execute("INSERT INTO leases VALUES (?,?,?)", (key, 123, 200))
        self.bridge.processes = rc.ProcessSnapshot({123: {"started": 100}})

        @rc.relation_metadata_only
        def held(bridge):
            return bridge.session_links.held(key)

        with mock.patch.object(rc.os, "kill", side_effect=ProcessLookupError), \
                mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("ps")):
            self.assertFalse(held(self.bridge))

    def test_newer_completion_clears_absent_transients_but_real_work_still_holds(self):
        sid, native = self.seed(state="waiting", archived=True)
        value = self.bridge._supersede_stored_sessions()[sid]
        value = dict(value, waitingFor="fixture permission", turnEnded=False,
                     unfinishedTodos=True, error="old fixture error")
        self.store(value)
        fresh = dict(value, id=native, updatedAt=rc.timestamp(time.time()),
                     state="finished", status="idle", turnEnded=True)
        for name in ("waitingFor", "unfinishedTodos", "error"):
            fresh.pop(name)
        files = self.bridge.file_accounts[self.bridge.default_account]
        with mock.patch.object(files, "find", return_value=(fresh, None)), \
                mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("ps")), \
                mock.patch.object(self.bridge, "inspect_session", side_effect=AssertionError("inspect")):
            self.assertTrue(self.bridge.relation_closed("claude:" + sid))
            current = self.bridge.relation_session(sid)
            self.assertTrue(current["turnEnded"])
            for name in ("waitingFor", "unfinishedTodos", "error"):
                self.assertNotIn(name, current)
            self.bridge.pending["fixture"] = {"request": {"sessionId": sid}}
            self.assertFalse(self.bridge.relation_closed("claude:" + sid))
            self.bridge.pending.clear()
            self.bridge.runtimes[sid] = SimpleNamespace(status="busy")
            try:
                self.assertFalse(self.bridge.relation_closed("claude:" + sid))
            finally:
                self.bridge.runtimes.pop(sid)
            self.assertTrue(self.bridge.relation_closed("claude:" + sid))
            # An older native view must not erase a newer persisted wait.
            fresh["updatedAt"] = rc.timestamp(time.time() - 3600)
            self.assertFalse(self.bridge.relation_closed("claude:" + sid))

    def test_seen_codex_native_only_and_cached_archive_need_current_metadata(self):
        native = str(uuid.uuid4())
        sid, key = "cdx:" + native, "codex:" + native
        thread = {"id": native, "cwd": str(self.work), "createdAt": 100, "updatedAt": 200,
                  "status": {"type": "idle"}, "archived": False}
        with mock.patch.object(self.bridge.codex, "call", return_value={"thread": thread}) as call, \
                mock.patch.object(self.bridge.codex, "session", side_effect=AssertionError("full session")), \
                mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("ps")):
            self.assertIs(self.bridge.relation_closed(key, seen=True), False)
            call.assert_called_once_with("thread/read", {"threadId": native, "includeTurns": False})
            self.store({"id": sid, "backend": "codex", "nativeId": native,
                        "state": "finished", "status": "idle", "archived": True})
            with self.bridge.lock, self.bridge.db:
                self.bridge.db.execute("INSERT OR REPLACE INTO session_flags(id,archived) VALUES (?,1)", (sid,))
            thread.update(status={"type": "active", "activeFlags": []}, updatedAt=300)
            self.assertIs(self.bridge.relation_closed(key, seen=True), False)

    def test_codex_native_missing_and_unavailable_are_distinct(self):
        native = str(uuid.uuid4())
        key = "codex:" + native
        for error, expected in ((rc.ApiError(404, "session_not_found", "fixture"), True),
                                (rc.ApiError(503, "codex_protocol_unsupported", "fixture"), None),
                                (rc.ApiError(404, "account_not_found", "fixture"), None)):
            with self.subTest(code=error.code), \
                    mock.patch.object(self.bridge.codex, "call", side_effect=error) as call:
                self.assertIs(self.bridge.relation_closed(key, seen=True), expected)
                call.assert_called_once_with("thread/read", {"threadId": native, "includeTurns": False})
        with mock.patch.object(self.bridge.codex, "call", side_effect=rc.ApiError(404, "session_not_found", "fixture")):
            self.assertIsNone(self.bridge.relation_closed(key, seen=False))
            sid = "cdx:" + native
            self.bridge.pending["fixture"] = {"request": {"sessionId": sid}}
            self.assertIs(self.bridge.relation_closed(key, seen=True), False)
            self.bridge.pending.clear()
            self.bridge.runtimes[sid] = SimpleNamespace(status="busy")
            try:
                self.assertIs(self.bridge.relation_closed(key, seen=True), False)
            finally:
                self.bridge.runtimes.pop(sid)

    def test_codex_archive_without_native_archive_evidence_is_unknown(self):
        native = str(uuid.uuid4())
        sid, key = "cdx:" + native, "codex:" + native
        self.store({"id": sid, "backend": "codex", "state": "finished", "status": "idle"})
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("INSERT OR REPLACE INTO session_flags(id,archived) VALUES (?,1)", (sid,))
        thread = {"id": native, "status": {"type": "idle"}}
        with mock.patch.object(self.bridge.codex, "call", return_value={"thread": thread}):
            self.assertIsNone(self.bridge.relation_closed(key, seen=True))
            thread["archived"] = True
            self.assertIs(self.bridge.relation_closed(key, seen=True), True)
            self.bridge.pending["fixture"] = {"request": {"sessionId": sid}}
            self.assertIs(self.bridge.relation_closed(key, seen=True), False)
            self.bridge.pending.clear()

    def test_antigravity_cache_miss_is_unknown_and_native_active_beats_archived(self):
        sid, key = "agy:fixture-child", "antigravity:agy:fixture-child"
        self.assertIsNone(self.bridge.relation_closed(key, seen=True))
        self.store({"id": sid, "backend": "antigravity", "state": "finished", "status": "idle"})
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("INSERT OR REPLACE INTO session_flags(id,archived) VALUES (?,1)", (sid,))
        self.bridge.agy.native = [{"sessionId": "fixture-child", "cwd": str(self.work),
                                   "status": "active", "state": "running", "updatedAt": rc.timestamp(time.time())}]
        with mock.patch.object(self.bridge.agy, "list_native", side_effect=AssertionError("CLI discovery")):
            self.assertIs(self.bridge.relation_closed(key, seen=True), False)
            self.store({"id": sid, "backend": "antigravity", "state": "waiting", "status": "busy",
                        "updatedAt": rc.timestamp(time.time() - 600), "turnEnded": False, "waitingFor": "old"})
            self.bridge.agy.native[0].update(status="idle", state="finished")
            self.assertIs(self.bridge.relation_closed(key, seen=True), True)

    def test_opencode_already_uses_native_metadata_not_the_local_cache(self):
        key = "opencode:ses_fixture"
        payload = json.dumps({"id": "ses_fixture", "time": {"archived": 0}})
        with mock.patch.object(rc, "urlopen", return_value=io.StringIO(payload)) as get:
            self.assertIs(self.bridge.relation_closed(key, seen=True), False)
            get.assert_called_once()
        with mock.patch.object(rc, "urlopen", side_effect=rc.HTTPError("http://fixture", 404, "fixture", None, None)):
            self.assertIs(self.bridge.relation_closed(key, seen=True), True)
            self.assertIsNone(self.bridge.relation_closed(key, seen=False))
        with mock.patch.object(rc, "urlopen", side_effect=OSError("fixture unavailable")):
            self.assertIsNone(self.bridge.relation_closed(key, seen=True))


class ArchiveLeaseRegressionTest(unittest.TestCase):
    setUp = archives.AutoArchiveTest.setUp
    open = archives.AutoArchiveTest.open
    transcript = archives.AutoArchiveTest.transcript
    value = archives.AutoArchiveTest.value

    def test_relation_only_refresh_reuses_live_state_without_host_discovery(self):
        live = {"ses_fixture": {"backend": "opencode", "liveKind": "interactive"}}
        self.bridge.process_live = live
        observed = self.bridge.signals_at

        @rc.relation_metadata_only
        def refresh(bridge):
            bridge.refresh_snapshot(force=True)

        with mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("ps")), \
                mock.patch.object(rc, "process_environments", side_effect=AssertionError("environment")), \
                mock.patch.object(rc, "process_cwd", side_effect=AssertionError("cwd")), \
                mock.patch.object(rc, "process_open_files", side_effect=AssertionError("lsof")), \
                mock.patch.object(self.bridge, "_process_signals", side_effect=AssertionError("signals")), \
                mock.patch.object(self.bridge, "_refresh_process_workers", side_effect=AssertionError("workers")), \
                mock.patch.object(self.bridge.agy, "refresh_async", side_effect=AssertionError("CLI")):
            refresh(self.bridge)
        self.assertTrue(self.bridge._snapshot_scan_ok)
        self.assertIs(self.bridge.process_live, live)
        self.assertEqual(self.bridge.signals_at, observed)

    def test_auto_archive_holds_live_lease_with_stale_unknown_or_reused_snapshot(self):
        sid, _ = self.transcript(age=3600)
        self.bridge.refresh_snapshot(force=True)
        with self.bridge.session_links.connect() as db:
            db.execute("INSERT INTO leases VALUES (?,?,?)", ("claude:" + sid, 123, 200))
        indexes = {aid: list(files.index or []) for aid, files in self.bridge.file_accounts.items()}
        for age, available in ((1, True), (30, True), (None, True), (1, False)):
            with self.subTest(age=age, available=available):
                self.bridge.processes = rc.ProcessSnapshot({123: {"started": 100}})
                self.bridge.processes.available = available
                observed = time.monotonic() - age if age is not None else 0
                self.bridge.signals_at = observed
                with mock.patch.object(rc.os, "kill", return_value=None), \
                        mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("ps")) as ps:
                    self.assertEqual(self.bridge.auto_archive(indexes), 0)
                    self.assertLessEqual(ps.call_count, 1)
                self.assertFalse(self.bridge.flag(sid).get("archived"))
                self.assertEqual(self.bridge.signals_at, observed)


@rc.relation_metadata_only
def launch_blocked(bridge, key):
    return bridge.session_links.check(key, lambda *_: True)["blocked"]


if __name__ == "__main__":
    unittest.main()
