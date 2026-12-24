"""168: process identity -> durable cross-CLI edges, without real CLIs."""
import uuid
import tempfile
import sqlite3
import threading
import unittest
from pathlib import Path
from unittest import mock

from test_bridge import rc



class CliProcessLinksTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=Path(__file__).parent)
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.clock = 1800000000
        self.bridge = rc.Bridge.__new__(rc.Bridge)
        self.bridge.lock = threading.RLock()
        self.bridge.closed = threading.Event()
        self.bridge.db = sqlite3.connect(':memory:')
        self.addCleanup(self.bridge.db.close)
        self.bridge.db.execute('CREATE TABLE sessions(id TEXT PRIMARY KEY, value TEXT)')
        self.bridge.db.execute('CREATE TABLE project_roots(directory TEXT PRIMARY KEY, root TEXT)')
        self.bridge.session_links = rc.SessionLinks(self.work)
        self.bridge.process_sessions = {}
        self.bridge.runtimes = {}
        self.bridge.file_accounts = {}
        self.bridge.home = self.work
        self.bridge.legacy_projects = False
        self.bridge.default_account = 'fixture'
        self.bridge.accounts = {'fixture': {}}
        self.indexes = {'fixture': []}
        self.bridge._apply_background_work = mock.Mock()
        self.bridge.remember_session_provenance = mock.Mock()
        self.bridge._claude_key_for_native = lambda value: 'claude:' + (
            value if ':' in value else 'fixture:' + value)
        self.bridge._claude_key_for_native_direct = lambda value: None
        self.bridge.log = mock.Mock()
        self.ps = {}

    def session_row(self, backend):
        native = 'ses_' + uuid.uuid4().hex if backend == 'opencode' else str(uuid.uuid4())
        if backend == 'claude':
            sid = 'fixture:' + native
            path = self.work / (native + '.jsonl')
            path.touch()
            self.indexes['fixture'].append((0, str(path), path.stat()))
        else:
            sid = {'codex': 'cdx:', 'antigravity': 'agy:', 'opencode': ''}[backend] + native
        value = dict(id=sid, nativeId=native, backend=backend, directory=str(self.work),
                     createdAt=rc.timestamp(self.clock), createdAtTrusted=True, title='Same title')
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute('INSERT OR REPLACE INTO sessions VALUES (?,?)', (sid, rc.encode(value)))
        return native, sid, self.bridge.relation_key(backend, sid)

    def signals(self, environments):
        with mock.patch.object(rc, '_alive', return_value=True), \
                mock.patch.object(rc, 'process_open_files', return_value=[]), \
                mock.patch.object(rc, 'process_cwd', return_value=str(self.work)), \
                mock.patch.object(self.bridge, '_native_rollout_exists', return_value=True), \
                mock.patch.object(self.bridge, '_antigravity_session_exists', return_value=True):
            return self.bridge._process_signals(self.ps, set(), self.indexes, {}, {}, environments=environments)

    def test_orphan_duplicate_variables_name_one_parent(self):
        native, sid, _ = self.session_row('claude')
        env = {'CLAUDE_CODE_SESSION_ID': native, 'RC_OPENER': 'claude:' + sid}
        self.assertEqual(rc.environment_opener({200: {'ppid': 1}}, 200, env), ('claude', sid))

    def test_every_pair_intact_and_orphan_writes_once_and_survives_restart(self):
        for orphan in (False, True):
            for parent_backend in rc.CLI_OPENER_VARIABLES:
                for child_backend in rc.CLI_OPENER_VARIABLES:
                    with self.subTest(orphan=orphan, parent=parent_backend, child=child_backend):
                        parent, parent_sid, parent_key = self.session_row(parent_backend)
                        child, child_sid, child_key = self.session_row(child_backend)
                        self.ps = {
                            100: dict(ppid=1, started=self.clock - 10, backend=parent_backend, nativeId=parent),
                            200: dict(ppid=1 if orphan else 100, started=self.clock,
                                      backend=child_backend, nativeId=child, headless=True),
                        }
                        env = {200: {'RC_OPENER': parent_key}}
                        if parent_backend != 'opencode':
                            env[200][rc.CLI_OPENER_VARIABLES[parent_backend]] = parent
                        for _ in range(2):
                            self.signals(env)
                        self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)
                        self.ps.pop(100)
                        self.signals({})
                        self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)
        self.bridge.session_links = rc.SessionLinks(self.work)
        self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)

    def test_codex_exec_without_open_rollout_uses_unique_creation_and_cwd(self):
        parent, parent_sid, parent_key = self.session_row('claude')
        _, child_sid, child_key = self.session_row('codex')
        self.ps = {200: dict(ppid=1, started=self.clock, backend='codex', headless=True)}
        env = {200: {'CLAUDE_CODE_SESSION_ID': parent, 'RC_OPENER': parent_key}}
        self.assertIn(child_sid, self.signals(env))
        self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)

    def test_codex_ambiguous_creation_is_unknown(self):
        parent, _, parent_key = self.session_row('claude')
        children = [self.session_row('codex') for _ in range(2)]
        self.ps = {200: dict(ppid=1, started=self.clock, backend='codex', headless=True)}
        self.signals({200: {'CLAUDE_CODE_SESSION_ID': parent}})
        for _, _, key in children:
            self.assertIsNone(self.bridge.session_links.parent(key))

    def test_cached_codex_identity_expires_on_pid_reuse(self):
        native, sid, key = self.session_row('codex')
        self.ps = {200: dict(ppid=1, started=self.clock, backend='codex', nativeId=native, headless=True)}
        self.signals({})
        self.ps[200].pop('nativeId')
        self.assertIn(sid, self.signals({}))
        self.ps[200]['started'] += 120
        self.assertNotIn(sid, self.signals({}))

    def test_conflicting_parent_variables_and_foreign_account_are_rejected(self):
        _, _, child_key = self.session_row('codex')
        child = child_key.split(':', 1)[1]
        parent, _, _ = self.session_row('claude')
        self.ps = {200: dict(ppid=1, started=self.clock, backend='codex', nativeId=child)}
        for environment in (
                {'CLAUDE_CODE_SESSION_ID': parent, 'RC_OPENER': 'opencode:ses_other'},
                {'RC_OPENER': 'claude:foreign:' + parent}):
            self.signals({200: environment})
            self.assertIsNone(self.bridge.session_links.parent(child_key))

    def test_other_project_rejected_but_registered_worktree_allowed(self):
        parent, parent_sid, parent_key = self.session_row('claude')
        child, child_sid, child_key = self.session_row('codex')
        with self.bridge.db:
            value = dict(id=child_sid, backend='codex', directory=str(self.work / 'task'))
            self.bridge.db.execute('UPDATE sessions SET value=? WHERE id=?', (rc.encode(value), child_sid))
        self.ps = {200: dict(ppid=1, started=self.clock, backend='codex', nativeId=child)}
        env = {200: {'RC_OPENER': parent_key}}
        self.signals(env)
        self.assertIsNone(self.bridge.session_links.parent(child_key))
        with self.bridge.db:
            self.bridge.db.execute('INSERT INTO project_roots VALUES (?,?)',
                                   (str(self.work / 'task'), str(self.work)))
        self.signals(env)
        self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)

    def test_multiple_cli_generations_and_two_children_persist_without_cycles(self):
        rows = [self.session_row(backend) for backend in ('claude', 'codex', 'opencode', 'antigravity', 'codex')]
        for index, (_, _, key) in enumerate(rows):
            backend = key.split(':', 1)[0]
            self.ps[100 + index] = dict(ppid=1, started=self.clock + index, backend=backend,
                                        nativeId=rows[index][0])
        env = {101: {'RC_OPENER': rows[0][2]}, 102: {'RC_OPENER': rows[1][2]},
               103: {'RC_OPENER': rows[2][2]}, 104: {'RC_OPENER': rows[0][2]}}
        self.signals(env)
        self.signals(env)
        ledger = rc.SessionLinks(self.work)
        self.assertEqual(ledger.parent(rows[1][2]), rows[0][2])
        self.assertEqual(ledger.parent(rows[4][2]), rows[0][2])
        self.assertEqual(ledger.parent(rows[3][2]), rows[2][2])
        with self.assertRaises(ValueError):
            ledger.add(rows[3][2], rows[0][2])
        with ledger.connect() as db:
            self.assertEqual(db.execute('SELECT count(*) FROM edges').fetchone()[0], 4)

    def test_orphan_first_scan_after_parent_exit_uses_environment(self):
        _, _, parent_key = self.session_row('codex')
        child, _, child_key = self.session_row('claude')
        self.ps = {200: dict(ppid=1, started=self.clock, backend='claude', nativeId=child, headless=True)}
        self.signals({200: {'RC_OPENER': parent_key}})
        self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)

    def test_two_possible_writers_and_resumed_or_server_processes_stay_unknown(self):
        _, _, parent_key = self.session_row('claude')
        _, child_sid, child_key = self.session_row('codex')
        self.ps = {pid: dict(ppid=1, started=self.clock, backend='codex', headless=True)
                   for pid in (200, 201)}
        env = {pid: {'RC_OPENER': parent_key} for pid in self.ps}
        self.assertNotIn(child_sid, self.signals(env))
        self.ps.pop(201)
        for flag in ('resumed', 'server'):
            self.ps[200][flag] = True
            self.assertNotIn(child_sid, self.signals(env))
            self.ps[200].pop(flag)
        self.assertIsNone(self.bridge.session_links.parent(child_key))

    def test_nearest_cli_beats_outer_opener_even_with_broken_shell_chain(self):
        environment = {'RC_OPENER': 'claude:fixture:outer', 'CODEX_THREAD_ID': 'inner'}
        processes = {100: dict(backend='codex', ppid=1), 200: dict(ppid=100)}
        self.assertEqual(rc.environment_opener(processes, 200, environment), ('codex', 'inner'))

    def test_orphan_opencode_pid_cannot_name_a_reused_process(self):
        processes = {100: dict(ppid=1, started=self.clock + 1, backend='opencode', nativeId='ses_reused'),
                     200: dict(ppid=1, started=self.clock, backend='codex')}
        self.assertIsNone(rc.environment_opener(processes, 200, {'OPENCODE_PID': '100'}))

    def test_codex_open_file_identity_remains_when_the_rollout_closes(self):
        parent, _, parent_key = self.session_row('claude')
        native, sid, child_key = self.session_row('codex')
        self.ps = {200: dict(ppid=1, started=self.clock - 100, **rc.process_identity('codex exec'))}
        env = {200: {'RC_OPENER': parent_key}}
        rollout = '/fixture/rollout-2026-' + native + '.jsonl'
        with mock.patch.object(rc, '_alive', return_value=True),                 mock.patch.object(rc, 'process_open_files', return_value=[rollout]):
            result = self.bridge._process_signals(self.ps, set(), self.indexes, {}, {}, environments=env)
        self.assertIn(sid, result)
        self.assertIn(sid, self.signals(env))
        self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)

    def test_multiple_open_rollouts_do_not_use_cached_or_cwd_identity(self):
        first, sid, _ = self.session_row('codex')
        second, _, _ = self.session_row('codex')
        self.ps = {200: dict(ppid=1, started=self.clock, backend='codex', nativeId=first, headless=True)}
        self.signals({})
        self.ps[200].pop('nativeId')
        paths = ['/fixture/rollout-2026-' + native + '.jsonl' for native in (first, second)]
        with mock.patch.object(rc, '_alive', return_value=True),                 mock.patch.object(rc, 'process_open_files', return_value=paths):
            result = self.bridge._process_signals(self.ps, set(), self.indexes, {}, {}, environments={})
        self.assertNotIn(sid, result)
