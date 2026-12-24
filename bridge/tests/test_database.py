from concurrent.futures import ThreadPoolExecutor
import json
import sqlite3
import threading
import traceback
import unittest
from unittest import mock

import test_bridge as helpers

rc = helpers.rc


class LockedCursor:
    def __init__(self, cursor, check):
        self.cursor, self.check = cursor, check

    @property
    def rowcount(self):
        return self.cursor.rowcount

    def fetchone(self):
        self.check()
        return self.cursor.fetchone()

    def fetchall(self):
        self.check()
        return self.cursor.fetchall()

    def __iter__(self):
        return self

    def __next__(self):
        self.check()
        return next(self.cursor)


class LockedConnection:
    """Fail at the offending call if production code escapes the bridge lock."""
    def __init__(self, connection, lock):
        self.connection, self.lock = connection, lock
        self.on_execute = None
        self.violations = []
        self.closed = False

    def check(self):
        problem = ("SQLite access without the bridge lock" if not self.lock._is_owned() else
                   "SQLite access after connection close" if self.closed else None)
        if problem:
            self.violations.append(problem + "\n" + "".join(traceback.format_stack(limit=8)))
            raise AssertionError(problem)

    def execute(self, *args):
        self.check()
        if self.on_execute:
            self.on_execute(args[0])
        return LockedCursor(self.connection.execute(*args), self.check)

    def commit(self):
        self.check()
        return self.connection.commit()

    def executemany(self, *args):
        self.check()
        return LockedCursor(self.connection.executemany(*args), self.check)

    def set_trace_callback(self, callback):
        self.check()
        return self.connection.set_trace_callback(callback)

    @property
    def total_changes(self):
        self.check()
        return self.connection.total_changes

    def __enter__(self):
        self.check()
        self.connection.__enter__()
        return self

    def __exit__(self, *args):
        self.check()
        return self.connection.__exit__(*args)

    def close(self):
        self.check()
        result = self.connection.close()
        self.closed = True
        return result


class DatabaseTest(unittest.TestCase):
    tearDown = helpers.BridgeTest.tearDown
    request = helpers.BridgeTest.request

    def setUp(self):
        helpers.BridgeTest.setUp(self)
        self.session = self.bridge.create({"backend": "antigravity", "directory": str(self.work)})

    def message(self, mid):
        return {"id": mid, "role": "user", "createdAt": rc.now(),
                "parts": [{"id": mid + ":0", "type": "text", "text": "fixture"}]}

    def test_wal_and_ten_second_busy_timeout(self):
        with self.bridge.lock:
            self.assertEqual(self.bridge.db.execute("PRAGMA journal_mode").fetchone()[0], "wal")
            self.assertEqual(self.bridge.db.execute("PRAGMA busy_timeout").fetchone()[0], 10000)

    def test_workers_and_http_serialize_queries_cursor_reads_and_writes(self):
        sid = self.session["id"]
        self.bridge.agy.link(sid, "native-fixture")
        start = threading.Barrier(5)

        def worker(index):
            start.wait(timeout=15)
            for turn in range(10):
                self.bridge.store_message(sid, self.message("worker-%d-%d" % (index, turn)))
                self.bridge.agy.link(sid, "native-fixture")
                self.assertEqual(self.bridge.agy.conversation(sid), "native-fixture")
                self.assertTrue(self.bridge.agy.managed(sid))
                self.bridge.agy.sessions()
                self.bridge.agy.messages(self.session, 100, None)

        with ThreadPoolExecutor(max_workers=4) as pool:
            futures = [pool.submit(worker, index) for index in range(4)]
            start.wait(timeout=15)
            for _ in range(10):
                status, _ = self.request("GET", "/sessions/" + sid + "/messages")
                self.assertEqual(status, 200)
            for future in futures:
                future.result(timeout=15)
        self.assertEqual(len(self.bridge.messages(sid, 100, None)), 40)

    def test_external_writer_contention_keeps_reads_available_and_eventually_commits(self):
        sid = self.session["id"]
        path = str(self.state / "bridge.sqlite3")
        blocker = sqlite3.connect(path, isolation_level=None)
        reader = sqlite3.connect(path, timeout=0.1)
        attempted = threading.Event()
        self.bridge.db.on_execute = lambda sql: attempted.set() if sql.startswith("INSERT") else None
        try:
            blocker.execute("BEGIN IMMEDIATE")
            with ThreadPoolExecutor(max_workers=1) as pool:
                future = pool.submit(self.bridge.store_message, sid, self.message("contended"))
                try:
                    self.assertTrue(attempted.wait(timeout=15))
                    self.assertEqual(reader.execute("SELECT count(*) FROM sessions").fetchone()[0], 1)
                    self.assertFalse(future.done())
                finally:
                    blocker.rollback()
                future.result(timeout=15)
            messages = reader.execute("SELECT value FROM messages WHERE id='contended'").fetchall()
            self.assertEqual(json.loads(messages[0][0])["id"], "contended")
        finally:
            blocker.close()
            reader.close()

    def test_late_workers_cannot_access_the_closed_connection(self):
        self.bridge.completion_watch[self.session["id"]] = None
        self.bridge.close()
        sid = self.session["id"]
        for action in (
                lambda: self.bridge.store_message(sid, self.message("late")),
                lambda: self.bridge.agy.link(sid, "native-fixture"),
                lambda: self.bridge.agy.conversation(sid),
                lambda: self.bridge.agy.managed(sid),
                lambda: self.bridge.messages(sid, 100, None),
                lambda: self.bridge.auto_archive({}),
                self.bridge.cleanup_handoffs,
                self.bridge.run_due_resumes,
                self.bridge.poll_completed_sessions,
                lambda: self.bridge._process_signals({}, set(), {}, {}, {})):
            with self.assertRaises(rc.ApiError) as failure:
                action()
            self.assertEqual(failure.exception.code, "bridge_closed")

    def test_cleanup_select_finishes_before_close_and_retired_workers_exit(self):
        entered, release, closing = threading.Event(), threading.Event(), threading.Event()
        bridge, connection = self.bridge, self.bridge.db

        def select(sql):
            if sql.startswith("SELECT id FROM handoff_packets"):
                entered.set()
                if not release.wait(5):
                    raise AssertionError("Cleanup SELECT was not released")

        def close():
            closing.set()
            bridge.close()

        connection.on_execute = select
        with ThreadPoolExecutor(max_workers=2) as pool:
            cleanup = pool.submit(bridge.cleanup_handoffs)
            try:
                self.assertTrue(entered.wait(5))
                closed = pool.submit(close)
                self.assertTrue(closing.wait(5))
                self.assertFalse(connection.closed)
                self.assertFalse(closed.done())
            finally:
                release.set()
            cleanup.result(timeout=5)
            closed.result(timeout=15)
        self.assertTrue(connection.closed)
        self.assertTrue(all(not thread.is_alive() for thread in (
            bridge.resume_timer, bridge.scanner, bridge.reaper, bridge.mcp_thread)))
        self.assertEqual(connection.violations, [])

    def test_scan_resuming_after_close_rejects_before_touching_sqlite(self):
        entered, release = threading.Event(), threading.Event()

        def probe():
            entered.set()
            if not release.wait(timeout=15):
                raise AssertionError("The scan probe was not released")
            return {}

        with mock.patch.object(rc, "process_snapshot", side_effect=probe), ThreadPoolExecutor(max_workers=1) as pool:
            scan = pool.submit(self.bridge.refresh_snapshot, force=True)
            try:
                self.assertTrue(entered.wait(timeout=15))
                self.bridge.close()
            finally:
                release.set()
            with self.assertRaises(rc.ApiError) as failure:
                scan.result(timeout=15)
            self.assertEqual(failure.exception.code, "bridge_closed")
