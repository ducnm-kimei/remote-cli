"""114: account windows select metadata before opening transcript content."""
import json
import io
import os
from pathlib import Path
import tempfile
import time
import threading
import unittest
import uuid
from unittest import mock

from test_bridge import ROOT, rc, lock_database, isolate_bridge_home


class SessionListPolicyTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="list-policy-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        isolate_bridge_home(self, self.home)
        self.configs = [self.home / name for name in (".claude", ".claude-other")]
        for config in self.configs:
            (config / "projects/fixture").mkdir(parents=True)
        probe = mock.patch.object(rc, "process_snapshot", return_value={})
        probe.start()
        self.addCleanup(probe.stop)
        self.bridge = rc.Bridge("fixture", state=self.work / "state", home=self.home,
            alias_output="alias other='CLAUDE_CONFIG_DIR=$HOME/.claude-other claude'",
            binary=False, agy_binary=False, auto_archive_minutes=0)
        self.addCleanup(self.bridge.close)
        lock_database(self)
        self.clock = time.time() - 1000

    def test_codex_entries_own_sql_lock_and_leave_rpc_unlocked(self):
        adapter = self.bridge.codex
        native = str(uuid.uuid4())
        thread = {"id": native, "cwd": str(self.work), "createdAt": int(self.clock),
                  "updatedAt": int(self.clock), "status": {"type": "idle"}, "source": "cli"}

        def rpc(method, params):
            self.assertFalse(self.bridge.lock._is_owned(), method)
            self.assertEqual(method, "thread/read")
            return {"thread": thread}

        def pages(method, params):
            self.assertFalse(self.bridge.lock._is_owned(), method)
            self.assertEqual(method, "thread/list")
            return [] if params["archived"] else [[thread]]

        with mock.patch.object(adapter, "pages", side_effect=pages) as page_rpc, mock.patch.object(
                adapter, "call", side_effect=rpc) as call, mock.patch.object(adapter, "response_metadata"):
            self.assertEqual(adapter.normalize(thread)["id"], "cdx:" + native)
            self.assertEqual(adapter.session("cdx:" + native)["id"], "cdx:" + native)
            rows, cursor = adapter.session_page(200, None, None, None)
            self.assertEqual([row["id"] for row in rows], ["cdx:" + native])
            self.assertIsNone(cursor)
            # Closing must reject late public entry before RPC and before SQL.
            self.bridge.close()
            page_rpc.reset_mock()
            call.reset_mock()
            for operation in (lambda: adapter.session_page(200, None, None, None),
                              lambda: adapter.normalize(thread), lambda: adapter.session("cdx:" + native)):
                with self.subTest(operation=operation), self.assertRaises(rc.ApiError) as error:
                    operation()
                self.assertEqual(error.exception.code, "bridge_closed")
            page_rpc.assert_not_called()
            call.assert_not_called()

    def test_codex_session_rpc_finishing_after_close_never_touches_sqlite(self):
        entered, release = threading.Event(), threading.Event()
        failures = []
        native = str(uuid.uuid4())
        row = {"id": native, "cwd": str(self.work), "createdAt": int(self.clock),
               "updatedAt": int(self.clock), "status": {"type": "idle"}, "source": "cli"}

        def rpc(*args, **kwargs):
            self.assertFalse(self.bridge.lock._is_owned())
            entered.set()
            if not release.wait(5):
                raise AssertionError("Read RPC barrier was not released")
            return {"thread": row}

        def session():
            try:
                self.bridge.codex.session("cdx:" + native)
            except BaseException as error:
                failures.append(error)

        with mock.patch.object(self.bridge.codex, "call", side_effect=rpc):
            thread = threading.Thread(target=session)
            thread.start()
            try:
                self.assertTrue(entered.wait(2))
                self.bridge.close()
                self.assertTrue(self.bridge.db.closed)
            finally:
                release.set()
                thread.join(3)
            self.assertFalse(thread.is_alive())
        self.assertEqual(len(failures), 1)
        self.assertIsInstance(failures[0], rc.ApiError)
        self.assertEqual(failures[0].code, "bridge_closed")

    def test_codex_window_cursor_serializes_native_discovery_while_database_is_open(self):
        go, attempted, completed = (threading.Event() for _ in range(3))
        failures = []
        raw = self.bridge.db.connection
        original_note = raw.note
        original_remember = self.bridge.remember_opencode_session
        first = True

        def remember(row):
            attempted.set()
            original_remember(row)

        def upstream(request, timeout):
            rows = [{"id": "ses_native_probe", "directory": str(self.work)}] if (
                isinstance(request, str) and "/experimental/session" in request) else []
            response = io.BytesIO(json.dumps(rows).encode() if isinstance(request, str) else b'')
            response.headers = {}
            return response

        def native():
            try:
                if not go.wait(3):
                    raise AssertionError("Codex cursor did not enter its barrier")
                self.bridge.opencode_permissions.consume(io.BytesIO(
                    b'data: {"payload":{"type":"server.connected"}}\n\n'))
            except BaseException as error:
                failures.append(error)
            finally:
                completed.set()

        def note(sql):
            nonlocal first
            original_note(sql)
            if first and sql == "SELECT value FROM sessions WHERE id=?":
                first = False
                # Python-side barrier after native execute, before cursor read.
                go.set()
                self.assertTrue(attempted.wait(2))
                self.assertFalse(completed.is_set())
                self.assertFalse(self.bridge.closed.is_set())

        thread = threading.Thread(target=native, name="native-discovery-cursor-regression")
        with mock.patch.object(rc, "urlopen", side_effect=upstream), mock.patch.object(
                self.bridge, "remember_opencode_session", side_effect=remember):
            raw.note = note
            thread.start()
            try:
                self.test_codex_only_reads_turns_for_combined_window_and_live_extras()
            finally:
                go.set()
                thread.join(3)
                raw.note = original_note
            self.assertFalse(thread.is_alive())
        self.assertFalse(first)
        self.assertEqual(failures, [])
        self.assertFalse(self.bridge.closed.is_set())
        with self.bridge.lock:
            self.assertEqual(self.bridge.db.execute(
                "SELECT directory FROM opencode_automation_context WHERE session='ses_native_probe'"
            ).fetchone(), (str(self.work),))

    def transcripts(self, config, count=60):
        paths = []
        for index in range(count):
            path = config / "projects/fixture" / (str(uuid.UUID(int=index + 1)) + ".jsonl")
            path.write_text(json.dumps({"type": "user", "cwd": str(self.work),
                "message": {"content": "Request"}}) + '\n{"type":"result"}\n')
            os.utime(path, (self.clock + index, self.clock + index))
            paths.append(path)
        return paths

    def test_two_accounts_get_fifty_each_across_main_and_archive_without_extra_reads(self):
        paths = [self.transcripts(config) for config in self.configs]
        aids = [rc.account_id(config.resolve()) for config in self.configs]
        for aid in aids:
            for path in paths[0][35:]:
                with self.bridge.lock:
                    self.bridge.set_archive(aid + ":" + path.stem, True, self.clock, manual=True)
        original, opened = Path.open, set()
        def bounded(path, *args, **kwargs):
            if path.suffix == ".jsonl":
                self.assertNotIn(path, {row for rows in paths for row in rows[:10]})
                opened.add(path)
            return original(path, *args, **kwargs)
        with mock.patch.object(Path, "open", bounded):
            main, cursor = self.bridge.session_page("claude", order="assistant_response")
            archived, archive_cursor = self.bridge.session_page("claude", archived=True, order="assistant_response")
        self.assertIsNone(cursor)
        self.assertIsNone(archive_cursor)
        self.assertEqual(len(opened), 100)
        for aid in aids:
            rows = [row for row in main + archived if row["account"] == aid]
            self.assertEqual(len(rows), 50)
            self.assertEqual({row["nativeId"] for row in rows}, {path.stem for path in paths[0][10:]})
        self.assertEqual([row["updatedAt"] for row in main], sorted((row["updatedAt"] for row in main), reverse=True))

    def test_old_running_and_waiting_sessions_are_always_added(self):
        paths = self.transcripts(self.configs[0])
        aid = self.bridge.default_account
        busy, waiting = (aid + ":" + path.stem for path in paths[:2])
        self.bridge.runtimes[busy] = mock.Mock(status="busy", process=None)
        self.bridge.pending["permission"] = {"request": {"sessionId": waiting}}
        self.addCleanup(self.bridge.runtimes.clear)
        self.addCleanup(self.bridge.pending.clear)
        rows, cursor = self.bridge.session_page("claude")
        self.assertIsNone(cursor)
        self.assertEqual(len(rows), 52)
        self.assertEqual({row["id"] for row in rows[-2:]}, {busy, waiting})

    def test_disk_keeps_pagination_past_the_list_window(self):
        self.transcripts(self.configs[0], 65)
        first = self.bridge.disk_page(limit=40)
        second = self.bridge.disk_page(limit=40, before=first["nextCursor"])
        self.assertEqual(len(first["sessions"]), 40)
        self.assertEqual(len(second["sessions"]), 25)
        self.assertIsNone(second["nextCursor"])

    def test_antigravity_uses_one_window_before_archive_filters(self):
        self.bridge.agy.native = [{"sessionId": str(index), "cwd": str(self.work),
            "updatedAt": rc.timestamp(self.clock + index), "state": "waiting" if index == 0 else "idle"}
            for index in range(60)]
        for index in range(35, 60):
            with self.bridge.lock:
                self.bridge.set_archive("agy:" + str(index), True, self.clock, manual=True)
        rows, cursor = self.bridge.session_page("antigravity", archived=None)
        self.assertIsNone(cursor)
        self.assertEqual(len(rows), 51)
        self.assertEqual({row["id"] for row in rows}, {"agy:" + str(index) for index in [0, *range(10, 60)]})

    def test_codex_only_reads_turns_for_combined_window_and_live_extras(self):
        bridge = self.bridge
        adapter = bridge.codex
        threads = [{"id": str(uuid.UUID(int=index + 1)), "cwd": str(self.work),
            "createdAt": int(self.clock), "updatedAt": int(self.clock) + index,
            "status": {"type": "active", "activeFlags": ["waitingOnApproval"]} if index == 0 else {"type": "idle"},
            "source": "cli"} for index in range(60)]
        def pages(method, params):
            self.assertEqual(method, "thread/list")
            return [threads[35:] if params["archived"] else threads[:35]]
        with mock.patch.object(adapter, "pages", side_effect=pages), mock.patch.object(
                adapter, "response_metadata") as history:
            rows, cursor = adapter.session_page(200, None, None, None)
        self.assertIsNone(cursor)
        self.assertEqual(len(rows), 51)
        self.assertEqual(history.call_count, 51)
        self.assertNotIn("cdx:" + threads[1]["id"], {call.args[0]["id"] for call in history.call_args_list})
