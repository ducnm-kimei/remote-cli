"""Task 158: the shared SQLite connection must never call back into Python.

A ``set_trace_callback`` on the shared connection made SQLite re-enter Python while
holding the connection mutex. A thread holding the GIL that touched the same
connection then waited for a thread that waited for the GIL: the bridge stood still
(native backtrace on the HP: ``sqlite3_step`` -> ``PyGILState_Ensure`` against
``pthread_mutex_lock`` in libsqlite3).
"""
import unittest

import test_bridge as helpers

rc = helpers.rc


class DbReentryTest(unittest.TestCase):
    tearDown = helpers.BridgeTest.tearDown
    request = helpers.BridgeTest.request

    def setUp(self):
        helpers.BridgeTest.setUp(self)
        # The suite audits lock use through LockedConnection; these tests need the real connection.
        self.raw = self.bridge.db.connection

    def test_connection_reports_writes_without_a_sqlite_callback(self):
        self.assertIsInstance(self.raw, rc.BridgeConnection)
        seen = []
        self.raw.note = seen.append
        with self.bridge.lock:
            self.raw.execute("SELECT 1").fetchone()
            self.raw.execute("UPDATE sessions SET value=value WHERE id='none'")
        self.assertEqual(["SELECT 1", "UPDATE sessions SET value=value WHERE id='none'"], seen)

    def test_session_write_still_drops_the_native_index(self):
        self.bridge._native_map_cache = {"stale": True}
        generation = self.bridge._native_map_generation
        with self.bridge.lock:
            self.bridge.db.execute("UPDATE sessions SET value=value WHERE id='none'")
        self.assertIsNone(self.bridge._native_map_cache)
        self.assertEqual(generation + 1, self.bridge._native_map_generation)
        self.bridge._native_map_cache = {"fresh": True}
        with self.bridge.lock:
            self.bridge.db.execute("SELECT value FROM sessions WHERE id='none'").fetchone()
        self.assertEqual({"fresh": True}, self.bridge._native_map_cache)

    def test_bridge_never_installs_a_sqlite_trace_callback(self):
        # Reproduced on the HP: a Python trace callback on the shared connection
        # deadlocks the bridge under concurrent load. Observe writes in Python instead.
        source = (helpers.ROOT / "bridge" / "rc_bridge.py").read_text()
        self.assertNotIn("set_trace_callback", source.replace("``set_trace_callback``", ""))

    def test_native_session_reads_sqlite_under_the_bridge_lock(self):
        class Spy:
            def __init__(self, inner, lock):
                self.inner, self.lock, self.unlocked = inner, lock, []

            def execute(self, *args):
                if not self.lock._is_owned():
                    self.unlocked.append(args[0])
                return self.inner.execute(*args)

            def __getattr__(self, name):
                return getattr(self.inner, name)
        spy = Spy(self.bridge.db, self.bridge.lock)
        self.bridge.db = spy
        try:
            self.bridge.file_accounts = {"": type("A", (), {"find": staticmethod(lambda native: None)})()}
            self.bridge.native_session("missing", "")
        finally:
            self.bridge.db = spy.inner
        self.assertEqual([], spy.unlocked)


if __name__ == "__main__":
    unittest.main()
