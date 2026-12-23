"""188: a sprint runner's fresh leader session continues the previous one."""
import os
import sqlite3
import unittest
from unittest import mock

from test_bridge import rc
import test_sprint_lane_link as base

OLD_LEADER = 'ses_d5dd461b8ffe1TrMwrbhL3Z5Ht'   # task 188 evidence: gone from OpenCode after rollover
NEW_LEADER = 'ses_d5d816921ffe6LW4Y6mbDgRLTx'
OLDER_LEADER = 'ses_d60efd7e8ffezTp94HUB1ivNNG'
STRAY = 'claude:e65f284b896fccb1:cf1af467-5b45-4312-8604-577d590822a2'


class LeaderRolloverTest(unittest.TestCase):
    session_row = base.base.CliProcessLinksTest.session_row
    put = base.SprintLaneLinkTest.put

    def setUp(self):
        base.SprintLaneLinkTest.setUp(self)
        self.leader_dir = str(self.work / 'spamkt-cook2-s32')
        database = self.work / 'data' / 'opencode' / 'opencode.db'
        database.parent.mkdir(parents=True)
        self.oc = sqlite3.connect(database)
        self.addCleanup(self.oc.close)
        for table in ('session', 'session_v2'):
            self.oc.execute('CREATE TABLE %s(id TEXT PRIMARY KEY, directory TEXT, title TEXT, parent_id TEXT, '
                            'time_created INTEGER)' % table)
        self.oc.commit()
        self.links = self.bridge.session_links
        self.log = self.bridge.log.info

    def session(self, sid, created, title='cook2-S32', parent=None, directory=None, table='session_v2'):
        self.oc.execute('INSERT INTO %s VALUES (?,?,?,?,?)' % table,
                        (sid, directory or self.leader_dir, title, parent, int(created * 1000)))
        self.oc.commit()
        return 'opencode:' + sid

    def lane(self, name='spamkt-cook2-s32-06'):
        return self.put(name)[2]

    def link_old_leader(self, *lanes):
        old = 'opencode:' + OLD_LEADER
        for lane in lanes:
            self.links.add(old, lane)
        return old

    def skipped(self):
        return [call.args[3] for call in self.log.call_args_list
                if call.args and str(call.args[0]).startswith('sessions.link_skip')]

    def test_s32_rollover_moves_lanes_under_the_new_leader_and_drops_the_stray_parent(self):
        lane, other = self.lane(), self.lane('spamkt-cook2-s32-07')
        old = self.link_old_leader(lane, other)
        newer = self.session(NEW_LEADER, self.clock)
        self.session(OLDER_LEADER, self.clock - 40000)       # earlier generation, archived long ago
        self.links.add(STRAY, newer)                          # inherited CLAUDE_CODE_SESSION_ID
        self.assertEqual(self.links.tree_parent(lane), old)
        self.assertEqual(self.bridge._sync_leader_rollover(force=True), 1)
        self.assertEqual(self.links.newest(old), newer)
        self.assertEqual(self.links.tree_parent(lane), newer)
        self.assertEqual(self.links.tree_parent(other), newer)
        self.assertEqual(sorted(self.links.child_nodes(newer)), sorted([lane, other]))
        self.assertIsNone(self.links.parent(newer))
        self.assertEqual(self.links.lineage_inferred_kinds(), {newer: 'rollover'})
        # Idempotent: a second sweep finds nothing left to do.
        self.assertEqual(self.bridge._sync_leader_rollover(force=True), 0)

    def test_running_lane_of_the_old_generation_holds_the_new_leader(self):
        lane = self.lane()
        old = self.link_old_leader(lane)
        newer = self.session(NEW_LEADER, self.clock)
        self.links.add(old, lane, 4242, self.clock)
        with mock.patch.object(rc, 'lease_process_started', return_value=self.clock):
            self.assertEqual(self.bridge._sync_leader_rollover(force=True), 1)
            self.assertTrue(self.links.check(newer, lambda *_: False)['blocked'])
            self.assertTrue(self.links.check(old, lambda *_: False)['blocked'])

    def test_several_candidate_successors_are_not_guessed(self):
        lane = self.lane()
        old = self.link_old_leader(lane)
        self.session(NEW_LEADER, self.clock)
        self.session('ses_d5d7ffffffffTwoCandidates0', self.clock - 500)
        self.assertEqual(self.bridge._sync_leader_rollover(force=True), 0)
        self.assertEqual(self.links.newest(old), old)
        self.assertIn('rollover_ambiguous', self.skipped())

    def test_older_other_directory_child_and_existing_continuation_are_not_successors(self):
        lane = self.lane()
        old = self.link_old_leader(lane)
        self.session(OLDER_LEADER, self.clock - 40000)
        self.session('ses_d5d7aaaaaaaaChildOfSomethi', self.clock - 10, parent='ses_other')
        self.session('ses_d5d7bbbbbbbbOtherSprint000', self.clock - 10,
                     directory=str(self.work / 'spamkt-cook2-s31'))
        self.assertEqual(self.bridge._sync_leader_rollover(force=True), 0)
        self.assertEqual(self.links.newest(old), old)

    def test_previous_generation_that_is_still_live_or_active_is_left_alone(self):
        lane = self.lane()
        old = self.link_old_leader(lane)
        self.links.add('claude:acct:keeper', old, 4242, self.clock)   # a lease on the old leader itself
        self.session(NEW_LEADER, self.clock)
        with mock.patch.object(rc, 'lease_process_started', return_value=self.clock):
            self.assertEqual(self.bridge._sync_leader_rollover(force=True), 0)
        self.assertIn('rollover_previous_active', self.skipped())
        self.assertEqual(self.links.newest(old), old)

    def test_existing_previous_leader_needs_an_older_creation_time_and_the_same_title(self):
        old_sid = 'ses_d5dd00000000StillInTheDatab'
        old = self.session(old_sid, self.clock - 3000)
        lane = self.lane()
        self.links.add(old, lane)
        self.session(NEW_LEADER, self.clock - 4000, title='cook2-S32')   # older than the previous: no
        self.assertEqual(self.bridge._sync_leader_rollover(force=True), 0)
        self.session('ses_d5d7cccccccccDifferentTitl', self.clock, title='scratch notes')
        self.assertEqual(self.bridge._sync_leader_rollover(force=True), 0)
        newer = self.session('ses_d5d7dddddddddSameTitle0000', self.clock - 100)
        self.assertEqual(self.bridge._sync_leader_rollover(force=True), 1)
        self.assertEqual(self.links.newest(old), newer)

    def test_non_sprint_openers_and_unresolvable_children_are_ignored(self):
        plain_parent = self.put('notes')[2]
        plain_child = self.put('other-notes')[2]
        self.links.add(plain_parent, plain_child)
        self.links.add('opencode:ses_gone_parent', 'opencode:ses_gone_child')
        self.session(NEW_LEADER, self.clock)
        self.assertEqual(self.bridge._sync_leader_rollover(force=True), 0)
        self.assertEqual(self.links.lineage_inferred_kinds(), {})

    def test_sweep_is_throttled_unless_forced(self):
        lane = self.lane()
        self.link_old_leader(lane)
        self.assertEqual(self.bridge._sync_leader_rollover(), 0)
        self.session(NEW_LEADER, self.clock)
        self.assertEqual(self.bridge._sync_leader_rollover(), 0)       # inside the interval
        self.assertEqual(self.bridge._sync_leader_rollover(force=True), 1)

    def test_leader_never_takes_an_inherited_opener_but_a_lane_does(self):
        _, _, leader = self.put('spamkt-cook2-s32')
        _, _, lane = self.put('spamkt-cook2-s32-06')
        _, _, outsider = self.put('notes')
        self.assertTrue(self.bridge._environment_leader_root(leader, STRAY))
        self.assertFalse(self.bridge._environment_leader_root(lane, leader))
        self.assertFalse(self.bridge._environment_leader_root(outsider, leader))
        _, _, other_leader = self.put('spamkt-cook2-s32')
        self.assertFalse(self.bridge._environment_leader_root(leader, other_leader))

    def test_snapshot_lists_the_continuation_so_the_app_walks_old_generation_children(self):
        lane = self.lane()
        old = self.link_old_leader(lane)
        self.assertNotIn('lineage', self.bridge.relation_snapshot(old))
        newer = self.session(NEW_LEADER, self.clock)
        self.bridge._sync_leader_rollover(force=True)
        expected = [{'previous': rc.ref_json(old), 'newer': rc.ref_json(newer)}]
        scoped = self.bridge.relation_snapshot(newer)
        self.assertEqual(scoped['lineage'], expected)
        self.assertIn(rc.ref_json(lane), [edge['opened'] for edge in scoped['edges']])
        self.assertEqual(self.bridge.relation_snapshot()['lineage'], expected)

    def test_lineage_inference_mark_and_drop_edge_survive_a_restart(self):
        self.assertTrue(self.links.add_lineage('opencode:a', 'opencode:b', inferred='rollover'))
        self.assertFalse(self.links.add_lineage('opencode:a', 'opencode:b', inferred='rollover'))
        self.assertFalse(self.links.add_lineage('opencode:b', 'opencode:a'))   # a cycle
        self.links.add('opencode:p', 'opencode:c')
        self.assertFalse(self.links.drop_edge('opencode:c', 'opencode:other'))
        self.assertTrue(self.links.drop_edge('opencode:c', 'opencode:p'))
        reopened = rc.SessionLinks(self.work)
        self.assertEqual(reopened.lineage_inferred_kinds(), {'opencode:b': 'rollover'})
        self.assertIsNone(reopened.parent('opencode:c'))


if __name__ == '__main__':
    unittest.main()
