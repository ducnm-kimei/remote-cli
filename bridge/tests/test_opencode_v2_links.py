"""184: OpenCode 2.x sessions live only in session_v2/session_message/session_part.

Reproduces the real S32 case: a leader resumed by a runner and a lane started
with `opencode run --standalone` under nohup (ppid=1), carrying the leader's
OPENCODE_SESSION_ID next to a stray CLAUDE_CODE_SESSION_ID. Nothing about either
OpenCode session is stored in the bridge's own `sessions` table.
"""
import os
import sqlite3
import threading
import types
import unittest
import uuid
from unittest import mock

from test_bridge import rc
import test_cli_process_links as base


class OpencodeV2LinksTest(unittest.TestCase):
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
        self.bridge.relation_context = threading.local()
        self.bridge.file_accounts = {'fixture': types.SimpleNamespace(
            paths={}, projects=self.work / 'projects', index=[])}
        self.bridge.process_live, self.bridge.pending = {}, {}
        self.bridge.automated_session = mock.Mock(return_value=True)
        store = self.work / 'data' / 'opencode'
        store.mkdir(parents=True)
        self.opencode_db = store / 'opencode.db'
        with sqlite3.connect(self.opencode_db) as db:
            db.executescript("""
                CREATE TABLE session(id TEXT PRIMARY KEY, directory TEXT, time_archived INTEGER);
                CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER);
                CREATE TABLE part(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER);
                CREATE TABLE session_v2(id TEXT PRIMARY KEY, directory TEXT NOT NULL, title TEXT,
                    parent_id TEXT, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL,
                    time_archived INTEGER);
                CREATE TABLE session_message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER);
                CREATE TABLE session_part(message_id TEXT, session_id TEXT, ordinal INTEGER,
                    time_created INTEGER);
            """)
        db.close()
        self.leader_dir = self.work / 'spamkt-cook2-s32'
        self.lane_dir = self.work / 'spamkt-cook2-s32-07'
        self.leader = 'ses_' + uuid.uuid4().hex
        self.lane = 'ses_' + uuid.uuid4().hex
        self.leader_key, self.lane_key = 'opencode:' + self.leader, 'opencode:' + self.lane

    def v2(self, sid, directory, title, created, updated=None, archived=None):
        with sqlite3.connect(self.opencode_db) as db:
            db.execute('INSERT INTO session_v2 VALUES (?,?,?,NULL,?,?,?)',
                       (sid, str(directory), title, int(created * 1000),
                        int((updated or created) * 1000), archived and int(archived * 1000)))
        db.close()

    def activity(self, sid, moment, table='session_message'):
        with sqlite3.connect(self.opencode_db) as db:
            if table == 'session_message':
                db.execute('INSERT INTO session_message VALUES (?,?,?)',
                           (uuid.uuid4().hex, sid, int(moment * 1000)))
            else:
                db.execute('INSERT INTO session_part VALUES (?,?,0,?)', (uuid.uuid4().hex, sid, int(moment * 1000)))
        db.close()

    def processes(self, resumed_leader=True):
        command = ('opencode run --format json --auto -m x/y --agent build --standalone '
                   '--title cook2-S32-07 do the thing')
        ps = rc.ProcessSnapshot()
        ps[13276] = dict(ppid=1, started=self.clock - 8, shell=True)
        ps[13823] = dict(ppid=13276, started=self.clock, cwd=str(self.lane_dir),
                         **rc.process_identity(command))
        if resumed_leader:
            ps[13300] = dict(ppid=1, started=self.clock - 600, shell=True)
            ps[13301] = dict(ppid=13300, started=self.clock - 600, cwd=str(self.leader_dir), resumed=True,
                             **rc.process_identity('opencode run --standalone --title cook2-S32 --session ' +
                                                    self.leader + ' continue'))
        self.ps = ps
        return ps

    def scan(self, environments):
        with mock.patch.object(rc, '_alive', return_value=True), \
                mock.patch.object(rc, 'process_open_files', return_value=[]), \
                mock.patch.object(rc, 'process_cwd', return_value=None):
            return self.bridge._process_signals(self.ps, set(), self.indexes, {}, {}, environments=environments)

    def parent(self, key):
        return rc.SessionLinks(self.work).parent(key)

    def fixture(self, leader_activity=-3):
        self.v2(self.leader, self.leader_dir, 'cook2-S32', self.clock - 3000, updated=self.clock + 400)
        self.activity(self.leader, self.clock + leader_activity)
        self.v2(self.lane, self.lane_dir, 'cook2-S32-07', self.clock + 0.4)

    # Edge ----------------------------------------------------------------
    def test_standalone_lane_links_to_resumed_leader_from_v2_tables_only(self):
        self.fixture()
        stray = str(uuid.uuid4())
        live = self.scan_with_env({'OPENCODE_SESSION_ID': self.leader, 'CLAUDE_CODE_SESSION_ID': stray})
        self.assertIn(self.lane, live)
        self.assertEqual(self.parent(self.lane_key), self.leader_key)

    def scan_with_env(self, env):
        self.processes()
        return self.scan({13823: env})

    def test_activity_in_session_part_alone_is_evidence(self):
        self.v2(self.leader, self.leader_dir, 'cook2-S32', self.clock - 3000)
        self.activity(self.leader, self.clock - 2, table='session_part')
        self.v2(self.lane, self.lane_dir, 'cook2-S32-07', self.clock + 0.4)
        self.scan_with_env({'OPENCODE_SESSION_ID': self.leader, 'CLAUDE_CODE_SESSION_ID': str(uuid.uuid4())})
        self.assertEqual(self.parent(self.lane_key), self.leader_key)

    def test_sprint_inference_without_environment_uses_v2_activity(self):
        self.fixture()
        self.processes()
        self.scan({})
        self.assertEqual(self.parent(self.lane_key), self.leader_key)
        self.assertEqual(rc.SessionLinks(self.work).inferred_kinds([self.lane_key]), {self.lane_key: 'sprint'})

    def test_quiet_sprint_leader_is_still_the_opener(self):
        # 186: a leader blocked in one long tool call has no recent messages; the
        # lane's sprint directory (not activity) settles the stray inherited id.
        self.fixture(leader_activity=-3600)
        for _ in range(3):
            self.scan_with_env({'OPENCODE_SESSION_ID': self.leader, 'CLAUDE_CODE_SESSION_ID': str(uuid.uuid4())})
        self.assertEqual(self.parent(self.lane_key), self.leader_key)
        lines = [call.args for call in self.bridge.log.info.call_args_list if call.args[0].startswith('sessions.link_skip')]
        self.assertEqual(lines, [])
        self.assertNotIn('do the thing', repr(lines))

    def test_unknown_leader_is_reported_not_silent(self):
        self.v2(self.lane, self.lane_dir, 'cook2-S32-07', self.clock + 0.4)
        self.scan_with_env({'OPENCODE_SESSION_ID': 'ses_gone', 'CLAUDE_CODE_SESSION_ID': str(uuid.uuid4())})
        self.assertIsNone(self.parent(self.lane_key))
        reasons = [call.args[3] for call in self.bridge.log.info.call_args_list
                   if call.args[0].startswith('sessions.link_skip')]
        self.assertIn('no_valid_candidate', reasons)

    def test_v2_only_session_exists_for_both_probes(self):
        self.v2(self.leader, self.leader_dir, 'cook2-S32', self.clock)
        self.assertTrue(self.bridge._opencode_db_session_exists(self.leader))
        self.assertFalse(self.bridge._opencode_db_session_exists('ses_nothere'))

    # Restore of an archived but live leader ---------------------------------
    def flags(self, sid=None, archived=0, by=None):
        self.bridge.db.execute('CREATE TABLE IF NOT EXISTS session_flags (id TEXT PRIMARY KEY, archived INTEGER NOT NULL DEFAULT 0,'
                               ' archived_by TEXT, archived_at TEXT, restored_at TEXT, activity_at REAL, viewed_at REAL,'
                               ' archive_activity REAL, restore_hold REAL, archive_reason TEXT, force_closed_at REAL)')
        if sid:
            self.bridge.db.execute('INSERT OR REPLACE INTO session_flags(id,archived,archived_by) VALUES (?,?,?)',
                                   (sid, archived, by))

    def restores(self, **options):
        self.flags(**options)
        calls = []

        class Inline:
            def __init__(self, target=None, args=(), **_):
                self.target, self.args = target, args

            def start(self):
                self.target(*self.args)

        def fake(session, interrupt=False, restore=False):
            calls.append((session['id'], restore))
            return True

        with mock.patch.object(rc.threading, 'Thread', Inline), \
                mock.patch.object(self.bridge, '_archive_opencode', side_effect=fake):
            self.processes()
            self.scan({})
        return calls

    def test_resumed_leader_archived_by_app_is_restored(self):
        self.v2(self.leader, self.leader_dir, 'cook2-S32', self.clock - 3000, archived=self.clock - 100)
        self.v2(self.lane, self.lane_dir, 'cook2-S32-07', self.clock + 0.4)
        self.assertEqual(self.restores(), [(self.leader, True)])
        self.assertEqual(self.restores(), [])  # retry window: no hammering

    def test_auto_archived_flag_is_restored_manual_never(self):
        self.v2(self.leader, self.leader_dir, 'cook2-S32', self.clock - 3000, archived=self.clock - 100)
        self.assertEqual(self.restores(sid=self.leader, archived=1, by='auto'), [(self.leader, True)])
        self.bridge.opencode_restore_attempts.clear()
        self.assertEqual(self.restores(sid=self.leader, archived=1, by='manual'), [])
        self.assertTrue(any(call.args[3] == 'manual_archive' for call in self.bridge.log.info.call_args_list
                            if call.args[0].startswith('sessions.link_skip')))

    def test_new_messages_after_archive_restore_without_a_process(self):
        import time
        now = time.time()
        self.v2(self.leader, self.leader_dir, 'cook2-S32', now - 3000, updated=now - 5, archived=now - 100)
        self.activity(self.leader, now - 5)
        quiet = 'ses_' + uuid.uuid4().hex
        self.v2(quiet, self.leader_dir, 'quiet', now - 3000, updated=now - 5, archived=now - 100)  # only a rename
        self.flags()
        calls = []
        with mock.patch.object(self.bridge, '_archive_opencode',
                               side_effect=lambda session, **kw: calls.append(session['id']) or True), \
                mock.patch.object(rc.threading, 'Thread', lambda target, args, **_: types.SimpleNamespace(
                    start=lambda: target(*args))):
            self.ps = rc.ProcessSnapshot()
            self.ps[1] = dict(ppid=0, started=1)
            self.scan({})
        self.assertEqual(calls, [self.leader])

    def test_archive_call_uses_v1_and_v2_bodies(self):
        bodies = []
        state = {'archived': True}

        class Response:
            def __init__(self, reply):
                self.reply = reply

            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def read(self, *args):
                return rc.json.dumps(self.reply).encode()

        def opener(request, timeout=0):
            url = request if isinstance(request, str) else request.full_url
            if not isinstance(request, str):
                body = rc.json.loads(request.data)
                bodies.append(body)
                state['archived'] = bool(body.get('archived', (body.get('time') or {}).get('archived')))
            return Response({'id': 'ses_x', 'directory': '/d', 'time': {'archived': 5 if state['archived'] else 0}})

        with mock.patch.object(rc, 'urlopen', opener):
            self.assertTrue(self.bridge._archive_opencode({'id': 'ses_x', 'directory': '/d'}, restore=True))
            self.assertTrue(self.bridge._archive_opencode({'id': 'ses_x', 'directory': '/d'}))
        self.assertEqual(bodies, [{'time': {'archived': 0}}, {'time': {'archived': bodies[1]['time']['archived']}}])
        self.assertGreater(bodies[1]['time']['archived'], 0)


if __name__ == '__main__':
    unittest.main()
