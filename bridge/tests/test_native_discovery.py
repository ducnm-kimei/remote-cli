"""Native relationship scans stay incremental, local and safe during refreshes."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from pathlib import Path
import threading
import time
import unittest
from unittest import mock

import test_auto_archive as archives
from test_bridge import rc
import test_session_links as trees


class NativeDiscoveryTest(unittest.TestCase):
    setUp = archives.AutoArchiveTest.setUp
    open = archives.AutoArchiveTest.open
    transcript = archives.AutoArchiveTest.transcript
    value = archives.AutoArchiveTest.value
    flag = archives.AutoArchiveTest.flag
    request = trees.BridgeTreeTest.request
    archive_request = trees.BridgeTreeTest.archive_request

    def indexes(self):
        return {self.bridge.default_account: rc.ClaudeFiles(self.config / "projects").entries()}

    def child(self, transcript, name="pending"):
        directory = transcript.parent / transcript.stem / "subagents"
        directory.mkdir(parents=True, exist_ok=True)
        path = directory / ("agent-" + name + ".jsonl")
        path.write_text('{"type":"assistant","message":{"content":[{"type":"tool_use","id":"pending"}]}}\n')
        return path

    def test_2200_children_second_scan_has_no_writes_and_less_cpu_work(self):
        parent, transcript = self.transcript()
        for index in range(2200):
            self.child(transcript, str(index))
        indexes, links = self.indexes(), self.bridge.session_links
        connect, statements, changes = links.connect, [], []

        @contextmanager
        def tracked():
            with connect() as db:
                db.set_trace_callback(statements.append)
                before = db.total_changes
                yield db
                changes.append(db.total_changes - before)

        with mock.patch.object(links, "connect", side_effect=tracked) as connections, \
                mock.patch.object(links, "add", side_effect=AssertionError("Per-child transaction")):
            started = time.process_time()
            self.assertEqual(self.bridge.discover_native_children(indexes), 2200)
            first = time.process_time() - started
            self.assertEqual(connections.call_count, 1)
            self.assertGreater(changes.pop(), 4400)
            self.assertEqual(sum(statement == "BEGIN IMMEDIATE" for statement in statements), 1)
            statements.clear()
            started = time.process_time()
            self.assertEqual(self.bridge.discover_native_children(indexes), 0)
            second = time.process_time() - started
            self.assertEqual(connections.call_count, 2)
        self.assertEqual(changes, [0])
        self.assertFalse(any(sql.startswith(("INSERT", "UPDATE", "DELETE", "REPLACE")) for sql in statements))
        # CPU time excludes scheduling delays on busy hosts; SQL counts above
        # establish the improvement independently of wall-clock noise.
        self.assertLess(second, first * .85, (first, second))
        self.assertEqual(len(self.bridge.relation_snapshot()["edges"]), 2200)
        self.assertFalse(self.flag(parent).get("archived", False))

    def test_changed_path_only_updates_native_path_and_preserves_opener_and_release(self):
        parent, transcript = self.transcript()
        path = self.child(transcript)
        self.bridge.discover_native_children(self.indexes())
        links = self.bridge.session_links
        root = self.bridge.relation_key("claude", parent)
        with links.connect() as db:
            db.execute("UPDATE releases SET at=123 WHERE id=?", (root,))
        project = self.project.with_name("moved")
        project.mkdir()
        transcript.rename(project / transcript.name)
        path.parent.parent.rename(project / transcript.stem)
        connect, changes = links.connect, []

        @contextmanager
        def tracked():
            with connect() as db:
                yield db
                changes.append(db.total_changes)

        with mock.patch.object(links, "connect", side_effect=tracked):
            self.assertEqual(self.bridge.discover_native_children(self.indexes()), 0)
        self.assertEqual(changes, [1])
        with links.connect() as db:
            self.assertEqual(db.execute("SELECT opener FROM edges").fetchone(), (root,))
            self.assertEqual(db.execute("SELECT at FROM releases WHERE id=?", (root,)).fetchone(), (123,))
            self.assertEqual(db.execute("SELECT path FROM native_children").fetchone(),
                             (str(project / transcript.stem / "subagents" / path.name),))

    def test_native_batch_cannot_reparent_or_create_a_cycle(self):
        links = self.bridge.session_links
        links.add("claude:root", "claude:child")
        added, rejected = links.merge_native_children([
            ("claude:other", "claude:child", "unused"),
            ("claude:child", "claude:root", "unused"),
            ("claude:root", "claude:valid", "valid")])
        self.assertEqual((added, rejected), (1, {"claude:other", "claude:child"}))
        self.assertEqual(links.parent("claude:child"), "claude:root")
        self.assertIsNone(links.parent("claude:root"))
        with links.connect() as db:
            self.assertEqual(list(db.execute("SELECT id,path FROM native_children")), [("claude:valid", "valid")])

    def test_poll_does_not_discover_and_inspect_only_scans_its_session(self):
        parent, path = self.transcript()
        other, other_path = self.transcript()
        self.child(path)
        self.child(other_path)
        self.bridge.refresh_snapshot(force=True)
        with mock.patch.object(self.bridge, "discover_native_children", side_effect=AssertionError("Full discovery")), \
                mock.patch.object(self.bridge, "_read_native_children", wraps=self.bridge._read_native_children) as read, \
                mock.patch.object(rc.os, "scandir", wraps=rc.os.scandir) as scandir:
            self.bridge.poll_completed_sessions()
            read.assert_not_called()
            self.bridge.inspect_session(parent, force=True)
            read.assert_called_once_with(path.parent, path.stem, self.bridge.relation_key("claude", parent))
        scanned = {Path(call.args[0]) for call in scandir.call_args_list}
        self.assertIn(path.parent / path.stem / "subagents", scanned)
        self.assertNotIn(other_path.parent / other_path.stem, scanned)
        self.assertNotIn(other_path.parent / other_path.stem / "subagents", scanned)
        self.assertNotEqual(parent, other)

    def test_archive_leaf_while_full_rescan_is_still_running(self):
        parent, _ = self.transcript()
        self.bridge.refresh_snapshot(force=True)
        indexes = self.indexes()
        entered, release = threading.Event(), threading.Event()
        discover = self.bridge._discover_native_children

        def blocked(indexes):
            entered.set()
            if not release.wait(10):
                raise AssertionError("Scan was not released")
            return discover(indexes)

        with mock.patch.object(self.bridge, "_discover_native_children", side_effect=blocked), \
                ThreadPoolExecutor(max_workers=2) as pool:
            scanning = pool.submit(self.bridge.discover_native_children, indexes)
            try:
                self.assertTrue(entered.wait(5))
                self.assertFalse(self.bridge.session_links.native_degraded)
                self.assertEqual(pool.submit(self.bridge.auto_archive, indexes).result(timeout=5), 1)
                self.assertFalse(scanning.done())
                self.assertTrue(self.flag(parent)["archived"])
            finally:
                release.set()
            scanning.result(timeout=5)

    def test_initial_full_scan_blocks_checks_until_it_finishes(self):
        parent, _ = self.transcript()
        links = self.bridge.session_links
        discover = self.bridge._discover_native_children

        def initial(indexes):
            self.assertTrue(links.native_degraded)
            self.assertTrue(links.check(self.bridge.relation_key("claude", parent), lambda *_: True)["blocked"])
            return discover(indexes)

        with mock.patch.object(self.bridge, "_discover_native_children", side_effect=initial):
            self.bridge.discover_native_children(self.indexes())
        self.assertFalse(links.native_degraded)

    def test_first_scan_blocks_until_an_observation_completes_and_failure_is_logged(self):
        parent, transcript = self.transcript()
        (transcript.parent / transcript.stem).mkdir()
        links = self.bridge.session_links
        key = self.bridge.relation_key("claude", parent)
        with mock.patch.object(self.bridge, "_discover_native_children", side_effect=RuntimeError("PRIVATE ERROR")):
            self.bridge.discover_native_children(self.indexes())
        self.assertTrue(links.check(key, lambda *_: True)["blocked"])
        self.bridge.discover_native_children(self.indexes())
        self.assertFalse(links.check(key, lambda *_: True)["blocked"])
        with mock.patch.object(self.bridge, "_read_native_children", side_effect=RuntimeError("PRIVATE ERROR")):
            self.bridge.discover_native_children(self.indexes())
        self.assertFalse(links.check(key, lambda *_: True)["blocked"])
        text = (self.work / "state/bridge.log").read_text()
        self.assertIn("sessions.native_scan_error type=RuntimeError", text)
        self.assertNotIn("PRIVATE ERROR", text)
        self.assertNotIn(str(self.project), text)

    def test_unreadable_project_only_blocks_its_sessions_and_unknown_projects(self):
        good, _ = self.transcript()
        healthy = self.project
        self.project = healthy.with_name("unreadable")
        self.project.mkdir()
        bad, _ = self.transcript()
        self.bridge.refresh_snapshot(force=True)
        indexes, scandir = self.indexes(), rc.os.scandir

        def read(path):
            if Path(path) == self.project:
                raise PermissionError("PRIVATE ERROR")
            return scandir(path)

        with mock.patch.object(rc.os, "scandir", side_effect=read):
            self.bridge.refresh_snapshot(force=True)
            self.assertTrue(self.bridge.relation_snapshot()["degraded"])
            self.assertEqual(self.bridge.auto_archive(indexes), 1)
            self.assertTrue(self.bridge.relation_check({"session": {"backend": "claude", "id": "unknown"}})["blocked"])
        self.assertTrue(self.flag(good)["archived"])
        self.assertFalse(self.flag(bad).get("archived", False))
        self.bridge.discover_native_children(indexes)
        self.assertEqual(self.bridge.auto_archive(indexes), 1)
        self.assertTrue(self.flag(bad)["archived"])

    def test_local_session_scan_does_not_complete_the_global_scan(self):
        parent, transcript = self.transcript()
        self.child(transcript)
        links = self.bridge.session_links
        key = self.bridge.relation_key("claude", parent)
        entered, release = threading.Event(), threading.Event()
        discover = self.bridge._discover_native_children

        def blocked(indexes):
            entered.set()
            if not release.wait(10):
                raise AssertionError("Scan was not released")
            return discover(indexes)

        with mock.patch.object(self.bridge, "_discover_native_children", side_effect=blocked), \
                ThreadPoolExecutor(max_workers=2) as pool:
            scanning = pool.submit(self.bridge.discover_native_children, self.indexes())
            try:
                self.assertTrue(entered.wait(5))
                self.assertTrue(links.native_degraded)
                self.assertFalse(links.native_scan_completed)
                # Opening one chat while the first full scan is still running
                # must not lift the safety gate for every other session.
                self.assertEqual(self.bridge.discover_session_children(parent), 1)
                self.assertTrue(links.native_degraded)
                self.assertFalse(links.native_scan_completed)
                self.assertTrue(links.check(key, lambda *_: True)["blocked"])
            finally:
                release.set()
            scanning.result(timeout=5)
        self.assertFalse(links.native_degraded)
        self.assertTrue(links.native_scan_completed)

    def test_missing_transcript_blocks_only_that_session_not_the_global_snapshot(self):
        self.bridge.refresh_snapshot(force=True)
        links = self.bridge.session_links
        key = self.bridge.relation_key("claude", "not-yet-written")
        self.assertEqual(self.bridge.discover_session_children("not-yet-written"), 0)
        self.assertIn(key, links.native_unknown_sessions)
        self.assertTrue(links.check(key, lambda *_: True)["blocked"])
        # A brand-new session without a transcript blocks only itself; it must
        # never make the app treat every session's archive as globally degraded.
        self.assertFalse(self.bridge.relation_snapshot()["degraded"])
        with links.lock:
            links.native_unknown_projects.add(self.project)
        self.assertTrue(self.bridge.relation_snapshot()["degraded"])

    def test_late_running_child_is_discovered_by_every_archive_preflight(self):
        for operation in ("inactive", "bulk", "completion", "relation"):
            with self.subTest(operation=operation):
                parent, transcript = self.transcript()
                self.bridge.refresh_snapshot(force=True)
                self.child(transcript)
                if operation == "inactive":
                    self.bridge.auto_archive(self.indexes())
                elif operation == "bulk":
                    code, result = self.archive_request(parent, reason="bulk")
                    self.assertEqual((code, result["error"]["code"]), (409, "session_children_open"))
                elif operation == "completion":
                    with self.assertRaises(rc.ApiError):
                        self.bridge.complete_session(parent, fresh=True)
                else:
                    result = self.bridge.relation_check({"session": {"backend": "claude", "id": parent}})
                    self.assertTrue(result["blocked"])
                    self.assertTrue(result["hasChildren"])
                self.assertFalse(self.flag(parent).get("archived", False))
                self.assertIn(self.bridge.relation_key("claude", parent) + ":agent-pending",
                              {rc.session_ref(edge["opened"]) for edge in self.bridge.relation_snapshot()["edges"]})


if __name__ == "__main__":
    unittest.main()
