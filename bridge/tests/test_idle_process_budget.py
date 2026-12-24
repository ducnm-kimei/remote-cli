"""169: relation traversal must not rediscover host processes per session."""
import concurrent.futures
import itertools
import threading
import time
from types import SimpleNamespace
import unittest
from unittest import mock

from test_bridge import rc
import test_superseded as superseded


class ProcessCacheTest(unittest.TestCase):
    def setUp(self):
        for name, value in (("_process_snapshot_cache", None), ("_process_snapshot_at", 0),
                            ("_process_files_cache", {})):
            patch = mock.patch.object(rc, name, value)
            patch.start()
            self.addCleanup(patch.stop)

    def test_snapshot_ttl_and_concurrent_callers(self):
        with mock.patch.object(rc.time, "monotonic", return_value=100) as clock, \
                mock.patch.object(rc, "_read_process_snapshot", side_effect=[{1: {}}, {2: {}}]) as read:
            with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
                rows = list(pool.map(lambda _: rc.process_snapshot(), range(32)))
            self.assertTrue(all(row == {1: {}} for row in rows))
            read.assert_called_once()
            clock.return_value = 104.9
            self.assertEqual(rc.process_snapshot(), {1: {}})
            clock.return_value = 105
            self.assertEqual(rc.process_snapshot(), {2: {}})
            self.assertEqual(read.call_count, 2)

    def test_only_cli_commands_are_shell_parsed(self):
        stamp = "Mon Dec  7 12:00:00 2026"
        output = "\n".join("%d 1 %s /usr/bin/worker arbitrary 'broken" % (pid, stamp)
                           for pid in range(1, 501))
        output += "\n501 1 " + stamp + " /usr/local/bin/node /bin/claude --version"
        with mock.patch.object(rc.subprocess, "run", return_value=mock.Mock(returncode=0, stdout=output)), \
                mock.patch.object(rc.shlex, "shlex", wraps=rc.shlex.shlex) as lexer:
            rows = rc.process_snapshot()
        self.assertEqual(len(rows), 501)
        # Both shlex.split and leading_words build this lexer. Only the CLI row
        # may be lexed (identity and resume flags), never the 500 others.
        self.assertEqual([call.args[0] for call in lexer.call_args_list],
                         ["/usr/local/bin/node /bin/claude --version"] * 2)
        self.assertEqual(rows[501]["backend"], "claude")

    def test_open_files_cache_is_separated_by_birth_time_and_access_mode(self):
        rc._process_snapshot_cache = {123: {"started": 100}}
        with mock.patch.object(rc, "_read_process_open_files", return_value=["fixture"]) as read, \
                mock.patch.object(rc.time, "monotonic", return_value=10) as clock:
            self.assertEqual(rc.process_open_files(123), ["fixture"])
            rc.process_open_files(123)
            read.assert_called_once_with(123, False)
            rc.process_open_files(123, writable=True)
            rc._process_snapshot_cache = {123: {"started": 101}}
            rc.process_open_files(123)
            self.assertEqual(read.call_count, 3)
            clock.return_value = 15
            rc.process_open_files(123)
            self.assertEqual(read.call_count, 4)

    def test_cwd_cache_preserves_timeout_budget_and_pid_birth_time(self):
        rc._process_snapshot_cache = {123: {"started": 100}}
        with mock.patch.object(rc.subprocess, "run", return_value=mock.Mock(
                returncode=0, stdout="n/fixture\n")) as run, \
                mock.patch.object(rc.time, "monotonic", return_value=10) as clock, \
                mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("per-node ps")):
            self.assertEqual(rc.process_cwd(123, timeout=.25), "/fixture")
            self.assertEqual(run.call_args.kwargs["timeout"], .25)
            self.assertEqual(rc.process_cwd(123), "/fixture")
            run.assert_called_once()
            rc._process_snapshot_cache = {123: {"started": 101}}
            rc.process_cwd(123)
            self.assertEqual(run.call_args.kwargs["timeout"], 1)
            clock.return_value = 15
            rc.process_cwd(123, timeout=.1)
            self.assertEqual(run.call_count, 3)
            self.assertEqual(run.call_args.kwargs["timeout"], .1)

    def test_cwd_unknown_identity_is_not_cached_and_timeout_is_best_effort(self):
        with mock.patch.object(rc.subprocess, "run", side_effect=rc.subprocess.TimeoutExpired(
                "lsof", .1)) as run:
            self.assertIsNone(rc.process_cwd(123, timeout=.1))
            self.assertIsNone(rc.process_cwd(123, timeout=.1))
            self.assertEqual(run.call_count, 2)
            self.assertEqual(rc._process_files_cache, {})


class ReaperDiagnosticsTest(unittest.TestCase):
    def test_slow_round_logs_step_names_once_without_session_data(self):
        bridge = SimpleNamespace(
            idle_seconds=600, closed=mock.Mock(), _remember_watchdog_children=mock.Mock(),
            _stop_stuck_turns=mock.Mock(), runtimes={}, last_completion_poll=0,
            poll_completed_sessions=mock.Mock(), sweep_automation=mock.Mock(),
            close_stale_runtimes=mock.Mock(),
            lock=threading.RLock(), pending={},
            codex=SimpleNamespace(attached={}, archive_inactive=mock.Mock()), log=mock.Mock())
        bridge.closed.wait.side_effect = [False, True]
        with mock.patch.object(rc.time, "monotonic", side_effect=itertools.count(100, .2)):
            rc.Bridge._reap(bridge)
        bridge.log.info.assert_called_once()
        args = bridge.log.info.call_args[0]
        self.assertIn("bridge.reap duration_ms=", args[0])
        for step in ("watchdog_ms", "completion_ms", "automation_ms", "runtimes_ms",
                     "relations_ms", "stop_ms", "codex_archive_ms"):
            self.assertIn(step + "=", args[2])


class RelationBudgetTest(unittest.TestCase):
    def setUp(self):
        for patch in (mock.patch.object(rc.OpenCodePermissions, "run", lambda worker: worker.bridge.closed.wait()),
                      mock.patch.object(rc.Bridge, "_scan_tick", lambda bridge: bridge.closed.wait())):
            patch.start()
            self.addCleanup(patch.stop)
        superseded.SupersededTest.setUp(self)

    seed = superseded.SupersededTest.seed

    def test_relation_closed_never_inspects_or_snapshots(self):
        sid, _ = self.seed(archived=True)
        with mock.patch.object(self.bridge, "inspect_session", side_effect=AssertionError("inspect")), \
                mock.patch.object(self.bridge, "session", side_effect=AssertionError("full session")), \
                mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("ps")), \
                mock.patch.object(rc, "process_open_files", side_effect=AssertionError("lsof")):
            self.assertTrue(self.bridge.relation_closed("claude:" + sid))

    def test_supersede_500_rows_reuses_metadata_and_avoids_probes_under_lock(self):
        moment = time.time()
        for index in range(500):
            self.seed(started=moment - 600 + index, updated=moment - 90)
        calls = []
        connect = self.bridge.session_links.connect

        def checked_connect():
            self.assertFalse(self.bridge.lock._is_owned())
            calls.append(1)
            return connect()

        with mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("ps")) as ps, \
                mock.patch.object(rc, "process_open_files", side_effect=AssertionError("lsof")), \
                mock.patch.object(self.bridge, "inspect_session", side_effect=AssertionError("inspect")), \
                mock.patch.object(self.bridge, "live_rcc_sessions", side_effect=AssertionError("socket")), \
                mock.patch.object(self.bridge.session_links, "connect", side_effect=checked_connect):
            self.bridge.supersede_sessions()
            self.assertLessEqual(ps.call_count, 1)
        self.assertTrue(calls)
        # The generation cache is reused even if flags changed in the first pass.
        with mock.patch.object(rc.json, "loads", side_effect=AssertionError("unchanged JSON")):
            self.assertEqual(len(self.bridge._supersede_stored_sessions()), 500)

    def test_idle_supersede_waits_sixty_seconds(self):
        watcher = self.bridge.live_watcher
        watcher.supersede_at = time.monotonic() - 30
        with mock.patch.object(self.bridge, "supersede_sessions") as supersede:
            watcher._supersede()
            supersede.assert_not_called()
            watcher._supersede(changed=True)
            supersede.assert_called_once()


if __name__ == "__main__":
    unittest.main()
