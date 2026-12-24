"""135: archive a finished session replaced by a newer session in the same lane."""
import tempfile
import time
import unittest
import uuid
from pathlib import Path

from test_bridge import ROOT, rc


class SupersededTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ss-", dir=ROOT / "bridge")
        self.work = Path(self.temp.name)
        self.project = self.work / "lane"
        self.addCleanup(self.temp.cleanup)
        self.bridge = rc.Bridge("fixture", state=self.work / "state", home=self.work / "home",
                                alias_output="", binary=False, agy_binary=False,
                                auto_archive_minutes=5)
        self.addCleanup(self.bridge.close)
        self.bridge.signals_at = time.monotonic()
        self.bridge.processes = {}
        self.bridge.live_watcher.supersede_at = time.monotonic() + 3600

    def seed(self, sid=None, directory=None, started=None, updated=None, account=None,
             state="finished", status="idle", archived=False, archived_by=None,
             viewed=None, restore=None, force=None):
        native = (sid.split(":")[-1] if sid else str(uuid.uuid4()))
        aid = account or self.bridge.default_account
        sid = sid or (native if self.bridge.legacy_projects else aid + ":" + native)
        now = time.time()
        started = now - 60 if started is None else started
        updated = now - 45 if updated is None else updated
        value = {"id": sid, "nativeId": native, "backend": "claude", "account": aid,
                 "title": "S", "directory": str(directory or self.project),
                 "createdAt": rc.timestamp(started), "createdAtTrusted": True,
                 "updatedAt": rc.timestamp(updated), "state": state, "status": status,
                 "turnEnded": True, "origin": "terminal"}
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("INSERT OR REPLACE INTO sessions VALUES (?,?)", (sid, rc.encode(value)))
            self.bridge.db.execute(
                "INSERT OR REPLACE INTO session_flags(id,archived,archived_by,archived_at,viewed_at,"
                "restore_hold,force_closed_at) VALUES (?,?,?,?,?,?,?)",
                (sid, int(archived), archived_by, rc.timestamp(now - 10) if archived else None,
                 viewed, restore, force))
        return sid, native

    def flag(self, sid):
        with self.bridge.lock:
            return self.bridge.flag(sid)

    def run_supersede(self):
        return self.bridge.supersede_sessions()

    def test_old_session_is_archived_as_superseded(self):
        old, _ = self.seed(updated=time.time() - 45)
        self.seed(started=time.time() - 40)
        channel = self.bridge.bus.subscribe()
        try:
            self.assertEqual(self.run_supersede(), 1)
        finally:
            self.bridge.bus.unsubscribe(channel)
        flag = self.flag(old)
        self.assertTrue(flag["archived"])
        self.assertEqual(flag["archivedBy"], "auto")
        self.assertEqual(flag["archiveReason"], "superseded")
        kinds = []
        while not channel.empty():
            kinds.append(channel.get_nowait()["type"])
        self.assertIn("session.updated", kinds)
        log = next(line for line in (self.work / "state/bridge.log").read_text().splitlines()
                   if "superseded=1" in line)
        self.assertIn("sessions.auto_archive", log)

    def test_live_process_is_not_archived(self):
        old, native = self.seed(updated=time.time() - 45)
        self.seed(started=time.time() - 40)
        aid = self.bridge.default_account
        self.bridge.signal_snapshots[aid] = (True, {native: {"status": "idle", "state": "idle"}}, {})
        self.assertEqual(self.run_supersede(), 0)
        self.assertFalse(self.flag(old).get("archived", False))

    def test_new_session_started_more_than_120_seconds_early_is_ignored(self):
        now = time.time()
        old, _ = self.seed(started=now - 600, updated=now - 300)
        self.seed(started=now - 500)
        self.assertEqual(self.run_supersede(), 0)
        self.assertFalse(self.flag(old).get("archived", False))

    def test_pending_permission_holds(self):
        old, _ = self.seed(updated=time.time() - 45)
        self.seed(started=time.time() - 40)
        self.bridge.pending["p"] = {"request": {"id": "p", "backend": "claude", "sessionId": old}}
        try:
            self.assertEqual(self.run_supersede(), 0)
            self.assertFalse(self.flag(old).get("archived", False))
        finally:
            self.bridge.pending.clear()

    def test_view_hold_is_only_sixty_seconds(self):
        now = time.time()
        old, _ = self.seed(updated=now - 45, viewed=now - 30)
        self.seed(started=now - 40)
        self.assertEqual(self.run_supersede(), 0)
        self.assertFalse(self.flag(old).get("archived", False))
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("UPDATE session_flags SET viewed_at=? WHERE id=?", (now - 61, old))
        self.assertEqual(self.run_supersede(), 1)
        self.assertTrue(self.flag(old)["archived"])

    def test_restore_hold_blocks(self):
        old, _ = self.seed(updated=time.time() - 45, restore=time.time() - 30)
        self.seed(started=time.time() - 40)
        self.assertEqual(self.run_supersede(), 0)
        self.assertFalse(self.flag(old).get("archived", False))

    def test_different_directory_or_account_is_ignored(self):
        now = time.time()
        old, _ = self.seed(updated=now - 45)
        self.seed(started=now - 40, directory=self.work / "other")
        self.assertEqual(self.run_supersede(), 0)
        self.assertFalse(self.flag(old).get("archived", False))
        self.bridge.accounts["other"] = {"id": "other", "label": "Other",
                                         "configDir": str(self.work / "cfg-other"), "hidden": False}
        self.seed(started=now - 40, account="other")
        self.assertEqual(self.run_supersede(), 0)
        self.assertFalse(self.flag(old).get("archived", False))

    def test_manual_and_force_archives_are_untouched(self):
        now = time.time()
        manual, _ = self.seed(updated=now - 45, archived=True, archived_by="manual")
        forced, _ = self.seed(updated=now - 45, force=rc.timestamp(now - 30))
        self.seed(started=now - 40)
        self.assertEqual(self.run_supersede(), 0)
        self.assertEqual(self.flag(manual)["archivedBy"], "manual")
        self.assertFalse(self.flag(forced).get("archived", False))

    def test_running_child_holds(self):
        old, _ = self.seed(updated=time.time() - 45)
        self.seed(started=time.time() - 40)
        child = str(uuid.uuid4())
        child_sid = child if self.bridge.legacy_projects else self.bridge.default_account + ":" + child
        self.seed(sid=child_sid, started=time.time() - 30, state="running", directory=self.work / "child")
        self.bridge.session_links.add(self.bridge.relation_key("claude", old),
                                      self.bridge.relation_key("claude", child_sid))
        self.assertEqual(self.run_supersede(), 0)
        self.assertFalse(self.flag(old).get("archived", False))

    def test_superseded_session_restores_on_new_activity(self):
        old, _ = self.seed(updated=time.time() - 45)
        self.seed(started=time.time() - 40)
        self.assertEqual(self.run_supersede(), 1)
        self.assertTrue(self.flag(old)["archived"])
        stale = self.flag(old)["archiveActivity"]
        self.bridge.record_activity(old)
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("UPDATE session_flags SET activity_at=? WHERE id=?",
                                   (stale + 5, old))
        with self.bridge.lock:
            value = self.bridge._session(old, check_recovery=False)
        self.assertFalse(value["archived"])


if __name__ == "__main__":
    unittest.main()
