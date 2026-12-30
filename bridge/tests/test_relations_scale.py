"""117: a large relationship forest stays indexed and off the bridge lock."""
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
import datetime
import os
from pathlib import Path
import sqlite3
import statistics
import tempfile
import threading
import time
import unittest
from unittest import mock

from test_bridge import ROOT, rc
import test_auto_archive as archives
import test_session_links as trees


class SessionLinksScaleTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="scale-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.at = 1800000000
        self.links = rc.SessionLinks(self.root, lambda: self.at)
        self.closed = {}
        self.accounts = ["acct%d" % index for index in range(4)]
        rows, nodes = [], {}
        for account in self.accounts:
            for index in range(2000):
                parent = "claude:%s:root-%d" % (account, index // 5)
                child = "opencode:ses_%s_%d" % (account, index)
                rows.append((child, parent))
                nodes[parent] = nodes[child] = None
                self.closed[child] = True
        with self.links.connect() as db:
            db.executemany("INSERT INTO edges VALUES (?,?)", rows)
            db.executemany("INSERT INTO nodes VALUES (?,?,0)", nodes.items())
        self.roots = ["claude:%s:root-%d" % (account, index)
                      for account in self.accounts for index in range(0, 400, 10)]
        for key in self.roots:
            self.closed[key] = True

    def check(self, key):
        return self.links.check(key, lambda child, seen: self.closed.get(child))

    def _tracked(self, statements):
        connect = self.links.connect

        @contextmanager
        def tracked():
            with connect() as db:
                db.set_trace_callback(statements.append)
                yield db

        return tracked

    def test_check_reads_only_the_indexed_subtree(self):
        statements = []
        with mock.patch.object(self.links, "connect", side_effect=self._tracked(statements)):
            result = self.check("claude:acct0:root-0")
        self.assertFalse(result["blocked"])
        self.assertEqual(result["hasChildren"], True)
        # 8000 edges exist, but this root only names five of them.
        self.assertFalse(any(sql.strip() == "SELECT opened,opener FROM edges" for sql in statements))
        self.assertLess(len([sql for sql in statements if sql.lstrip().startswith("SELECT")]), 60)

    def test_no_change_native_merge_never_takes_the_write_lock(self):
        relations = [("claude:acct0:root-0", "claude:acct0:root-0:agent-a", "/tmp/a"),
                     ("claude:acct0:root-1", "claude:acct0:root-1:agent-b", "/tmp/b")]
        self.assertEqual(self.links.merge_native_children(relations), (2, set()))
        blocker = sqlite3.connect(str(self.links.database), timeout=0.2, isolation_level=None)
        try:
            blocker.execute("BEGIN IMMEDIATE")
            started = time.monotonic()
            with mock.patch.object(rc.time, "time", return_value=self.at):
                self.assertEqual(self.links.merge_native_children(relations), (0, set()))
            self.assertLess(time.monotonic() - started, 1.0)
        finally:
            blocker.rollback()
            blocker.close()
        self.assertEqual(len(self.links.parents(["claude:acct0:root-0:agent-a"])), 1)

    def test_protect_many_and_observe_many_use_one_transaction_each(self):
        statements = []
        with mock.patch.object(self.links, "connect", side_effect=self._tracked(statements)):
            self.links.protect_many([("opencode:ses_%d" % index, True, None) for index in range(500)])
            self.links.observe_many([("opencode:ses_%d" % index, True, None) for index in range(500)])
        self.assertEqual(sum(sql == "BEGIN IMMEDIATE" for sql in statements), 2)

    def test_repeated_check_and_observation_write_nothing(self):
        key = "claude:acct0:root-0"
        child = "opencode:ses_acct0_0"
        for closed in (True, False):
            with self.subTest(closed=closed):
                self.closed[child] = closed
                first = self.check(key)
                self.links.observe(child, closed)
                blocker = sqlite3.connect(str(self.links.database), timeout=0.2, isolation_level=None)
                try:
                    blocker.execute("BEGIN IMMEDIATE")  # Any write below would wait ten seconds.
                    started = time.monotonic()
                    self.assertEqual(self.check(key), first)
                    self.links.observe(child, closed)
                    self.links.observe_many([(child, closed, None)])
                    self.assertLess(time.monotonic() - started, 1.0)
                finally:
                    blocker.rollback()
                    blocker.close()

    def test_changed_observations_still_restart_the_quiet_window(self):
        key, child = "claude:acct0:root-0", "opencode:ses_acct0_0"
        self.assertEqual(self.check(key)["readyAt"], self.at + 300)
        self.at += 1000
        self.links.observe(child, False)
        self.closed[child] = False
        self.assertTrue(self.check(key)["blocked"])
        self.at += 1000
        self.closed[child] = True
        self.links.observe(child, True)
        result = self.check(key)
        self.assertFalse(result["blocked"])
        self.assertEqual(result["readyAt"], self.at + 300)
        # A batch that ends closed is applied in order even when it starts unchanged.
        self.links.observe_many([(child, True, None), (child, False, None)])
        with self.links.connect() as db:
            self.assertEqual(db.execute("SELECT closed_at FROM nodes WHERE id=?", (child,)).fetchone(), (None,))
            self.assertEqual(db.execute("SELECT at FROM releases WHERE id=?", (key,)).fetchone(), (None,))

    def test_kept_connection_preserves_the_wal_and_the_import_cache(self):
        wal = Path(str(self.links.database) + "-wal")
        self.links.keep_open()
        self.addCleanup(self.links.close)
        self.links.observe("opencode:ses_new", True)
        self.assertTrue(wal.exists())
        inode, touched = wal.stat().st_ino, self.links.directory.stat().st_mtime_ns
        for index in range(20):
            self.links.observe("opencode:ses_new", bool(index % 2))
        self.assertEqual(wal.stat().st_ino, inode)
        self.assertEqual(self.links.directory.stat().st_mtime_ns, touched)
        # Another process still reads and writes the same ledger.
        other = rc.SessionLinks(self.root, lambda: self.at)
        other.add("opencode:ses_new", "opencode:ses_child")
        self.assertEqual(self.links.parent("opencode:ses_child"), "opencode:ses_new")
        self.links.close()
        self.assertFalse(wal.exists())

    def test_eight_concurrent_checks_have_p95_under_one_second(self):
        durations, errors = [], []

        def worker(worker_index):
            for turn in range(6):
                key = self.roots[(worker_index * 6 + turn) % len(self.roots)]
                started = time.monotonic()
                try:
                    self.check(key)
                except Exception as error:  # noqa: BLE001 - reported below
                    errors.append(error)
                durations.append(time.monotonic() - started)

        threads = [threading.Thread(target=worker, args=(index,)) for index in range(8)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertFalse(errors)
        p95 = sorted(durations)[int(len(durations) * .95)]
        print("session-links/check p95=%.3fs n=%d" % (p95, len(durations)))
        self.assertLess(p95, 1.0, durations)


class RouteScaleTest(unittest.TestCase):
    setUp = archives.AutoArchiveTest.setUp
    open = archives.AutoArchiveTest.open
    transcript = archives.AutoArchiveTest.transcript
    value = archives.AutoArchiveTest.value
    flag = archives.AutoArchiveTest.flag
    scan = archives.AutoArchiveTest.scan
    request = trees.BridgeTreeTest.request

    def warm(self):
        transcripts = []
        for index in range(420):
            sid, path = self.transcript(age=index % 600, prime=False)
            transcripts.append((sid, path))
        rows = []
        for account in ("acct0", "acct1", "acct2", "acct3"):
            for index in range(2000):
                rows.append(("opencode:ses_%s_%d" % (account, index),
                             "claude:%s:root-%d" % (account, index // 5)))
        with self.bridge.session_links.connect() as db:
            db.executemany("INSERT INTO edges VALUES (?,?)", rows)
        self.bridge.refresh_snapshot(force=True)
        return transcripts

    def test_concurrent_route_latency_for_relation_heavy_state(self):
        with mock.patch.object(rc.BridgeHTTPServer, "request_queue_size", 64):
            self.server = rc.BridgeHTTPServer(0, self.bridge)
        thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        thread.start()
        self.addCleanup(thread.join, 5)
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        transcripts = self.warm()
        sid = transcripts[0][0]
        root = {"backend": "opencode", "id": "ses_acct0_0"}
        jobs = [
            ("POST", "/session-links/check", {"session": root}),
            ("POST", "/session-links/protect", {"protections": [
                {"session": {"backend": "opencode", "id": "ses_acct1_1"}, "pinned": True}]}),
            ("GET", "/sessions/" + sid, None),
        ]
        # Warm the HTTP server and all caches before measuring.
        for method, path, body in jobs:
            self.assertEqual(self.request(method, path, body)[0], 200)
        durations, failures = [], []

        def worker(worker_index):
            for turn in range(4):
                method, path, body = jobs[(worker_index + turn) % len(jobs)]
                started = time.monotonic()
                try:
                    status, result = self.request(method, path, body)
                except Exception as error:  # noqa: BLE001 - reported below
                    failures.append((method, path, repr(error)))
                    continue
                durations.append(time.monotonic() - started)
                if status != 200:
                    failures.append((method, path, status, result))

        threads = [threading.Thread(target=worker, args=(index,)) for index in range(8)]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        self.assertFalse(failures, failures[:2])
        p95 = sorted(durations)[int(len(durations) * .95)]
        print("routes p95=%.3fs n=%d" % (p95, len(durations)))
        self.assertLess(p95, 1.0, durations)


class RevalidationTest(unittest.TestCase):
    setUp = archives.AutoArchiveTest.setUp
    open = archives.AutoArchiveTest.open
    transcript = archives.AutoArchiveTest.transcript
    value = archives.AutoArchiveTest.value
    flag = archives.AutoArchiveTest.flag
    scan = archives.AutoArchiveTest.scan

    def test_completion_rechecks_new_runtime_started_during_relation_scan(self):
        sid, _ = self.transcript(age=0)

        def inject(session):
            with self.bridge.lock:
                self.bridge.runtimes[sid] = mock.Mock(status="busy", backend="claude", sid=sid)
            return False

        with mock.patch.object(self.bridge, "relation_hold", side_effect=inject):
            with self.assertRaises(rc.ApiError):
                self.bridge.complete_session(sid)
        self.assertFalse(self.flag(sid).get("archived", False))
        self.assertIn(sid, self.bridge.runtimes)

    def test_completion_rechecks_same_runtime_starting_a_new_turn(self):
        sid, _ = self.transcript(age=0)
        runtime = mock.Mock(status="idle", stopping=False, process=None, successful_completion=True,
                            backend="claude", sid=sid, last_used=time.monotonic())
        runtime.turn_done.is_set.return_value = True
        self.bridge.runtimes[sid] = runtime

        def inject(session):
            runtime.successful_completion = False
            return False

        with mock.patch.object(self.bridge, "relation_hold", side_effect=inject):
            with self.assertRaises(rc.ApiError):
                self.bridge.complete_session(sid)
        runtime.stop.assert_not_called()
        self.assertFalse(self.flag(sid).get("archived", False))

    def test_completion_preserves_manual_archive_created_during_relation_scan(self):
        sid, _ = self.transcript(age=0)

        def inject(session):
            self.bridge.set_archive(sid, True, self.clock, manual=True)
            return False

        with mock.patch.object(self.bridge, "relation_hold", side_effect=inject):
            result = self.bridge.complete_session(sid)
        self.assertTrue(result["archived"])
        self.assertEqual(self.flag(sid)["archivedBy"], "manual")

    def test_auto_archive_rechecks_a_view_taken_during_relation_scan(self):
        sid, _ = self.transcript(age=600)

        def inject(session):
            self.bridge.view_session(sid)
            return None

        with mock.patch.object(self.bridge, "relation_hold_detail", side_effect=inject):
            self.scan()
        self.assertFalse(self.flag(sid).get("archived", False))

    def test_auto_archive_rechecks_a_runtime_that_started_during_relation_scan(self):
        sid, _ = self.transcript(age=600)
        runtime = mock.Mock(status="busy", backend="claude", sid=sid)

        def inject(session):
            self.bridge.runtimes[sid] = runtime
            return None

        with mock.patch.object(self.bridge, "relation_hold_detail", side_effect=inject):
            self.scan()
        self.assertFalse(self.flag(sid).get("archived", False))

    def test_reap_rechecks_turn_done_after_relation_scan(self):
        sid, _ = self.transcript(age=0)
        runtime = mock.Mock(sid=sid, backend="claude", status="idle", stopping=False,
                            last_used=time.monotonic() - 3600, process=mock.Mock())
        runtime.process.poll.return_value = 0
        runtime.turn_done.is_set.return_value = True
        self.bridge.runtimes[sid] = runtime

        def inject(session):
            runtime.turn_done.is_set.return_value = False
            return False

        closed = mock.Mock()
        closed.is_set.return_value = False
        closed.wait.side_effect = [False, True]
        with mock.patch.object(self.bridge, "closed", closed), \
                mock.patch.object(self.bridge, "relation_protected", side_effect=inject), \
                mock.patch.object(self.bridge, "poll_completed_sessions"):
            self.bridge._reap()
        runtime.stop.assert_not_called()
        self.assertIn(sid, self.bridge.runtimes)


class StaleNativeAgentTest(unittest.TestCase):
    setUp = archives.AutoArchiveTest.setUp
    open = archives.AutoArchiveTest.open
    transcript = archives.AutoArchiveTest.transcript
    value = archives.AutoArchiveTest.value

    def agent(self, transcript, name="agent-pending"):
        directory = transcript.parent / transcript.stem / "subagents"
        directory.mkdir(parents=True, exist_ok=True)
        path = directory / (name + ".jsonl")
        path.write_text('{"type":"user","message":{"content":[{"type":"tool_use","id":"pending"}]}}\n')
        return path

    def test_interrupted_native_subagent_closes_only_after_parent_is_gone_and_thirty_minutes(self):
        parent, transcript = self.transcript(age=1000)
        path = self.agent(transcript)
        parent_key = self.bridge.relation_key("claude", parent)
        child_key = parent_key + ":agent-pending"
        self.bridge.session_links.merge_native_children([(parent_key, child_key, str(path))])
        # No process scan yet: an empty registry proves nothing.
        self.assertFalse(self.bridge.relation_closed(child_key))
        old = datetime.datetime.now().timestamp() - 1860
        os.utime(path, (old, old))
        self.assertFalse(self.bridge.relation_closed(child_key))
        # A failed probe is also unknown, never evidence that the parent died.
        unavailable = rc.ProcessSnapshot()
        unavailable.available = False
        self.bridge.processes = unavailable
        self.assertFalse(self.bridge.relation_closed(child_key))
        # A successful scan with no parent process plus 30 quiet minutes closes it.
        self.bridge.processes = rc.ProcessSnapshot()
        self.assertTrue(self.bridge.relation_closed(child_key))
        # A live parent lease keeps the previous fail-closed behaviour.
        with self.bridge.session_links.connect() as db:
            db.execute("INSERT OR REPLACE INTO leases VALUES (?,?,?)", (parent_key, os.getpid(), 100))
        with mock.patch.object(rc, "process_started", return_value=100):
            self.assertFalse(self.bridge.relation_closed(child_key))
        with self.bridge.session_links.connect() as db:
            db.execute("DELETE FROM leases WHERE id=?", (parent_key,))
        # A live registry entry is equally decisive.
        self.bridge.process_live[parent] = {"liveKind": "headless"}
        self.assertFalse(self.bridge.relation_closed(child_key))
        del self.bridge.process_live[parent]
        self.assertTrue(self.bridge.relation_closed(child_key))
        # A recently written interrupted child is still unknown/open.
        os.utime(path, None)
        self.assertFalse(self.bridge.relation_closed(child_key))


if __name__ == "__main__":
    unittest.main()
