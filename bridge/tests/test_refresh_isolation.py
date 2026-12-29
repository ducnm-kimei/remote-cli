"""The session scan never runs or waits for Antigravity CLI probes.

All probes (interactive login TUI, `conversations list`, ACP `session/list`) run
in one coalesced adapter thread. The HTTP request path serves the last cached
values, so a wedged `agy` cannot delay /sessions or /info.
"""
from concurrent.futures import ThreadPoolExecutor
import base64
import http.client
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

import test_bridge as helpers

rc, ROOT, wait_for = helpers.rc, helpers.ROOT, helpers.wait_for

AGY_KEYS = ("GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GENAI_USE_VERTEXAI", "AGY_ADC_AUTH",
            "GOOGLE_APPLICATION_CREDENTIALS")


class RefreshIsolationTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ri-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        helpers.isolate_bridge_home(self, self.work)
        self.state = self.work / "s"
        agy = self.work / "agy"
        agy.write_text((ROOT / "bridge/tests/fake_agy.py").read_text().replace(
            "#!/usr/bin/env python3", "#!" + sys.executable, 1))
        agy.chmod(0o700)
        self.agy = agy
        self.env = dict(os.environ, HOME=str(self.work), RC_FAKE_AGY_ROOT=str(self.work),
                        RC_FAKE_AGY_FIXTURES=str(ROOT / "bridge/tests/fixtures"))
        for key in AGY_KEYS:
            self.env.pop(key, None)
        self.bridge = rc.Bridge("fixture", state=self.state, projects=self.work / "projects",
                                binary=False, agy_binary=str(agy), agy_env=self.env,
                                heartbeat_seconds=0.05)
        self.addCleanup(self.bridge.close)

    def expire_probes(self):
        self.bridge.agy.auth_at = None
        self.bridge.agy.native_at = None
        self.bridge.agy.status_at = None

    def test_refresh_snapshot_returns_immediately_with_a_wedged_login_probe(self):
        (self.work / "agy-login-slow").touch()
        for _ in range(3):
            self.expire_probes()
            started = time.monotonic()
            self.bridge.refresh_snapshot(force=True)
            elapsed = time.monotonic() - started
            self.assertLess(elapsed, 1, "refresh_snapshot waited for agy: %.3fs" % elapsed)
            # Let the background probe finish so the next round starts a fresh one.
            wait_for(lambda: not self.bridge.agy.refresh_lock.locked(), timeout=15,
                     description="background agy probe to finish")
        self.assertTrue(self.bridge.scan_at is not None)

    def test_concurrent_sessions_requests_do_not_queue_behind_agy_refresh(self):
        (self.work / "agy-login-slow").touch()
        self.bridge.refresh_snapshot(force=True)
        self.expire_probes()
        self.bridge.agy.refresh_async()
        server = rc.BridgeHTTPServer(0, self.bridge)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        headers = {"Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode()}
        try:
            def fetch(_):
                connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=10)
                try:
                    started = time.monotonic()
                    connection.request("GET", "/sessions?refresh=1&backend=antigravity", headers=headers)
                    response = connection.getresponse()
                    response.read()
                    self.assertEqual(response.status, 200)
                    return time.monotonic() - started
                finally:
                    connection.close()

            with ThreadPoolExecutor(max_workers=2) as pool:
                elapsed = list(pool.map(fetch, range(2)))
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=3)
        self.assertTrue(all(value < 1 for value in elapsed), elapsed)

    def test_inconclusive_login_backs_off_for_ten_minutes_and_known_for_thirty_seconds(self):
        closed = threading.Event()
        credentials = mock.Mock()
        credentials.environment.return_value = {}
        credentials.signature.return_value = ("fixture",)
        credentials.status.return_value = {"loggedIn": None}
        bridge = mock.Mock(credentials=credentials, closed=closed, state=self.work, agy_accounts=None)
        adapter = rc.AntigravityAdapter(bridge, "fixture-agy", {})
        clock = [100.0]

        with mock.patch.object(rc.time, "monotonic", side_effect=lambda: clock[0]):
            self.assertIsNone(adapter.login_status())
            self.assertEqual(credentials.status.call_count, 1)
            clock[0] += 599
            self.assertIsNone(adapter.login_status())
            self.assertEqual(credentials.status.call_count, 1, "None result retried too early")
            clock[0] += 2
            self.assertIsNone(adapter.login_status())
            self.assertEqual(credentials.status.call_count, 2)

            clock[0] += 601
            credentials.status.return_value = {"loggedIn": True}
            self.assertIs(adapter.login_status(), True)
            self.assertEqual(credentials.status.call_count, 3)
            clock[0] += 29
            self.assertIs(adapter.login_status(), True)
            self.assertEqual(credentials.status.call_count, 3, "True result retried before 30s")
            clock[0] += 2
            self.assertIs(adapter.login_status(), True)
            self.assertEqual(credentials.status.call_count, 4)

    def test_native_probe_is_cached_for_thirty_seconds_and_skipped_when_logged_out(self):
        with mock.patch.object(rc, "AgyACP") as client:
            client.return_value.initialize.return_value = {
                "agentCapabilities": {"sessionCapabilities": {"list": True}}}
            client.return_value.call.return_value = {"sessions": [{"sessionId": "s", "cwd": str(self.work)}]}
            bridge = mock.Mock(credentials=mock.Mock(), closed=threading.Event(), state=self.work, agy_accounts=None)
            adapter = rc.AntigravityAdapter(bridge, "fixture-agy", {})
            adapter.acp, adapter.binary = True, "fixture-agy"
            clock = [100.0]
            with mock.patch.object(rc.time, "monotonic", side_effect=lambda: clock[0]), \
                    mock.patch.object(adapter, "profile"), \
                    mock.patch.object(adapter, "login_status", return_value=True):
                adapter.list_native()
                self.assertEqual(client.call_count, 1)
                clock[0] += 5
                adapter.list_native()
                self.assertEqual(client.call_count, 1, "ACP reopened inside the 30s cache")
                clock[0] += 26
                adapter.list_native()
                self.assertEqual(client.call_count, 2)
            with mock.patch.object(adapter, "profile"), \
                    mock.patch.object(adapter, "login_status", return_value=False):
                adapter.native_at = None
                adapter.list_native()
            self.assertEqual(client.call_count, 2, "ACP opened while logged out")

    def test_silent_pty_exits_within_three_seconds(self):
        silent = self.work / "silent-agy"
        silent.write_text("#!" + sys.executable + "\nimport sys, time\n"
                          "if len(sys.argv) > 1:\n"
                          " print('unknown command: login', file=sys.stderr)\n"
                          " sys.exit(2)\n"
                          "time.sleep(60)\n")
        silent.chmod(0o700)
        started = time.monotonic()
        # Measure the PTY silence budget, not a separate native-status process.
        with mock.patch.object(rc.subprocess, "run", return_value=subprocess.CompletedProcess(
                [], 2, "", "unknown command: login")):
            self.assertIsNone(rc.agy_login_status(str(silent), {"HOME": str(self.work), "PATH": os.environ["PATH"]}))
        elapsed = time.monotonic() - started
        self.assertLessEqual(elapsed, 3.5, "silent PTY probe took %.3fs" % elapsed)

    def test_every_login_outcome_reaps_the_process_group(self):
        pidfile = self.work / "child.pid"
        script = self.work / "forking-agy"
        script.write_text(
            "#!" + sys.executable + "\n"
            "import os, signal, subprocess, sys, time\n"
            "if len(sys.argv) > 1:\n"
            " print('unknown command: login', file=sys.stderr)\n"
            " sys.exit(2)\n"
            "child = subprocess.Popen([sys.executable, '-c',\n"
            "    'import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)'])\n"
            "open(os.environ['CHILD_PID_FILE'], 'w').write(str(child.pid))\n"
            "sys.stdout.write(os.environ.get('BANNER', '') + '\\n')\n"
            "sys.stdout.flush()\n")
        script.chmod(0o700)
        base = {"HOME": str(self.work), "PATH": os.environ["PATH"], "CHILD_PID_FILE": str(pidfile)}
        for banner, expected in (("Signed in as fixture", True), ("Sign in to continue", False),
                                 ("Unknown renderer", None)):
            pidfile.unlink(missing_ok=True)
            self.assertIs(rc.agy_login_status(str(script), dict(base, BANNER=banner)), expected)
            self.assert_child_reaped(int(pidfile.read_text()))

        with mock.patch.object(rc.subprocess, "run", return_value=subprocess.CompletedProcess(
                [], 2, "", "unknown command: login")), \
                mock.patch.object(rc.subprocess, "Popen", side_effect=OSError("fixture launch failure")):
            self.assertIsNone(rc.agy_login_status(str(script), dict(base)))

    def assert_child_reaped(self, pid):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            time.sleep(0.05)
        try:
            os.kill(pid, signal.SIGKILL)
        except ProcessLookupError:
            return
        self.fail("agy helper process %d was left running" % pid)

    def test_slow_scan_logs_step_timings_without_private_data(self):
        monotonic, current, offset = rc.time.monotonic, threading.get_ident(), [0]

        def clock():
            return monotonic() + (offset[0] if threading.get_ident() == current else 0)

        def processes():
            offset[0] = 1.1
            return {}

        with mock.patch.object(rc.time, "monotonic", side_effect=clock), \
                mock.patch.object(rc, "process_snapshot", side_effect=processes):
            self.bridge.refresh_snapshot(force=True)
        lines = [line for line in (self.state / "bridge.log").read_text().splitlines()
                 if "sessions.refresh_snapshot" in line]
        self.assertEqual(len(lines), 1, lines)
        for field in ("procs_ms", "index_ms", "children_ms", "signals_ms", "attach_ms", "archive_ms"):
            self.assertRegex(lines[0], r"\b" + field + r"=\d+(?:\.\d+)?\b")
        for private in (str(self.work), str(self.state), "agy-login-slow"):
            self.assertNotIn(private, lines[0])


if __name__ == "__main__":
    unittest.main()
