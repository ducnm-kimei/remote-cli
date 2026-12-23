"""Regressions for real SQL/cursor lifetime violations found by lifecycle audit."""
import threading
from pathlib import Path
import subprocess
import sys
import unittest

import test_bridge as helpers
import test_opencode_lifecycle as lifecycle
import test_session_links as trees

rc = helpers.rc


class SharedDatabaseLifecycleTest(unittest.TestCase):
    make_bridge = lifecycle.OpenCodeLifecycleTest.make_bridge
    capture = lifecycle.OpenCodeLifecycleTest.capture
    stop = lifecycle.OpenCodeLifecycleTest.stop
    join = lifecycle.OpenCodeLifecycleTest.join

    def setUp(self):
        lifecycle.OpenCodeLifecycleTest.setUp(self)
        with self.bridge.lock:
            self.bridge.db.execute("CREATE TABLE sessions(id TEXT PRIMARY KEY,value TEXT)")
            self.bridge.db.execute("CREATE TABLE session_flags(id TEXT PRIMARY KEY,archived INTEGER,"
                "archived_by TEXT,archived_at TEXT,restored_at TEXT,activity_at REAL,viewed_at REAL,"
                "archive_activity REAL,restore_hold REAL,archive_reason TEXT,force_closed_at REAL)")
            self.bridge.db.commit()

    def test_flag_cursor_cannot_resume_after_close(self):
        # Pause AFTER native execute, BEFORE fetchone. This uses the real
        # BridgeConnection and its Python-side note, never a SQLite callback.
        self.bridge.db = raw = self.bridge.db.connection
        entered, release, closing, finished = (threading.Event() for _ in range(4))

        def note(statement):
            if statement.startswith("SELECT archived,"):
                entered.set()
                if not release.wait(5):
                    raise AssertionError("Cursor barrier was not released")

        def close():
            closing.set()
            self.bridge.close()
            finished.set()

        raw.note = note
        reader = threading.Thread(target=lambda: self.capture(lambda: self.bridge.flag("ses_test")))
        closer = threading.Thread(target=lambda: self.capture(close))
        reader.start()
        try:
            self.assertTrue(entered.wait(2))
            closer.start()
            self.assertTrue(closing.wait(2))
            # On the buggy path close can finish while a real cursor is live;
            # releasing the reader then raises ProgrammingError in fetchone.
            if self.bridge.lock.acquire(blocking=False):
                self.bridge.lock.release()
                self.join(closer)
                self.assertTrue(finished.is_set())
            else:
                self.assertFalse(finished.is_set())
        finally:
            release.set()
            self.join(reader)
            if closer.ident is not None:
                self.join(closer)
        self.assertEqual(self.errors, [])

    def test_directory_and_flag_reject_late_calls_before_touching_sqlite(self):
        self.bridge.close()
        for operation in (lambda: self.bridge._stored_directory("opencode:ses_test"),
                          lambda: self.bridge.relation_session("ses_test"),
                          lambda: self.bridge.flag("ses_test")):
            with self.subTest(operation=operation):
                with self.assertRaises(rc.ApiError) as error:
                    operation()
                self.assertEqual(error.exception.code, "bridge_closed")
        self.assertEqual(self.bridge.db.violations, [])

    def test_existing_force_archive_route_obeys_database_lock_and_cursor_audit(self):
        case = trees.BridgeTreeTest(
            "test_only_handoff_uses_takeover_and_invalid_references_never_create_edges")
        original_open = case.open

        def open_bridge(**options):
            original_open(**options)
            helpers.lock_database(case)

        case.open = open_bridge
        result = unittest.TestResult()
        case.run(result)
        self.assertFalse(result.errors, "\n".join(trace for _, trace in result.errors))
        self.assertFalse(result.failures, "\n".join(trace for _, trace in result.failures))
        self.assertEqual(case.bridge.db.violations, [])

    def test_bounded_shared_cursor_stress_subprocess(self):
        names = ["test_flag_cursor_cannot_resume_after_close",
                 "test_directory_and_flag_reject_late_calls_before_touching_sqlite",
                 "test_existing_force_archive_route_obeys_database_lock_and_cursor_audit"]
        result = subprocess.run(
            [sys.executable, "-X", "faulthandler", str(Path(__file__).with_name("lifecycle_diagnostic.py")),
             *["test_shared_db_lifecycle.SharedDatabaseLifecycleTest." + name for name in names],
             "--repeat", "8", "--count", "24", "--seconds", "45", "--isolate",
             "--log", "bridge/diagnostics/round2-cursor-stress.log"],
            cwd=str(helpers.ROOT), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("Exception in thread", result.stderr)


if __name__ == "__main__":
    unittest.main()
