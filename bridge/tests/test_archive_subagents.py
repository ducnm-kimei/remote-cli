"""149: native Claude subagents are not sessions and never block archiving."""
import threading
import time
import uuid

import test_auto_archive as archive_tests


class ArchiveSubagentTest(archive_tests.AutoArchiveTest):
    def node(self, native, age=0):
        scoped, _path = self.transcript(age=age, sid=native)
        return scoped

    def subagent(self, parent_id, name="sub1"):
        return "claude:" + parent_id + ":agent-" + name

    def transcriptless_child(self, parent, age=600, pid=987654321):
        native = str(uuid.uuid4())
        child = parent.split(":", 1)[0] + ":" + native
        key = "claude:" + child
        self.bridge.session_links.add("claude:" + parent, key, pid, self.clock - age)
        return key, pid

    def test_manual_and_force_archive_ignore_native_subagent(self):
        root = str(uuid.uuid4())
        root_id = self.node(root)
        self.bridge.session_links.add("claude:" + root_id, self.subagent(root_id))
        manual = self.bridge.archive(root_id, {"archived": True})
        self.assertNotIn("errors", manual)
        self.assertTrue(self.flag(root_id)["archived"])

        other = str(uuid.uuid4())
        other_id = self.node(other)
        self.bridge.session_links.add("claude:" + other_id, self.subagent(other_id))
        forced = self.bridge.force_archive(other_id)
        self.assertNotIn("errors", forced)
        self.assertTrue(forced["archived"])
        self.assertTrue(self.flag(other_id)["archived"])

    def test_real_child_under_subagent_is_archived(self):
        root = str(uuid.uuid4())
        child = str(uuid.uuid4())
        root_id = self.node(root)
        child_id = self.node(child)
        agent = self.subagent(root_id)
        self.bridge.session_links.add("claude:" + root_id, agent)
        self.bridge.session_links.add(agent, "claude:" + child_id)
        result = self.bridge.archive(root_id, {"archived": True})
        self.assertNotIn("errors", result)
        self.assertTrue(self.flag(child_id)["archived"])
        self.assertTrue(self.flag(root_id)["archived"])

    def test_failed_child_reports_partial_success_and_stored_archive(self):
        root = str(uuid.uuid4())
        ghost = str(uuid.uuid4())
        root_id = self.node(root)
        self.bridge.session_links.add("claude:" + root_id,
                                      "claude:" + self.bridge.default_account + ":" + ghost)
        child_id = self.bridge.default_account + ":" + ghost
        original = self.bridge._force_session

        def fail_child(sid, allow_missing):
            if sid == child_id:
                raise archive_tests.rc.ApiError(503, "child_close_failed", "Không đóng được phiên con.")
            return original(sid, allow_missing)

        # Missing transcripts are supported by 166; simulate an actual close
        # failure instead. The parent still closes, and each failed child keeps
        # its exact identity/error without claiming it was archived.
        with archive_tests.mock.patch.object(self.bridge, "_force_session", side_effect=fail_child):
            for _ in range(2):
                result = self.bridge.archive(root_id, {"archived": True})
                self.assertTrue(result["archived"])
                self.assertEqual(result["errors"], [{"backend": "claude", "id": child_id,
                    "code": "child_close_failed", "message": "Không đóng được phiên con."}])
                self.assertTrue(self.flag(root_id)["archived"])
                self.assertFalse(self.flag(child_id).get("archived", False))

    def test_transcriptless_dead_child_allows_automatic_and_manual_parent_archive(self):
        auto_parent, _ = self.transcript(age=3600)
        self.transcriptless_child(auto_parent, age=600, pid=987654321)
        manual_parent, _ = self.transcript(age=3600)
        self.transcriptless_child(manual_parent, age=600, pid=987654322)

        with archive_tests.mock.patch.object(archive_tests.rc, "process_started", return_value=None), \
                archive_tests.mock.patch.object(archive_tests.os, "kill", side_effect=ProcessLookupError):
            self.scan()
            self.assertTrue(self.flag(auto_parent)["archived"])

            manual = self.bridge.archive(manual_parent, {"archived": True})
            self.assertTrue(manual["archived"])
            self.assertNotIn("errors", manual)
            self.assertEqual(self.flag(manual_parent)["archivedBy"], "manual")

    def test_transcriptless_child_first_seen_needs_five_minutes(self):
        parent, _ = self.transcript(age=3600)
        child, _ = self.transcriptless_child(parent, age=0, pid=987654323)
        with self.bridge.session_links.connect() as db:
            db.execute("DELETE FROM leases WHERE id=?", (child,))

        with archive_tests.mock.patch.object(archive_tests.rc, "process_started", return_value=None), \
                archive_tests.mock.patch.object(archive_tests.os, "kill", side_effect=ProcessLookupError):
            self.scan()
            self.assertFalse(self.flag(parent).get("archived", False))
            first_seen = self.bridge.session_links.transcriptless_since(child)
            self.clock += 301
            self.scan()

        self.assertTrue(self.flag(parent)["archived"])
        self.assertLessEqual(first_seen + 300, self.clock)

    def test_live_young_or_unobservable_transcriptless_child_still_holds_parent(self):
        cases = (("live", 987654324, 600), ("young", 987654325, 299),
                 ("unavailable", 987654326, 600))
        for label, pid, age in cases:
            with self.subTest(label=label):
                parent, _ = self.transcript(age=3600)
                self.transcriptless_child(parent, age=age, pid=pid)
                if label == "unavailable":
                    self.ps = archive_tests.rc.ProcessSnapshot()
                    self.ps.available = False
                else:
                    self.ps = {}

                def started(process_id):
                    return self.clock - age if label == "live" and process_id == pid else None

                with archive_tests.mock.patch.object(archive_tests.rc, "process_started", side_effect=started), \
                        archive_tests.mock.patch.object(archive_tests.os, "kill", side_effect=ProcessLookupError):
                    self.scan()
                self.assertFalse(self.flag(parent).get("archived", False))

    def dead_processes(self):
        # Every lease PID is gone; the real process table is never consulted.
        return archive_tests.mock.patch.object(archive_tests.rc, "process_started", return_value=None)

    def completed_scan(self):
        # Keep the last completed scan usable without running another one.
        self.bridge.scan_at = time.monotonic()

    def test_resolved_transcriptless_child_keeps_its_original_quiet_start(self):
        parent, _ = self.transcript(age=3600)
        child, _ = self.transcriptless_child(parent, age=600, pid=987654331)
        with self.dead_processes():
            # The first-ever resolution happens inside the parent's relation check.
            result = self.bridge.relation_check_result(self.value(parent))
            self.assertIs(self.bridge.relation_closed(child), True)
        # One quiet window, counted from the child's own start: no second one.
        self.assertFalse(result["blocked"])
        self.assertLessEqual(result["readyAt"], self.clock)

    def test_transcriptless_child_needs_a_completed_rescan_outside_the_periodic_scan(self):
        parent, _ = self.transcript(age=120)
        self.scan()
        child, _ = self.transcriptless_child(parent, age=600, pid=987654332)
        with self.dead_processes():
            self.completed_scan()
            self.assertIs(self.bridge.relation_closed(child), True)
            self.bridge._snapshot_scan_ok = False  # The next scan failed or was cut off.
            self.bridge.scan_at = time.monotonic() - 10
            with archive_tests.mock.patch.object(self.bridge, "refresh_snapshot", return_value=None) as refresh:
                # Another scan is running or the bridge is closing: nothing new was proven.
                self.assertIsNone(self.bridge.relation_closed(child))
                refresh.assert_called_once_with(force=True)
                # Inside the periodic scan the running thread must not wait for itself.
                self.bridge.scan_running, self.bridge.scan_thread_id = True, threading.get_ident()
                try:
                    self.assertIsNone(self.bridge.relation_closed(child))
                    self.bridge._snapshot_scan_ok = True
                    self.assertIs(self.bridge.relation_closed(child), True)
                finally:
                    self.bridge.scan_running, self.bridge.scan_thread_id = False, None
                refresh.assert_called_once_with(force=True)

    def test_transcriptless_child_stays_unknown_when_proof_is_incomplete(self):
        parent, _ = self.transcript(age=120)
        self.scan()
        child, _ = self.transcriptless_child(parent, age=600, pid=987654333)
        with self.dead_processes():
            self.completed_scan()
            self.assertIs(self.bridge.relation_closed(child), True)
            self.bridge.session_links.native_unknown_projects.add(self.project)
            self.assertIsNone(self.bridge.relation_closed(child))
            self.bridge.session_links.native_unknown_projects.discard(self.project)
            with archive_tests.mock.patch.object(archive_tests.os, "kill", return_value=None):
                # Still alive, but its start time cannot be read: not provably ended.
                self.assertIsNone(self.bridge.relation_closed(child))
        # A lease PID outside the process range is unknowable, never an error.
        odd, _ = self.transcriptless_child(parent, age=600, pid=2 ** 40)
        self.assertIsNone(self.bridge.relation_closed(odd))
        self.assertTrue(self.bridge.relation_check_result(self.value(parent))["blocked"])

    def test_transcriptless_child_does_not_hide_running_grandchild(self):
        parent, _ = self.transcript(age=3600)
        child, child_pid = self.transcriptless_child(parent, age=600, pid=987654327)
        grandchild, _ = self.transcript(age=3600)
        grandchild_key = "claude:" + grandchild
        grandchild_pid = 987654328
        self.bridge.session_links.add(child, grandchild_key, grandchild_pid, self.clock - 30)

        def started(process_id):
            return self.clock - 30 if process_id == grandchild_pid else None

        with archive_tests.mock.patch.object(archive_tests.rc, "process_started", side_effect=started), \
                archive_tests.mock.patch.object(archive_tests.os, "kill", side_effect=ProcessLookupError):
            self.scan()
            self.assertFalse(self.flag(parent).get("archived", False))
            self.assertFalse(self.flag(grandchild).get("archived", False))
            # The child itself is closed; only the running grandchild holds the parent.
            self.assertIs(self.bridge.relation_closed(child), True)
            self.assertEqual(self.bridge.relation_hold_detail(self.value(parent)),
                             ("relation", "child_running"))

        # Once the grandchild's process ends, the parent is archived as usual.
        with archive_tests.mock.patch.object(archive_tests.rc, "process_started", return_value=None), \
                archive_tests.mock.patch.object(archive_tests.os, "kill", side_effect=ProcessLookupError):
            self.scan()
            self.assertTrue(self.flag(grandchild)["archived"])
            self.clock += 301
            self.scan()
            self.assertTrue(self.flag(parent)["archived"])


if __name__ == "__main__":
    import unittest
    unittest.main()
