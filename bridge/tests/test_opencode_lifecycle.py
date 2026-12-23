"""Shutdown races use local fake transports/data, never an installed daemon."""
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import Mock, patch

import test_automation_server as automation

rc = automation.rc
ROOT = Path(__file__).resolve().parents[2]
CONNECTED = b'data: {"payload":{"type":"server.connected"}}\n\n'
ROW = {"id": "pending", "sessionID": "ses_test", "permission": "read", "metadata": {}}


class AuditedDatabase:
    """Fail before an unsafe native call; ordinary queries still use real SQLite."""
    def __init__(self, bridge):
        self.bridge, self.connection = bridge, bridge.db
        self.closed = False
        self.close_count = 0
        self.violations = []
        self.before_execute = lambda sql: None

    def execute(self, *args):
        if self.closed or self.bridge.closed.is_set() or not self.bridge.lock._is_owned():
            self.violations.append(args[0])
            raise AssertionError("SQL after close or without Bridge.lock")
        self.before_execute(args[0])
        return self.connection.execute(*args)

    def commit(self):
        if self.closed or self.bridge.closed.is_set() or not self.bridge.lock._is_owned():
            raise AssertionError("Commit after close or without Bridge.lock")
        return self.connection.commit()

    def close(self):
        self.close_count += 1
        self.closed = True
        self.connection.close()


class OpenCodeLifecycleTest(unittest.TestCase):
    make_bridge = automation.ServerAutomationTest.make_bridge

    def setUp(self):
        # Only the lifecycle under review is real. Other bridge services are
        # inert, so no CLI discovery, host files or unrelated workers are used.
        self.temp = tempfile.TemporaryDirectory(dir=Path(__file__).parent)
        self.addCleanup(self.temp.cleanup)
        environment = patch.dict(os.environ, {"XDG_DATA_HOME": str(Path(self.temp.name) / "data"),
                                              "RC_OPENCODE_URL": "http://127.0.0.1:1"})
        environment.start()
        self.addCleanup(environment.stop)
        self.path = Path(self.temp.name) / "state.sqlite3"
        self.bridge = self.make_bridge()
        bridge = self.bridge
        bridge.db = AuditedDatabase(bridge)
        bridge.helper_processes = set()
        bridge.handoff_lock = threading.Lock()
        bridge.resume_lock = threading.Lock()
        bridge.mutations_in_flight = 0
        bridge.upgrade_until = 0
        bridge.runtime_dir = Path(self.temp.name) / "runtime"
        bridge.notifier = None
        bridge.log.handlers = []
        for name in ("agy", "codex", "account_probes", "backend_probes", "codex_probes",
                     "mcp", "mcp_thread", "live_watcher", "scan_wake", "worker_wake",
                     "reaper", "scanner", "resume_timer", "terminal_queue"):
            setattr(bridge, name, Mock())
        self.errors = []
        self.worker = bridge.opencode_permissions = rc.OpenCodePermissions(bridge)
        self.worker.thread = threading.Thread(target=lambda: self.capture(self.worker.run), daemon=True)
        self.addCleanup(self.stop)

    def stop(self):
        self.bridge.close()
        if self.worker.thread.ident is not None:
            self.worker.thread.join(3)

    def capture(self, call):
        try:
            call()
        except BaseException as error:
            self.errors.append(error)

    def join(self, thread):
        thread.join(3)
        self.assertFalse(thread.is_alive(), "shutdown did not finish within its bound")

    def test_connected_discovery_inflight_close_then_release(self):
        self.barrier_shutdown("discovery")

    def test_connected_pending_query_inflight_close_then_release(self):
        self.barrier_shutdown("pending")

    def test_native_select_inflight_finishes_before_database_close(self):
        entered, release, closing = threading.Event(), threading.Event(), threading.Event()

        def query(sql):
            if sql == "SELECT session,directory FROM opencode_automation_context":
                entered.set()
                if not release.wait(5):
                    raise AssertionError("SQL barrier was not released")

        def close():
            closing.set()
            self.bridge.close()

        def upstream(request, timeout):
            result = io.BytesIO(CONNECTED if not isinstance(request, str) else b'[]')
            result.headers = {}
            return result

        self.bridge.db.before_execute = query
        with patch.object(rc, "urlopen", side_effect=upstream):
            self.worker.start()
            self.assertTrue(entered.wait(2))
            closer = threading.Thread(target=lambda: self.capture(close))
            closer.start()
            try:
                self.assertTrue(closing.wait(2))
                self.assertFalse(self.bridge.db.closed)
            finally:
                release.set()
                self.join(closer)
                self.join(self.worker.thread)
        self.assertEqual(self.errors, [])
        self.assertEqual(self.bridge.db.violations, [])

    def barrier_shutdown(self, stage):
        entered, release = threading.Event(), threading.Event()
        self.addCleanup(release.set)

        def upstream(request, timeout):
            if not isinstance(request, str):
                return io.BytesIO(CONNECTED)
            discovery = "/experimental/session" in request
            if (stage == "discovery") == discovery:
                entered.set()
                if not release.wait(5):
                    raise AssertionError("barrier was not released")
            response = io.BytesIO(json.dumps([] if discovery else [ROW]).encode())
            response.headers = {}
            return response

        with patch.object(rc, "urlopen", side_effect=upstream):
            self.worker.start()
            self.assertTrue(entered.wait(2), "server.connected did not enter native discovery/query")
            closer = threading.Thread(target=lambda: self.capture(self.bridge.close))
            closer.start()
            try:
                self.join(closer)
                self.assertTrue(self.bridge.db.closed)
            finally:
                release.set()
                self.join(self.worker.thread)
        self.assertEqual(self.errors, [])
        self.assertEqual(self.bridge.db.violations, [])

    def test_late_events_and_native_helpers_never_touch_closed_database(self):
        # Start/stop is not necessary for an app/reaper arrival after shutdown.
        self.bridge.closed.set()
        with self.bridge.lock:
            self.bridge.db.close()
        with patch.object(rc, "urlopen", side_effect=AssertionError("HTTP after shutdown")):
            self.worker.consume(io.BytesIO(CONNECTED + b'data: {"payload":{"type":"permission.asked",'
                b'"properties":{"id":"late","sessionID":"ses_test","permission":"read"}}}\n\n'))
            self.assertEqual(self.bridge.opencode_automation_directories(), set())
            self.assertEqual(self.bridge.sweep_opencode_automation(), 0)
            self.assertEqual(self.bridge.sweep_automation(), 0)
            self.assertFalse(self.bridge.process_opencode_permission(ROW)["handled"])
            self.bridge.remember_opencode_session({"id": "ses_test", "directory": str(self.temp.name)})
            self.assertEqual(self.bridge._opencode_session_record("ses_test"), {})
            self.assertFalse(any(self.bridge._automation_values("opencode:ses_test")[:2]))
        self.assertEqual(self.bridge.db.violations, [])

    def test_concurrent_close_is_idempotent_and_does_not_hold_bridge_lock_in_join(self):
        def join(timeout=None):
            acquired = []
            def acquire():
                with self.bridge.lock:
                    acquired.append(True)
            probe = threading.Thread(target=acquire)
            probe.start()
            self.join(probe)
            self.assertEqual(acquired, [True])
        with patch.object(self.worker, "close", side_effect=join):
            threads = [threading.Thread(target=lambda: self.capture(self.bridge.close)) for _ in range(4)]
            for thread in threads:
                thread.start()
            for thread in threads:
                self.join(thread)
        self.assertEqual(self.bridge.db.close_count, 1)
        self.assertEqual(self.errors, [])

    def test_close_cancels_blocked_sse_read(self):
        self.socket_shutdown("sse")

    def test_close_cancels_blocked_discovery_body(self):
        self.socket_shutdown("discovery")

    def test_response_headers_arriving_after_close_cannot_resume_worker(self):
        self.socket_shutdown("headers")

    def test_close_cancels_blocked_permission_post_without_holding_bridge_lock(self):
        self.socket_shutdown("post")

    def socket_shutdown(self, stage):
        entered, release = threading.Event(), threading.Event()
        row = ROW

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def do_GET(self):
                sse = self.path == "/global/event"
                if sse and stage == "headers":
                    entered.set()
                    release.wait(5)
                blocked = (sse and stage == "sse") or (not sse and stage == "discovery")
                body = CONNECTED if sse else b'[]'
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream" if sse else "application/json")
                if not sse:
                    self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                if blocked:
                    entered.set()
                    release.wait(5)
                else:
                    self.wfile.write(body)
                    self.wfile.flush()
                    if sse:
                        release.wait(5)

            def do_POST(self):
                self.rfile.read(int(self.headers.get("Content-Length", "0")))
                self.send_response(200)
                self.send_header("Content-Length", "2")
                self.end_headers()
                entered.set()
                release.wait(5)

        server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        server.daemon_threads = True
        serving = threading.Thread(target=lambda: server.serve_forever(poll_interval=0.01), daemon=True)
        serving.start()
        base = "http://127.0.0.1:" + str(server.server_port)
        runner = self.worker.thread
        results = []
        try:
            with patch.dict(os.environ, {"RC_OPENCODE_URL": base}):
                if stage == "post":
                    self.bridge.set_automation("ses_test", {"autoAccess": True})
                    runner = threading.Thread(target=lambda: self.capture(
                        lambda: results.append(self.bridge.process_opencode_permission(row))))
                    runner.start()
                else:
                    self.worker.start()
                self.assertTrue(entered.wait(2), "fake endpoint did not reach its blocking read")
                closer = threading.Thread(target=lambda: self.capture(self.bridge.close))
                closer.start()
                self.join(closer)
                self.assertTrue(self.bridge.db.closed)
                if stage == "headers":
                    release.set()
                self.join(runner)
                self.assertEqual(self.errors, [])
                self.assertEqual(self.bridge.db.violations, [])
                if stage == "post":
                    self.assertFalse(results[0]["handled"])
                    self.assertEqual(self.bridge.mutations_in_flight, 0)
        finally:
            release.set()
            self.join(runner)
            server.shutdown()
            server.server_close()
            self.join(serving)

    def test_native_reply_keeps_guarded_upgrade_busy_and_respects_lease(self):
        entered, release = threading.Event(), threading.Event()
        self.bridge.codex.recovery_status = "ready"
        # Set the flag without a sweep so this test controls all native traffic.
        with self.bridge.lock:
            self.bridge.db.execute("INSERT INTO session_automation VALUES ('opencode:ses_test',1,0)")
            self.bridge.db.commit()

        def upstream(request, timeout):
            entered.set()
            if not release.wait(5):
                raise AssertionError("POST barrier was not released")
            return io.BytesIO(b'{}')

        result = []
        with patch.object(rc, "urlopen", side_effect=upstream) as post:
            caller = threading.Thread(target=lambda: self.capture(
                lambda: result.append(self.bridge.process_opencode_permission(ROW))))
            caller.start()
            try:
                self.assertTrue(entered.wait(2))
                self.assertFalse(self.bridge.prepare_upgrade())
            finally:
                release.set()
                self.join(caller)
            self.assertTrue(result[0]["handled"])
            self.assertEqual(self.bridge.mutations_in_flight, 0)
            self.assertTrue(self.bridge.prepare_upgrade())
            self.assertFalse(self.bridge.process_opencode_permission(dict(ROW, id="during-upgrade"))["handled"])
            self.assertEqual(post.call_count, 1)
        self.assertEqual(self.errors, [])

    def test_bounded_shutdown_stress_subprocess(self):
        result = subprocess.run(
            [sys.executable, "-X", "faulthandler", str(Path(__file__).resolve()), "--stress-child"],
            cwd=str(ROOT), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=45,
        )
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        self.assertNotIn("Exception in thread", result.stderr)


class NativeDiscoveryHomeTest(unittest.TestCase):
    """Ambient HOME/XDG data is synthetic, distinct from each Bridge.home."""
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="native-home-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.home = self.work / "own-home"
        self.ambient = self.work / "ambient-home"
        self.data = self.work / "ambient-data"
        for path in (self.home, self.ambient, self.data):
            path.mkdir()
        self.seed(self.data, "ses_foreign", parent="ses_foreign_parent")
        self.seed(self.home / ".local/share", "ses_local")
        for context in (patch.dict(os.environ, {"HOME": str(self.ambient),
                         "XDG_DATA_HOME": str(self.data), "RC_OPENCODE_URL": "http://127.0.0.1:0"}),
                        patch.object(rc, "urlopen", side_effect=self.upstream),
                        patch.object(rc, "process_snapshot", return_value={})):
            context.start()
            self.addCleanup(context.stop)

    def seed(self, data, sid, parent=None):
        path = data / "opencode/storage/session/project" / (sid + ".json")
        path.parent.mkdir(parents=True, exist_ok=True)
        row = {"id": sid, "directory": str(self.work / sid)}
        if parent:
            row["parentID"] = parent
        path.write_text(json.dumps(row))

    @staticmethod
    def upstream(request, timeout):
        response = io.BytesIO(b'[]' if isinstance(request, str) else b'')
        response.headers = {}
        return response

    def open(self, home):
        bridge = rc.Bridge("fixture", state=self.work / "state", home=home, alias_output="",
                           binary=False, agy_binary=False, codex_binary=False, auto_archive_minutes=0)
        self.addCleanup(bridge.close)
        return bridge

    def test_explicit_home_discovery_does_not_import_ambient_xdg(self):
        bridge = self.open(self.home)
        bridge.sweep_opencode_automation()
        self.assertTrue(bridge._opencode_session_exists("ses_local"))
        self.assertFalse(bridge._opencode_session_exists("ses_foreign"))
        self.assertEqual([spec["root"] for spec in bridge.live_watcher._specs() if spec["kind"] == "opencode"],
                         [self.home / ".local/share/opencode/storage/session"])
        with bridge.lock:
            self.assertEqual(list(bridge.db.execute(
                "SELECT session FROM opencode_automation_context ORDER BY session")), [("ses_local",)])

    def test_default_home_keeps_xdg_and_captures_it_for_the_bridge_lifetime(self):
        bridge = self.open(None)
        expected = self.data / "opencode/storage"
        self.assertEqual(bridge._opencode_storage(), expected)
        with patch.dict(os.environ, {"XDG_DATA_HOME": str(self.work / "later-data")}):
            self.assertEqual(bridge._opencode_storage(), expected)
            self.assertEqual([spec["root"] for spec in bridge.live_watcher._specs() if spec["kind"] == "opencode"],
                             [expected / "session"])

    def test_unknown_404_policy_is_not_a_background_metadata_write(self):
        import test_hidden_sessions as hidden
        case = hidden.HiddenSessionTest("test_unknown_id_still_returns_404")
        original_request = case.request
        first = True

        def request(*args, **kwargs):
            nonlocal first
            if first:
                first = False
                # Inject the exact worker sweep between the DB snapshot and
                # first HTTP operation, using only synthetic ambient metadata.
                case.bridge.opencode_permissions.consume(io.BytesIO(CONNECTED))
            return original_request(*args, **kwargs)

        case.request = request
        result = unittest.TestResult()
        case.run(result)
        self.assertFalse(result.errors, "\n".join(trace for _, trace in result.errors))
        self.assertFalse(result.failures, "\n".join(trace for _, trace in result.failures))

    def test_subagent_ownership_is_not_polluted_by_ambient_opencode_edges(self):
        import test_multi_account as accounts
        case = accounts.MultiAccountTest(
            "test_native_subagent_scan_keeps_account_and_project_ownership_without_inference")
        original_open = case.open_bridge

        def open_bridge():
            original_open()
            case.bridge.opencode_permissions.consume(io.BytesIO(CONNECTED))

        case.open_bridge = open_bridge
        result = unittest.TestResult()
        case.run(result)
        self.assertFalse(result.errors, "\n".join(trace for _, trace in result.errors))
        self.assertFalse(result.failures, "\n".join(trace for _, trace in result.failures))


if __name__ == "__main__":
    if "--stress-child" in sys.argv:
        names = [name for name in unittest.defaultTestLoader.getTestCaseNames(OpenCodeLifecycleTest)
                 if name != "test_bounded_shutdown_stress_subprocess"]
        suite = unittest.TestSuite(OpenCodeLifecycleTest(name) for _ in range(8) for name in names)
        result = unittest.TextTestRunner(verbosity=1, failfast=True).run(suite)
        sys.exit(0 if result.wasSuccessful() else 1)
    unittest.main()
