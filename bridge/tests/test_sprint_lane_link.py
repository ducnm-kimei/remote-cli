"""183: a sprint lane without any inherited opener is linked to its leader."""
import os
import sqlite3
import threading
import unittest
import uuid
from unittest import mock

from test_bridge import rc
import test_cli_process_links as base


class SprintLaneLinkTest(unittest.TestCase):
    session_row = base.CliProcessLinksTest.session_row

    def setUp(self):
        cleaned = {key: value for key, value in os.environ.items()
                   if not key.startswith(("CLAUDE_", "RC_", "OPENCODE_"))}
        patcher = mock.patch.dict(os.environ, cleaned, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        base.CliProcessLinksTest.setUp(self)
        self.bridge.data_home = self.work / 'data'
        self.bridge.attach_policy = rc.AttachPolicy()
        self.bridge.tree_dirs = {}
        self.bridge.background_work = {}
        self.bridge.file_accounts = {}
        self.bridge.relation_context = threading.local()

    def put(self, name, active_at=None, backend='opencode'):
        native, sid, key = self.session_row(backend)
        directory = str(self.work / name)
        with self.bridge.lock, self.bridge.db:
            row = rc.json.loads(self.bridge.db.execute(
                'SELECT value FROM sessions WHERE id=?', (sid,)).fetchone()[0])
            row['directory'] = directory
            if active_at is not None:
                row['updatedAt'] = rc.timestamp(active_at)
            self.bridge.db.execute('UPDATE sessions SET value=? WHERE id=?', (rc.encode(row), sid))
        return native, sid, key

    def parent(self, key):
        return rc.SessionLinks(self.work).parent(key)

    def infer(self, lane_key, started=None):
        return self.bridge._infer_sprint_opener(lane_key, self.clock if started is None else started)

    def test_single_active_leader_is_inferred_and_marked(self):
        _, _, leader = self.put('spamkt-cook2-s32', self.clock - 20)
        _, _, lane = self.put('spamkt-cook2-s32-05')
        self.assertEqual(self.infer(lane), leader)
        self.assertTrue(self.bridge._add_sprint_link(leader, lane, 200, self.clock))
        self.assertEqual(self.parent(lane), leader)
        self.assertEqual(rc.SessionLinks(self.work).inferred_kinds([lane]), {lane: 'sprint'})
        self.assertEqual(rc.SessionLinks(self.work).inferred_kinds([leader]), {})

    def test_ambiguous_missing_quiet_or_other_sprint_means_no_edge(self):
        _, _, lane = self.put('spamkt-cook2-s32-05')
        self.assertIsNone(self.infer(lane))  # no leader at all
        self.put('spamkt-cook2-s32', self.clock - 3600)
        self.assertIsNone(self.infer(lane))  # leader not active in the window
        self.put('spamkt-cook2-s31', self.clock - 5)
        self.assertIsNone(self.infer(lane))  # other sprint never matches
        self.put('spamkt-cook2-s32', self.clock - 5)
        self.put('spamkt-cook2-s32', self.clock - 6)
        self.assertIsNone(self.infer(lane))  # two active leaders: no guess

    def test_non_sprint_lane_and_other_project_are_unaffected(self):
        self.put('spamkt-cook2-s32', self.clock - 5)
        _, _, plain = self.put('notes')
        _, _, other = self.put('other-cook2-s32-05')
        self.assertIsNone(self.infer(plain))
        self.assertIsNone(self.infer(other))

    def test_real_edge_wins_over_inferred_and_confirms_it(self):
        _, _, guessed = self.put('spamkt-cook2-s32', self.clock - 5)
        _, _, real = self.put('spamkt-cook2-s32', self.clock - 5)
        _, _, lane = self.put('spamkt-cook2-s32-05')
        self.assertTrue(self.bridge._add_sprint_link(guessed, lane, 200, self.clock))
        self.bridge.session_links.add(real, lane)
        self.assertEqual(self.parent(lane), real)
        self.assertEqual(rc.SessionLinks(self.work).inferred_kinds([lane]), {})
        # An inferred edge never replaces a real one.
        self.assertFalse(self.bridge._add_sprint_link(guessed, lane, 200, self.clock))
        self.assertEqual(self.parent(lane), real)

    def test_running_lane_holds_leader_then_five_minutes_after_close(self):
        _, _, leader = self.put('spamkt-cook2-s32', self.clock - 5)
        _, _, lane = self.put('spamkt-cook2-s32-05')
        self.bridge.process_sessions = {200: (self.clock, lane)}
        self.bridge._link_sprint_lanes_of(leader, str(self.work / 'spamkt-cook2-s32'))
        self.assertEqual(self.parent(lane), leader)
        links = self.bridge.session_links
        self.assertTrue(links.check(leader, lambda *_: False)['blocked'])
        closed = links.check(leader, lambda *_: True)
        self.assertTrue(closed['hasChildren'])
        self.assertFalse(closed.get('reason') == 'child_running')

    def test_inferred_edge_survives_restart_and_is_listed(self):
        _, _, leader = self.put('spamkt-cook2-s32', self.clock - 5)
        _, _, lane = self.put('spamkt-cook2-s32-05')
        self.bridge._add_sprint_link(leader, lane, 200, self.clock)
        reopened = rc.SessionLinks(self.work)
        self.assertEqual(reopened.parent(lane), leader)
        self.assertEqual(reopened.inferred_kinds(), {lane: 'sprint'})
        with sqlite3.connect(reopened.database) as db:
            self.assertEqual(db.execute('SELECT kind FROM inferred').fetchall(), [('sprint',)])
        db.close()


if __name__ == '__main__':
    unittest.main()
