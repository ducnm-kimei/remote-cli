"""181: detached children (nohup, ppid=1) linked from inherited session ids."""
import json
import os
import sqlite3
import types
import unittest
from unittest import mock

from test_bridge import rc
import test_cli_process_links as base


class DetachedOpenerTest(unittest.TestCase):
    session_row = base.CliProcessLinksTest.session_row
    signals = base.CliProcessLinksTest.signals

    def setUp(self):
        # Never depend on the ids of the session running these tests.
        cleaned = {key: value for key, value in os.environ.items()
                   if not key.startswith(("CLAUDE_", "RC_", "OPENCODE_"))}
        patcher = mock.patch.dict(os.environ, cleaned, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        base.CliProcessLinksTest.setUp(self)
        self.bridge.data_home = self.work / 'data'
        self.paths = {}
        self.bridge.file_accounts = {'fixture': types.SimpleNamespace(
            paths=self.paths, projects=self.work / 'projects', index=[])}
        directory = self.work / 'data' / 'opencode'
        directory.mkdir(parents=True)
        self.opencode_db = directory / 'opencode.db'
        with sqlite3.connect(self.opencode_db) as db:
            db.executescript("""
                CREATE TABLE session(id TEXT PRIMARY KEY);
                CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER);
                CREATE TABLE part(id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER);
            """)
        db.close()

    # Fixtures -------------------------------------------------------------
    def opencode(self, active_at=None, register=True):
        native, sid, key = self.session_row('opencode')
        with sqlite3.connect(self.opencode_db) as db:
            if register:
                db.execute('INSERT INTO session VALUES (?)', (native,))
            if active_at is not None:
                db.execute('INSERT INTO part VALUES (?,?,?)',
                           ('prt_' + native, native, int(active_at * 1000)))
        db.close()
        return native, key

    def claude(self, active_at=None):
        native, sid, key = self.session_row('claude')
        path = self.work / (native + '.jsonl')
        self.paths[native] = path
        lines = [{'type': 'summary', 'summary': 'no time'}]
        if active_at is not None:
            lines.append({'type': 'assistant', 'timestamp': rc.timestamp(active_at),
                          'message': {'content': 'nested "timestamp" text'}})
        path.write_text(''.join(json.dumps(line) + '\n' for line in lines))
        os.utime(path, (active_at or self.clock - 7200,) * 2)
        return native, key

    def child(self, pid=200, started=None, **extra):
        native, sid, key = self.session_row('opencode')
        self.ps = {pid: dict(ppid=1, started=self.clock if started is None else started,
                             backend='opencode', nativeId=native, headless=True, **extra)}
        return native, key

    def parent(self, key):
        return rc.SessionLinks(self.work).parent(key)

    # Candidate choice -----------------------------------------------------
    def test_opencode_leader_beats_stray_inherited_claude_and_vice_versa(self):
        leader, leader_key = self.opencode(active_at=self.clock - 8)
        stray, _ = self.claude(active_at=self.clock - 3600)
        _, child_key = self.child()
        env = {200: {'OPENCODE_SESSION_ID': leader, 'CLAUDE_CODE_SESSION_ID': stray}}
        self.signals(env)
        self.assertEqual(self.parent(child_key), leader_key)

        quiet, _ = self.opencode(active_at=self.clock - 3600)
        claude, claude_key = self.claude(active_at=self.clock - 2)
        _, child_key = self.child(pid=201)
        self.signals({201: {'OPENCODE_SESSION_ID': quiet, 'CLAUDE_CODE_SESSION_ID': claude}})
        self.assertEqual(self.parent(child_key), claude_key)

    def test_closest_activity_wins_and_no_evidence_means_no_edge(self):
        early, _ = self.opencode(active_at=self.clock - 200)
        late, late_key = self.claude(active_at=self.clock - 1)
        _, child_key = self.child()
        self.signals({200: {'OPENCODE_SESSION_ID': early, 'CLAUDE_CODE_SESSION_ID': late}})
        self.assertEqual(self.parent(child_key), late_key)

        silent, _ = self.opencode()
        stale, _ = self.claude(active_at=self.clock - 3600)
        _, child_key = self.child(pid=201)
        self.signals({201: {'OPENCODE_SESSION_ID': silent, 'CLAUDE_CODE_SESSION_ID': stale}})
        self.assertIsNone(self.parent(child_key))

    def test_activity_after_the_child_started_is_not_evidence(self):
        before, before_key = self.opencode(active_at=self.clock - 100)
        after, _ = self.claude(active_at=self.clock + 60)
        _, child_key = self.child()
        self.signals({200: {'OPENCODE_SESSION_ID': before, 'CLAUDE_CODE_SESSION_ID': after}})
        self.assertEqual(self.parent(child_key), before_key)

    def test_single_valid_candidate_links_but_missing_self_or_cyclic_does_not(self):
        leader, leader_key = self.opencode()
        _, child_key = self.child()
        self.signals({200: {'OPENCODE_SESSION_ID': leader}})
        self.assertEqual(self.parent(child_key), leader_key)

        child, child_key = self.child(pid=201)
        for value in ('ses_missing', child):
            with self.subTest(value=value):
                self.signals({201: {'OPENCODE_SESSION_ID': value}})
                self.assertIsNone(self.parent(child_key))

        other, other_key = self.opencode()
        self.bridge.session_links.add(child_key, other_key)  # The child opened it earlier.
        self.signals({201: {'OPENCODE_SESSION_ID': other}})
        self.assertIsNone(self.parent(child_key))

    def test_session_known_only_to_opencode_database_exists(self):
        native = 'ses_onlyindb'
        with sqlite3.connect(self.opencode_db) as db:
            db.execute('INSERT INTO session VALUES (?)', (native,))
        db.close()
        _, child_key = self.child()
        self.signals({200: {'OPENCODE_SESSION_ID': native}})
        self.assertEqual(self.parent(child_key), 'opencode:' + native)

    def test_valid_rc_opener_is_strongest_and_invalid_one_contests(self):
        leader, _ = self.opencode(active_at=self.clock - 1)
        _, claude_key = self.claude(active_at=self.clock - 3600)
        _, child_key = self.child()
        self.signals({200: {'RC_OPENER': claude_key, 'OPENCODE_SESSION_ID': leader}})
        self.assertEqual(self.parent(child_key), claude_key)

        _, child_key = self.child(pid=201)
        self.signals({201: {'RC_OPENER': 'opencode:ses_gone', 'OPENCODE_SESSION_ID': leader}})
        # A lone candidate contradicted by RC_OPENER still needs activity: it has some.
        self.assertEqual(self.parent(child_key), 'opencode:' + leader)

        quiet, _ = self.opencode()
        _, child_key = self.child(pid=202)
        self.signals({202: {'RC_OPENER': 'opencode:ses_gone', 'OPENCODE_SESSION_ID': quiet}})
        self.assertIsNone(self.parent(child_key))

    # Durability -----------------------------------------------------------
    def test_nohup_edge_survives_exit_restart_and_is_written_once(self):
        leader, leader_key = self.opencode(active_at=self.clock - 5)
        stray, _ = self.claude(active_at=self.clock - 3600)
        _, child_key = self.child()
        env = {200: {'OPENCODE_SESSION_ID': leader, 'CLAUDE_CODE_SESSION_ID': stray}}
        self.signals(env)
        self.ps = {}
        self.signals({})
        self.bridge.session_links = rc.SessionLinks(self.work)
        self.assertEqual(self.bridge.session_links.parent(child_key), leader_key)
        with self.bridge.session_links.connect() as db:
            self.assertEqual(db.execute('SELECT count(*) FROM edges').fetchone()[0], 1)
            self.assertEqual(db.execute('SELECT pid,started FROM leases WHERE id=?', (child_key,)).fetchone(),
                             (200, self.clock))

    def test_resumed_child_and_existing_opener_are_never_rewritten(self):
        leader, leader_key = self.opencode()
        other, _ = self.opencode()
        self.bridge.automated_session = mock.Mock(return_value=True)
        _, child_key = self.child(resumed=True)
        self.signals({200: {'OPENCODE_SESSION_ID': leader}})
        self.assertIsNone(self.parent(child_key))
        self.ps[200].pop('resumed')
        self.signals({200: {'OPENCODE_SESSION_ID': leader}})
        self.signals({200: {'OPENCODE_SESSION_ID': other}})
        self.assertEqual(self.parent(child_key), leader_key)

    def test_leader_held_while_child_runs_then_archived_five_minutes_after_child(self):
        leader, leader_key = self.opencode()
        started = rc.process_started(os.getpid())
        _, child_key = self.child(pid=os.getpid(), started=started)
        self.signals({os.getpid(): {'OPENCODE_SESSION_ID': leader}})
        ledger = self.bridge.session_links
        self.assertEqual(ledger.parent(child_key), leader_key)
        result = ledger.check(leader_key, lambda child, seen: True)
        self.assertTrue(result['blocked'])
        self.assertEqual(result['reason'], 'child_running')

        # Same edge for a child that has exited: closed at T -> ready at T + 300.
        other, other_key = self.opencode()
        _, gone_key = self.child(pid=999999, started=self.clock)
        self.signals({999999: {'OPENCODE_SESSION_ID': other}})
        self.assertEqual(ledger.parent(gone_key), other_key)
        ledger.observe(gone_key, True, at=self.clock + 10)
        with mock.patch.object(rc, 'process_started', return_value=None):
            result = ledger.check(other_key, lambda child, seen: True)
        self.assertFalse(result['blocked'])
        self.assertEqual(result['readyAt'], self.clock + 310)

    # Privacy and cost -----------------------------------------------------
    def test_only_session_ids_are_kept_or_logged(self):
        leader, _ = self.opencode()
        _, child_key = self.child()
        self.ps[200]['environment'] = {'OPENCODE_SESSION_ID': leader, 'SECRET_TOKEN': 'do-not-store'}
        environments = rc.process_environments(self.ps)
        self.assertEqual(environments, {200: {'OPENCODE_SESSION_ID': leader}})
        self.signals(environments)
        self.assertNotIn('do-not-store', repr(self.bridge.log.mock_calls))
        with self.bridge.session_links.connect() as db:
            self.assertNotIn('do-not-store', repr(list(db.execute('SELECT * FROM edges'))))
        text = 'PATH=/bin OPENCODE_SESSION_ID=ses_abc TOKEN=zzz CLAUDE_CODE_SESSION_ID=x'
        self.assertEqual(rc._selected_environment(text),
                         {'OPENCODE_SESSION_ID': 'ses_abc', 'CLAUDE_CODE_SESSION_ID': 'x'})

    def test_environment_read_once_per_process_lifetime_and_skipped_once_linked(self):
        cache = {}
        processes = {200: dict(ppid=1, started=1, backend='opencode')}
        with mock.patch.object(rc, 'read_process_environment', return_value={}) as read:
            for _ in range(3):
                rc.process_environments(processes, cache=cache)
            self.assertEqual(read.call_count, 1)
        with mock.patch.object(rc, 'read_process_environment', return_value=None) as read:
            processes[200]['started'] = 2
            for _ in range(2):
                rc.process_environments(processes, cache=cache)
            self.assertEqual(read.call_count, 2)  # A failed read is retried.

        leader, _ = self.opencode()
        _, child_key = self.child()
        self.signals({200: {'OPENCODE_SESSION_ID': leader}})
        self.assertEqual(self.bridge._linked_process_pids(self.ps), {200})

    def test_activity_lookups_are_cached_per_process(self):
        early, _ = self.opencode(active_at=self.clock - 50)
        late, _ = self.claude(active_at=self.clock - 3600)
        self.child()
        env = {200: {'OPENCODE_SESSION_ID': early, 'CLAUDE_CODE_SESSION_ID': late}}
        with mock.patch.object(self.bridge, '_session_activity_before',
                               return_value=None) as activity:
            self.signals(env)
            self.signals(env)
        self.assertEqual(activity.call_count, 2)  # Two candidates, one evaluation.


class JsonlActivityTest(unittest.TestCase):
    def test_stops_at_older_entries_and_ignores_escaped_keys(self):
        import tempfile
        with tempfile.NamedTemporaryFile('w', suffix='.jsonl', delete=False) as stream:
            for moment in (100, 900, 990, 1100):
                stream.write(json.dumps({'timestamp': rc.timestamp(1_800_000_000 + moment),
                                         'text': '{"timestamp": "2000-01-01T00:00:00Z"}'}) + '\n')
            name = stream.name
        self.addCleanup(os.unlink, name)
        os.utime(name, (1_800_001_100,) * 2)
        self.assertEqual(rc.jsonl_activity(name, 1_800_000_700, 1_800_001_000), 1_800_000_990)
        self.assertIsNone(rc.jsonl_activity(name, 1_800_002_000, 1_800_003_000))


if __name__ == '__main__':
    unittest.main()
