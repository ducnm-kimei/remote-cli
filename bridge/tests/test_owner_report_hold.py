"""185: a session whose directory holds OWNER-REPORT.md (or whose descendant does) is never auto-closed."""
import os
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from test_bridge import ROOT, rc


class OwnerReportHoldTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="owner-report-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.at = 1800000000
        self.links = rc.SessionLinks(self.root / "links", lambda: self.at)
        rc._owner_report_cache.clear()
        rc._owner_report_dirs.clear()
        self.addCleanup(rc._owner_report_cache.clear)
        self.addCleanup(rc._owner_report_dirs.clear)
        self.leader, self.child = "opencode:ses_leader", "opencode:ses_child"
        self.links.add(self.leader, self.child)
        self.lane = self.root / "lane"
        self.lane.mkdir()
        self.closed = {self.child: True}

    def check(self, body_extra=None, session=None):
        bridge = mock.Mock(
            session_links=self.links, relation_closed=lambda key, seen: self.closed.get(key),
            relation_key=lambda backend, id: rc.session_ref({"backend": backend, "id": id}))
        body = {"session": rc.ref_json(session or self.leader), "edges": [], "protections": [],
                "states": [{"session": rc.ref_json(self.child), "closed": True}],
                "directories": [{"session": rc.ref_json(self.child), "directory": str(self.lane)}]}
        body.update(body_extra or {})
        return rc.Bridge.relation_check(bridge, body)

    def expire(self):
        rc._owner_report_cache.clear()

    def test_report_in_child_directory_holds_child_and_leader_then_clears(self):
        self.assertFalse(self.check()["blocked"] and self.check()["reason"] == "owner_report")
        (self.lane / "OWNER-REPORT.md").write_text("secret questions")
        self.expire()
        for session in (self.leader, self.child):
            result = self.check(session=session)
            self.assertTrue(result["blocked"], session)
            self.assertEqual(result["reason"], "owner_report")
            self.assertIsNone(result["readyAt"])
        (self.lane / "OWNER-REPORT.md").unlink()
        self.expire()
        self.assertNotEqual(self.check(session=self.child).get("reason"), "owner_report")
        self.assertNotEqual(self.check().get("reason"), "owner_report")

    def test_result_is_cached_briefly(self):
        (self.lane / "OWNER-REPORT.md").write_text("x")
        self.assertTrue(self.check()["blocked"])
        (self.lane / "OWNER-REPORT.md").unlink()
        self.assertTrue(rc.owner_report_present(str(self.lane)))  # cached within the TTL
        self.expire()
        self.assertFalse(rc.owner_report_present(str(self.lane)))

    def test_content_is_never_opened(self):
        (self.lane / "OWNER-REPORT.md").write_text("x")
        with mock.patch("builtins.open", side_effect=AssertionError("opened")), \
                mock.patch.object(Path, "read_text", side_effect=AssertionError("read")):
            self.assertTrue(rc.owner_report_present(str(self.lane)))

    def test_symlink_and_other_directories_do_not_count(self):
        outside = self.root / "outside"
        outside.mkdir()
        (outside / "OWNER-REPORT.md").write_text("x")
        os.symlink(outside / "OWNER-REPORT.md", self.lane / "OWNER-REPORT.md")
        self.assertFalse(rc.owner_report_present(str(self.lane)))
        (self.lane / "OWNER-REPORT.md").unlink()
        nested = self.lane / "sub"
        nested.mkdir()
        (nested / "OWNER-REPORT.md").write_text("x")
        (self.root / "OWNER-REPORT.md").write_text("x")  # parent directory
        self.expire()
        self.assertFalse(rc.owner_report_present(str(self.lane)))
        (self.lane / "OWNER-REPORT.md").mkdir()  # a directory is not a report file
        self.expire()
        self.assertFalse(rc.owner_report_present(str(self.lane)))
        self.assertFalse(rc.owner_report_present("relative/dir"))

    def test_other_name_does_not_count(self):
        (self.lane / "owner-report.md.bak").write_text("x")
        self.assertFalse(rc.owner_report_present(str(self.lane)))

    def test_bridge_side_check_uses_remembered_directory_and_keeps_child_reason(self):
        (self.lane / "OWNER-REPORT.md").write_text("x")
        rc.owner_report_remember(self.child, str(self.lane))
        session = {"backend": "opencode", "id": "ses_leader", "directory": str(self.root)}
        bridge = rc.Bridge.__new__(rc.Bridge)
        bridge.background_work = {}
        bridge.session_links = self.links
        bridge.relation_closed = lambda key, seen=False: True
        bridge.relation_key = lambda backend, id: rc.session_ref({"backend": backend, "id": id})
        bridge._active_sprint_descendant = lambda value: False
        bridge._link_sprint_lanes_of = lambda *args: None
        bridge.relation_context = __import__("threading").local()
        bridge.processes, bridge.signals_at = {}, 0
        result = bridge.relation_check_result(session)
        self.assertTrue(result["blocked"])
        self.assertEqual(result["reason"], "owner_report")
        # A running child keeps its more specific reason.
        self.links.add(self.leader, "opencode:ses_busy", pid=os.getpid(), started=None)
        with mock.patch.object(rc, "lease_process_started", return_value=None):
            self.assertEqual(bridge.relation_check_result(session)["blocked"], True)

    def test_invalid_directories_are_ignored(self):
        for value in (None, 5, "", "relative", "a\0b"):
            rc.owner_report_remember(self.child, value)
        self.assertNotIn(self.child, rc._owner_report_dirs)


if __name__ == "__main__":
    unittest.main()
