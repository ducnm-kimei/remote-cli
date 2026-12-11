"""158: a cook lane whose last answer is COOK_RESULT: done is archived once it is quiet."""
import json
import time
import unittest
import uuid

import test_superseded as base
from test_bridge import rc


def line(kind, text):
    content = [{"type": "text", "text": text}]
    return json.dumps({"type": kind, "message": {"role": kind, "content": content}})


class CookResultParseTest(unittest.TestCase):
    def test_marker_of_the_last_answer(self):
        data = "\n".join([line("assistant", "xong\nCOOK_RESULT: phase"), line("assistant", "ok\nCOOK_RESULT: done")])
        self.assertEqual("done", rc.cook_result_of(data))

    def test_marker_with_a_note_and_stopped(self):
        self.assertEqual("stopped", rc.cook_result_of(line("assistant", "dừng\nCOOK_RESULT: stopped (chờ owner)")))

    def test_a_later_user_message_clears_it(self):
        data = "\n".join([line("assistant", "COOK_RESULT: done"), line("user", "làm tiếp đi")])
        self.assertIsNone(rc.cook_result_of(data))

    def test_marker_must_be_near_the_end_and_on_its_own_line(self):
        long = "\n".join(["x"] * 30)
        self.assertIsNone(rc.cook_result_of(line("assistant", "COOK_RESULT: done\n" + long)))
        self.assertIsNone(rc.cook_result_of(line("assistant", "đừng viết COOK_RESULT: done giữa câu")))
        self.assertIsNone(rc.cook_result_of(line("assistant", "chưa xong")))


class FinishedLaneTest(unittest.TestCase):
    seed = base.SupersededTest.seed
    flag = base.SupersededTest.flag

    def setUp(self):
        base.SupersededTest.setUp(self)
        self.lane = self.work / "wcrm-cook2-S15-04"
        self.leader = self.work / "wcrm-cook2-S15"

    def seed_done(self, directory=None, **kwargs):
        sid, native = self.seed(directory=directory or self.lane, **kwargs)
        with self.bridge.lock, self.bridge.db:
            raw = self.bridge.db.execute("SELECT value FROM sessions WHERE id=?", (sid,)).fetchone()[0]
            value = json.loads(raw)
            value["cookResult"] = "done"
            self.bridge.db.execute("UPDATE sessions SET value=? WHERE id=?", (rc.encode(value), sid))
        return sid

    def run_rule(self):
        return self.bridge.archive_finished_lanes()

    def test_quiet_done_lane_is_archived_with_its_own_reason(self):
        sid = self.seed_done()
        self.assertEqual(1, self.run_rule())
        flag = self.flag(sid)
        self.assertEqual((1, "cook_done"), (flag["archived"], flag["archiveReason"]))

    def test_leader_is_never_archived_by_done(self):
        sid = self.seed_done(directory=self.leader)
        self.assertEqual(0, self.run_rule())
        self.assertFalse(self.flag(sid).get("archived"))

    def test_phase_and_stopped_are_not_done(self):
        sid, _ = self.seed(directory=self.lane)
        with self.bridge.lock, self.bridge.db:
            for marker in ("phase", "stopped"):
                value = json.loads(self.bridge.db.execute("SELECT value FROM sessions WHERE id=?", (sid,)).fetchone()[0])
                value["cookResult"] = marker
                self.bridge.db.execute("UPDATE sessions SET value=? WHERE id=?", (rc.encode(value), sid))
        self.assertEqual(0, self.run_rule())

    def test_protections_hold_the_lane(self):
        recent = self.seed_done(updated=time.time() - 5)
        viewed = self.seed_done(viewed=time.time() - 5)
        restored = self.seed_done(restore=time.time() - 5)
        running = self.seed_done(state="running", status="busy")
        manual = self.seed_done(archived=True, archived_by="manual")
        self.assertEqual(0, self.run_rule())
        for sid in (recent, viewed, restored, running):
            self.assertFalse(self.flag(sid).get("archived"), sid)
        self.assertEqual("manual", self.flag(manual)["archivedBy"])

    def test_dry_run_changes_nothing(self):
        sid = self.seed_done()
        self.bridge.auto_archive_dry_run = True
        self.assertEqual(0, self.run_rule())
        self.assertFalse(self.flag(sid).get("archived"))


if __name__ == "__main__":
    unittest.main()
