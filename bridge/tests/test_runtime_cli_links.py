"""168 review: runtime descendants reach the same ledger and GET /sessions as terminals."""
import contextlib
import json
import io
import os
import subprocess
import sys
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
import uuid
from unittest import mock
from urllib.parse import urlencode

from test_bridge import rc


class PermissionFixture:
    def __init__(self, path, bridge):
        Path(path).touch()

    def serve_forever(self):
        pass

    def shutdown(self):
        pass

    def server_close(self):
        pass


class RuntimeCliLinksTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=Path(__file__).parent)
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.home = self.work / 'home'
        self.project = self.home / '.claude/projects/fixture'
        self.project.mkdir(parents=True)
        self.ps = {}
        self.stack = contextlib.ExitStack()
        self.addCleanup(self.stack.close)
        patches = (
            mock.patch.object(rc, 'PermissionServer', PermissionFixture),
            mock.patch.object(rc, 'NotifyServer', side_effect=OSError('fixture')),
            mock.patch.object(rc.threading, 'Thread'),
            mock.patch.object(rc, 'process_snapshot', side_effect=lambda: self.ps),
            mock.patch.object(rc, 'process_started', side_effect=lambda pid: self.ps.get(pid, {}).get('started')),
            mock.patch.object(rc, '_alive', return_value=True),
            mock.patch.object(rc, 'process_open_files', return_value=[]),
            mock.patch.object(rc, 'process_cwd', return_value=None),
            mock.patch.object(rc, 'read_process_environment', return_value={}),
            mock.patch.object(rc, 'login_session_info', return_value={}),
        )
        for patch in patches:
            self.stack.enter_context(patch)
        self.bridge = rc.Bridge('fixture', state=self.work / 'state', home=self.home,
                                alias_output='', binary=False, agy_binary=False, codex_binary=False,
                                auto_archive_minutes=0)
        self.addCleanup(self.close_bridge)
        self.stack.enter_context(mock.patch.object(self.bridge, '_native_rollout_exists', return_value=True))
        self.stack.enter_context(mock.patch.object(self.bridge, '_antigravity_session_exists', return_value=True))
        self.stack.enter_context(mock.patch.object(self.bridge.codex, 'checked', side_effect=contextlib.nullcontext))
        self.stack.enter_context(mock.patch.object(self.bridge.codex, 'session_page', side_effect=self.codex_page))
        self.stack.enter_context(mock.patch.object(self.bridge, 'refresh_recovery'))
        self.stack.enter_context(mock.patch.object(self.bridge, '_refresh_process_workers'))

    def close_bridge(self):
        self.bridge.runtimes.clear()
        self.bridge.close()

    def codex_page(self, limit, before, directory, archived):
        rows = [json.loads(raw) for raw, in self.bridge.db.execute(
            "SELECT value FROM sessions WHERE id LIKE 'cdx:%'")]
        return rows, None

    def session(self, backend, native=None):
        native = native or ('ses_' + uuid.uuid4().hex if backend == 'opencode' else str(uuid.uuid4()))
        sid = {'claude': self.bridge.default_account + ':', 'codex': 'cdx:',
               'antigravity': 'agy:', 'opencode': ''}[backend] + native
        value = dict(id=sid, nativeId=native, backend=backend, directory=str(self.work),
                     createdAt=rc.timestamp(1800000000), createdAtTrusted=True,
                     updatedAt=rc.timestamp(1800000000), title='Fixture', status='idle', state='idle',
                     origin='terminal', interactiveSession=True)
        if backend == 'claude':
            path = self.project / (native + '.jsonl')
            path.write_text(json.dumps({'type': 'user', 'cwd': str(self.work),
                                        'message': {'content': 'Fixture'}}) + '\n')
        with self.bridge.db:
            self.bridge.db.execute('INSERT INTO sessions VALUES (?,?)', (sid, rc.encode(value)))
        return native, sid, self.bridge.relation_key(backend, sid)

    def scan(self):
        self.bridge.refresh_snapshot(force=True)

    def http_sessions(self, backend):
        # Exercise the HTTP route and its real list implementation without binding a socket.
        handler = rc.Handler.__new__(rc.Handler)
        handler.command = 'GET'
        handler.path = '/sessions?backend=' + backend + '&directory=' + str(self.work) + '&refresh=1'
        handler.headers = {}
        handler.respond = mock.Mock()
        handler.dispatch_authorized(self.bridge)
        args = handler.respond.call_args.args
        self.assertEqual(args[0], 200, args)
        return {row['id']: row for row in args[1]}

    def test_bridge_claude_runtime_codex_exec_reaches_ledger_and_http(self):
        parent, parent_sid, parent_key = self.session('claude')
        child, child_sid, child_key = self.session('codex')
        self.ps = {100: dict(ppid=1, started=1800000000, backend='claude', nativeId=parent, headless=True),
                   200: dict(ppid=100, started=1800000000, **rc.process_identity('codex exec -m fixture'),
                             cwd=str(self.work), environment={'CLAUDE_CODE_SESSION_ID': parent, 'RC_OPENER': parent_key})}
        self.bridge.runtimes[parent_sid] = SimpleNamespace(process=SimpleNamespace(pid=100, poll=lambda: None), status='idle')
        self.assertIn(200, rc.excluded_processes(self.ps, {100}))
        self.scan()
        self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)
        self.assertEqual(self.http_sessions('codex')[child_sid]['parentSessionId'], parent_key)

    def parent_environment(self, backend, native, sid, context):
        if context == 'runtime':
            environment = rc.tracking_environment({'PATH': '/fixture/bin'}, backend, sid,
                                                   self.bridge.state, self.bridge.default_account)
        else:
            environment = {}
        if backend == 'opencode':
            environment['RC_OPENER'] = 'opencode:' + native
        else:
            environment[rc.CLI_OPENER_VARIABLES[backend]] = native
        return environment

    def run_matrix(self, context):
        for parent_backend in rc.CLI_OPENER_VARIABLES:
            for child_backend in rc.CLI_OPENER_VARIABLES:
                with self.subTest(context=context, parent=parent_backend, child=child_backend):
                    self.bridge.runtimes.clear()
                    parent, parent_sid, parent_key = self.session(parent_backend)
                    child, child_sid, child_key = self.session(child_backend)
                    environment = self.parent_environment(parent_backend, parent, parent_sid, context)
                    self.ps = {
                        100: dict(ppid=1, started=1800000000, backend=parent_backend, nativeId=parent),
                        200: dict(ppid=1 if context == 'orphan' else 100, started=1800000001,
                                  backend=child_backend, nativeId=child, headless=True,
                                  environment=environment),
                    }
                    if context == 'runtime':
                        self.bridge.runtimes[parent_sid] = SimpleNamespace(
                            process=SimpleNamespace(pid=100, poll=lambda: None), status='idle')
                    for _ in range(2):
                        self.scan()
                    self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)
                    rows = self.http_sessions(child_backend)
                    expected = parent_sid if parent_backend == child_backend else parent_key
                    self.assertEqual(rows[child_sid]['parentSessionId'], expected)
                    with self.bridge.session_links.connect() as db:
                        self.assertEqual(db.execute('SELECT count(*) FROM edges WHERE opened=?',
                                                    (child_key,)).fetchone()[0], 1)
                    # Native process loss and a fresh ledger reader preserve the opener.
                    self.ps.pop(100)
                    self.bridge.runtimes.clear()
                    self.scan()
                    self.bridge.session_links = rc.SessionLinks(self.bridge.state)
                    self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)

    def test_all_pairs_with_bridge_runtime_roots(self):
        self.run_matrix('runtime')

    def test_all_pairs_from_terminal(self):
        self.run_matrix('terminal')

    def test_all_pairs_orphaned_before_first_scan(self):
        self.run_matrix('orphan')

    def test_runtime_grandchildren_across_all_backends(self):
        rows = [self.session(backend) for backend in ('claude', 'codex', 'opencode', 'antigravity')]
        for index, backend in enumerate(('claude', 'codex', 'opencode', 'antigravity')):
            self.ps[100 + index] = dict(ppid=99 + index if index else 1, started=1800000000 + index,
                                       backend=backend, nativeId=rows[index][0], headless=True)
            if index:
                parent_backend = ('claude', 'codex', 'opencode')[index - 1]
                self.ps[100 + index]['environment'] = self.parent_environment(
                    parent_backend, rows[index - 1][0], rows[index - 1][1], 'runtime')
        self.bridge.runtimes[rows[0][1]] = SimpleNamespace(process=SimpleNamespace(pid=100, poll=lambda: None), status='idle')
        for _ in range(2):
            self.scan()
        for index in range(1, len(rows)):
            self.assertEqual(self.bridge.session_links.parent(rows[index][2]), rows[index - 1][2])
            backend = ('codex', 'opencode', 'antigravity')[index - 1]
            self.assertEqual(self.http_sessions(backend)[rows[index][1]]['parentSessionId'], rows[index - 1][2])

    def test_wrapper_edge_is_immutable_and_duplicate_evidence_is_idempotent(self):
        parent, parent_sid, parent_key = self.session('claude')
        child, child_sid, child_key = self.session('codex')
        _, _, original = self.session('opencode')
        self.bridge.session_links.add(original, child_key)
        self.ps = {100: dict(ppid=1, started=1800000000, backend='claude', nativeId=parent),
                   200: dict(ppid=100, started=1800000001, backend='codex', nativeId=child,
                             environment={'RC_OPENER': parent_key})}
        self.bridge.runtimes[parent_sid] = SimpleNamespace(process=SimpleNamespace(pid=100, poll=lambda: None), status='idle')
        self.scan()
        self.assertEqual(self.bridge.session_links.parent(child_key), original)
        self.assertEqual(self.http_sessions('codex')[child_sid]['parentSessionId'], original)

    def test_helper_descendants_stay_excluded(self):
        parent, parent_sid, parent_key = self.session('claude')
        child, _, child_key = self.session('codex')
        self.ps = {100: dict(ppid=1, started=1800000000, backend='claude', nativeId=parent),
                   150: dict(ppid=100, started=1800000001),
                   200: dict(ppid=150, started=1800000002, backend='codex', nativeId=child,
                             environment={'RC_OPENER': parent_key})}
        self.bridge.runtimes[parent_sid] = SimpleNamespace(process=SimpleNamespace(pid=100, poll=lambda: None), status='idle')
        helper = mock.Mock(pid=150)
        self.bridge.helper_processes.add(helper)
        self.scan()
        self.assertIsNone(self.bridge.session_links.parent(child_key))
        self.bridge.helper_processes.clear()

    def test_shared_codex_app_server_is_not_one_thread_owner(self):
        _, parent_sid, parent_key = self.session('codex')
        child, child_sid, child_key = self.session('claude')
        self.ps = {100: dict(ppid=1, started=1800000000,
                             **rc.process_identity('codex -c approvals_reviewer="user" app-server')),
                   200: dict(ppid=100, started=1800000001, backend='claude', nativeId=child,
                             environment={'CODEX_THREAD_ID': parent_sid[4:]})}
        self.bridge.runtimes[parent_sid] = SimpleNamespace(process=None, status='idle')
        self.scan()
        self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)
        self.assertEqual(self.http_sessions('claude')[child_sid]['parentSessionId'], parent_key)
        self.assertNotIn(100, self.bridge.process_sessions)

    def test_exited_runtime_cannot_claim_a_reused_pid(self):
        old, old_sid, old_key = self.session('claude')
        actual, actual_sid, actual_key = self.session('claude')
        child, _, child_key = self.session('codex')
        self.bridge.runtimes[old_sid] = SimpleNamespace(
            process=SimpleNamespace(pid=100, poll=lambda: 0), status='idle')
        self.ps = {100: dict(ppid=1, started=1800000100, backend='claude', nativeId=actual),
                   200: dict(ppid=100, started=1800000101, backend='codex', nativeId=child,
                             environment={'CLAUDE_CODE_SESSION_ID': actual})}
        self.scan()
        self.assertEqual(self.bridge.session_links.parent(child_key), actual_key)
        self.assertNotEqual(self.bridge.session_links.parent(child_key), old_key)

    def test_child_first_then_restart_and_paginated_parent_list(self):
        parent_native = str(uuid.uuid4())
        parent_key = 'claude:' + self.bridge.default_account + ':' + parent_native
        child, child_sid, child_key = self.session('codex')
        self.ps = {200: dict(ppid=1, started=1800000000, backend='codex', nativeId=child,
                             environment={'RC_OPENER': parent_key})}
        self.scan()
        self.assertEqual(self.http_sessions('codex')[child_sid]['parentSessionId'], parent_key)
        self.session('claude', native=parent_native)
        self.session('claude')
        self.ps = {}
        self.scan()
        self.close_bridge()
        self.bridge = rc.Bridge('fixture', state=self.work / 'state', home=self.home,
                                alias_output='', binary=False, agy_binary=False, codex_binary=False,
                                auto_archive_minutes=0)
        self.stack.enter_context(mock.patch.object(self.bridge.codex, 'checked', side_effect=contextlib.nullcontext))
        self.stack.enter_context(mock.patch.object(self.bridge.codex, 'session_page', side_effect=self.codex_page))
        self.stack.enter_context(mock.patch.object(self.bridge, 'refresh_recovery'))
        self.assertEqual(self.http_sessions('codex')[child_sid]['parentSessionId'], parent_key)
        seen = set()
        cursor = None
        for _ in range(4):
            handler = rc.Handler.__new__(rc.Handler)
            handler.command = 'GET'
            query = dict(backend='claude', directory=str(self.work), limit=1)
            if cursor:
                query['before'] = cursor
            handler.path = '/sessions?' + urlencode(query)
            handler.headers = {}
            handler.respond = mock.Mock()
            handler.dispatch_authorized(self.bridge)
            status, rows, headers = handler.respond.call_args.args
            self.assertEqual(status, 200)
            for row in rows:
                self.assertNotIn(row['id'], seen)
                seen.add(row['id'])
            cursor = headers.get('X-RC-Next-Cursor')
            if not cursor:
                break
        self.assertIn(parent_key.split(':', 1)[1], seen)
        self.assertEqual(len(seen), 2)
        self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)

    def test_exact_wrapper_leases_identify_each_cli_without_argv_or_open_files(self):
        root, root_sid, root_key = self.session('claude')
        commands = {'claude': 'claude -p', 'codex': 'codex exec',
                    'opencode': 'opencode run', 'antigravity': 'agy -p'}
        for backend, command in commands.items():
            with self.subTest(backend=backend):
                parent, parent_sid, parent_key = self.session(backend)
                child, child_sid, child_key = self.session('codex')
                self.bridge.session_links.add(root_key, parent_key, pid=200, started=1800000001)
                self.ps = {100: dict(ppid=1, started=1800000000, backend='claude', nativeId=root),
                           200: dict(ppid=100, started=1800000001, **rc.process_identity(command)),
                           300: dict(ppid=200, started=1800000002, backend='codex', nativeId=child)}
                self.bridge.runtimes = {root_sid: SimpleNamespace(
                    process=SimpleNamespace(pid=100, poll=lambda: None), status='idle')}
                self.scan()
                self.assertEqual(self.bridge.process_sessions[200], (1800000001, parent_key))
                self.assertEqual(self.bridge.session_links.parent(child_key), parent_key)
                self.assertEqual(self.http_sessions('codex')[child_sid]['parentSessionId'],
                                 parent_sid if backend == 'codex' else parent_key)


    def test_stale_or_ambiguous_leases_never_attach_to_distant_ancestors(self):
        root, root_sid, root_key = self.session('claude')
        commands = {'claude': 'claude -p', 'codex': 'codex exec',
                    'opencode': 'opencode run', 'antigravity': 'agy -p'}
        for backend, command in commands.items():
            for ambiguous in (False, True):
                with self.subTest(backend=backend, ambiguous=ambiguous):
                    parent, parent_sid, parent_key = self.session(backend)
                    child, _, child_key = self.session('codex')
                    self.bridge.session_links.add(root_key, parent_key, pid=200, started=1800000001)
                    if ambiguous:
                        _, _, other_key = self.session(backend)
                        self.bridge.session_links.add(root_key, other_key, pid=200, started=1800000001)
                    started = 1800000001 if ambiguous else 1800000200
                    self.ps = {100: dict(ppid=1, started=1800000000, backend='claude', nativeId=root),
                               200: dict(ppid=100, started=started, **rc.process_identity(command)),
                               300: dict(ppid=200, started=started + 1, backend='codex', nativeId=child)}
                    self.bridge.runtimes = {root_sid: SimpleNamespace(
                        process=SimpleNamespace(pid=100, poll=lambda: None), status='idle')}
                    self.scan()
                    self.assertNotIn(200, self.bridge.process_sessions)
                    self.assertIsNone(self.bridge.session_links.parent(child_key))

    def test_foreign_parent_scopes_and_conflicting_orphan_evidence_are_rejected(self):
        child, _, child_key = self.session('codex')
        own = str(uuid.uuid4())
        invalid = ('claude:foreign:' + own, 'codex:other-server:' + own,
                   'antigravity:other-server:' + own, 'opencode:other-server:ses_parent')
        for parent in invalid:
            with self.subTest(parent=parent):
                self.ps = {200: dict(ppid=1, started=1800000000, backend='codex', nativeId=child,
                                     environment={'RC_OPENER': parent})}
                self.scan()
                self.assertIsNone(self.bridge.session_links.parent(child_key))
        self.ps[200]['environment'] = {'CODEX_THREAD_ID': own,
                                      'CLAUDE_CODE_SESSION_ID': str(uuid.uuid4())}
        self.scan()
        self.assertIsNone(self.bridge.session_links.parent(child_key))



class TrackingEnvironmentTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=Path(__file__).parent)
        self.addCleanup(self.temp.cleanup)
        self.state = Path(self.temp.name)

    def test_native_stamps_reach_wrappers_for_each_parent_backend(self):
        for backend in rc.CLI_OPENER_VARIABLES:
            native = 'ses_parent' if backend == 'opencode' else str(uuid.uuid4())
            sid = 'agy:' + native if backend == 'antigravity' else native
            if backend == 'claude':
                sid = 'fixture:' + native
            expected = backend + ':' + sid
            for tracked in (False, True):
                with self.subTest(parent=backend, tracked=tracked):
                    env = rc.tracking_environment({'PATH': '/fixture/bin'}, backend, sid,
                                                   self.state, 'fixture') if tracked else {}
                    if backend == 'opencode':
                        env['RC_OPENER'] = expected
                    else:
                        env[rc.CLI_OPENER_VARIABLES[backend]] = native
                    self.assertEqual(rc.opener_environment(env), expected if tracked or backend != 'claude'
                                     else 'claude:' + native)

    def test_multiple_inherited_native_stamps_use_nearest_cli(self):
        native = str(uuid.uuid4())
        outer = str(uuid.uuid4())
        for backend, variable in rc.CLI_OPENER_VARIABLES.items():
            if backend == 'opencode':
                continue
            env = {'CLAUDE_CODE_SESSION_ID': outer, 'CODEX_THREAD_ID': outer,
                   'ANTIGRAVITY_CONVERSATION_ID': outer, variable: native,
                   'RC_OPENER': 'claude:fixture:' + outer}
            ps = {100: dict(backend=backend, ppid=1), 200: dict(ppid=100)}
            with self.subTest(parent=backend), mock.patch.object(rc, 'process_snapshot', return_value=ps), \
                    mock.patch.object(rc.os, 'getpid', return_value=200):
                expected = backend + ':' + ('agy:' if backend == 'antigravity' else '') + native
                self.assertEqual(rc.opener_environment(env), expected)
        with mock.patch.object(rc, 'process_snapshot', return_value={}), \
                mock.patch.object(rc.os, 'getpid', return_value=200):
            self.assertIsNone(rc.opener_environment(env))

    def test_tracking_clears_all_inherited_parent_stamps(self):
        inherited = {name: 'inherited' for name in rc.CLI_OPENER_VARIABLES.values()}
        inherited['PATH'] = '/fixture/bin'
        for backend in rc.CLI_OPENER_VARIABLES:
            env = rc.tracking_environment(inherited, backend, 'child', self.state)
            self.assertTrue(all(name not in env for name in rc.CLI_OPENER_VARIABLES.values()))
            self.assertEqual(env['RC_OPENER'], backend + ':child')
            self.assertEqual(env['PATH'].split(rc.os.pathsep)[0], str(self.state / 'link-bin'))

    def test_shared_codex_server_launch_passes_tracking_through_shell_policy(self):
        adapter = SimpleNamespace(bridge=SimpleNamespace(state=self.state))
        with mock.patch.object(rc.subprocess, 'Popen') as popen, mock.patch.object(rc.threading, 'Thread'):
            rc.CodexRPC(adapter, '/fixture/codex', {'PATH': '/fixture/bin', 'CODEX_THREAD_ID': 'stale'})
        args, kwargs = popen.call_args
        env = kwargs['env']
        self.assertNotIn('RC_OPENER', env)
        self.assertNotIn('CODEX_THREAD_ID', env)
        for key in ('RC_OWNER_BACKEND', 'RC_LINK_STATE', 'RC_LINK_BIN', 'PATH'):
            setting = 'shell_environment_policy.set.' + key + '=' + json.dumps(env[key])
            self.assertIn(setting, args[0])
        self.assertTrue(rc.process_identity(' '.join(args[0]))['server'])

    def wrapper_run(self, parent_backend, child_backend):
        native = str(uuid.uuid4())
        parent_sid = ('fixture:' if parent_backend == 'claude' else
                      'agy:' if parent_backend == 'antigravity' else '') + native
        if parent_backend == 'opencode':
            parent_sid = 'ses_' + uuid.uuid4().hex
        environment = rc.tracking_environment({'PATH': '/fixture/bin'}, parent_backend, parent_sid,
                                               self.state, 'fixture')
        if parent_backend != 'opencode':
            environment[rc.CLI_OPENER_VARIABLES[parent_backend]] = native
        environment['CLAUDE_CONFIG_DIR'] = str(self.state / 'claude')
        child = 'ses_' + uuid.uuid4().hex if child_backend == 'opencode' else str(uuid.uuid4())
        name = 'agy' if child_backend == 'antigravity' else child_backend
        args = {'claude': ['-p', '--session-id', child],
                'opencode': ['run'], 'agy': ['-p'], 'codex': ['exec']}[name]
        event = {'claude': {'session_id': child}, 'opencode': {'sessionID': child},
                 'antigravity': {'conversation_id': child},
                 'codex': {'type': 'thread.started', 'thread_id': child}}[child_backend]
        args += ['--json'] if name == 'codex' else ['--output-format', 'json'] if name != 'opencode' else ['--format', 'json']
        events = [event]
        if name == 'codex':
            events.append({'type': 'item.completed', 'item': {'type': 'agent_message', 'text': 'Fixture result'}})
        wire = b''.join((json.dumps(row) + '\n').encode() for row in events)
        process = mock.Mock(pid=222, stdout=io.BytesIO(wire))
        process.poll.return_value = 0
        process.wait.return_value = 0
        capture = io.TextIOWrapper(io.BytesIO(), encoding='utf-8')
        try:
            with mock.patch.dict(rc.os.environ, environment, clear=True), \
                    mock.patch.object(rc.shutil, 'which', return_value='/fixture/bin/' + name), \
                    mock.patch.object(rc, 'process_started', return_value=10), \
                    mock.patch.object(rc.subprocess, 'Popen', return_value=process) as popen, \
                    mock.patch.object(rc.signal, 'signal'), mock.patch.object(rc.sys, 'stdout', capture):
                self.assertEqual(rc.track_cli(name, args), 0)
            capture.flush()
            output = capture.buffer.getvalue()
        finally:
            capture.close()
        account = environment.get('RC_CLAUDE_ACCOUNT') or rc.hashlib.sha256(
            str(self.state / 'claude').encode()).hexdigest()[:16]
        child_sid = (account + ':' if child_backend == 'claude' else
                     'agy:' if child_backend == 'antigravity' else '') + child
        child_key = child_backend + ':' + child_sid
        parent_key = parent_backend + ':' + parent_sid
        ledger = rc.SessionLinks(self.state)
        self.assertEqual(ledger.parent(child_key), parent_key)
        self.assertEqual(output, wire)
        return child_key, parent_key

    def test_common_wrapper_captures_every_parent_child_pair(self):
        for parent in rc.CLI_OPENER_VARIABLES:
            for child in rc.CLI_OPENER_VARIABLES:
                with self.subTest(parent=parent, child=child):
                    self.wrapper_run(parent, child)

    def test_codex_wrapper_preserves_stdout_stderr_arguments_and_exit_status(self):
        binary = self.state / 'codex'
        native = str(uuid.uuid4())
        binary.write_text('#!' + sys.executable + '\n' + r'''
import json, os, sys
native = sys.argv[-1]
code = int(sys.argv[-2])
os.write(2, ('arguments: ' + repr(sys.argv[1:]) + '\n').encode())
if '--json' in sys.argv:
    events = [dict(type='thread.started', thread_id=native),
              dict(type='item.completed', item=dict(type='agent_message', text='Progress')),
              dict(type='item.completed', item=dict(type='agent_message', text='Final')),
              dict(type='error', message='fixture error'),
              dict(type='turn.failed', error=dict(message='fixture failure'))]
    os.write(1, b''.join((json.dumps(row) + '\n').encode() for row in events))
else:
    os.write(2, b'OpenAI Codex v0.177.3\n--------\nsession ')
    os.write(2, ('id: ' + native + '\n--------\n').encode())
    os.write(2, b'Working...\rTool progress\n')
    os.write(1, b'Final answer only\n\xff')
    if code:
        os.write(2, b'ERROR: fixture failure\n')
sys.exit(code)
''')
        binary.chmod(0o700)
        parent = 'claude:fixture:' + str(uuid.uuid4())
        environment = dict(PATH=str(self.state) + os.pathsep + os.defpath,
                           HOME=str(self.state), RC_LINK_STATE=str(self.state), RC_OPENER=parent)
        wrapper = [sys.executable, str(Path(rc.__file__).resolve()), '--track-cli', 'codex', '--']
        for json_output in (False, True):
            for code in (0, 1, 7):
                with self.subTest(json_output=json_output, exit_status=code):
                    args = ['exec'] + (['--json'] if json_output else []) + [str(code), native]
                    direct = subprocess.run([str(binary)] + args, env=environment,
                                            capture_output=True, timeout=10)
                    wrapped = subprocess.run(wrapper + args, env=environment,
                                             capture_output=True, timeout=10)
                    self.assertEqual((wrapped.stdout, wrapped.stderr, wrapped.returncode),
                                     (direct.stdout, direct.stderr, direct.returncode))
                    self.assertEqual(rc.SessionLinks(self.state).parent('codex:' + native), parent)

    def test_codex_0161_stdio_handshake_with_tracking_configuration(self):
        from test_codex_app_server_launch import FAKE_CODEX, _Stub
        binary = self.state / 'codex'
        binary.write_text(FAKE_CODEX.format(python=sys.executable))
        binary.chmod(0o700)
        adapter = _Stub(bridge=SimpleNamespace(state=self.state, closed=rc.threading.Event(),
                                               lock=rc.threading.RLock()))
        rpc = rc.CodexRPC(adapter, str(binary), {'PATH': '/usr/bin:/bin'})
        try:
            result = rpc.call('initialize', {'clientInfo': {'name': 'fixture', 'version': 'test'},
                                              'capabilities': {'experimentalApi': False}})
            self.assertEqual(result['userAgent'], 'fake/0.161.0')
        finally:
            rpc.close()

    def test_allowlisted_environment_cache_is_bounded_to_live_process_identities(self):
        cache = {}
        processes = {100: dict(ppid=1, started=1, backend='codex')}
        with mock.patch.object(rc, 'read_process_environment', return_value={'RC_OPENER': 'claude:parent'}) as read:
            for _ in range(5):
                self.assertEqual(rc.process_environments(processes, cache=cache)[100], {'RC_OPENER': 'claude:parent'})
            self.assertEqual(read.call_count, 1)
            processes[100]['started'] = 2
            rc.process_environments(processes, cache=cache)
            self.assertEqual(read.call_count, 2)
            processes[100]['backend'] = 'claude'
            rc.process_environments(processes, cache=cache)
            self.assertEqual(read.call_count, 3)
            rc.process_environments({}, cache=cache)
            self.assertFalse(cache)

    def test_codex_global_flags_do_not_hide_exec_or_resume_identity(self):
        native = str(uuid.uuid4())
        identity = rc.process_identity('codex -c key=value -m fixture exec resume ' + native)
        self.assertEqual(identity['nativeId'], native)
        self.assertTrue(identity['headless'])

    def test_codex_resume_options_and_double_dash_never_become_new_thread_evidence(self):
        native = str(uuid.uuid4())
        for command in ('codex exec --json resume ' + native, 'codex resume -m fixture ' + native,
                        'codex exec -m fixture resume ' + native):
            with self.subTest(command=command):
                identity = rc.process_identity(command)
                self.assertEqual(identity['nativeId'], native)
                self.assertTrue(identity['resumed'])
        identity = rc.process_identity('codex -- exec')
        self.assertFalse(identity['headless'])
        self.assertIsNone(identity['nativeId'])
