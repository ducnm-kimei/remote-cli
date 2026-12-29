"""180 B: light reads never queue behind a background tick that holds Bridge.lock.

The first test prints its measurements so a report can quote before/after numbers.
"""
import io
import os
import re
import threading
import time
import unittest
from unittest import mock

import test_auto_archive as archives
from test_bridge import rc, wait_for
import test_session_links as trees


class LightReadLatencyTest(unittest.TestCase):
    setUp = archives.AutoArchiveTest.setUp
    open = archives.AutoArchiveTest.open
    transcript = archives.AutoArchiveTest.transcript
    value = archives.AutoArchiveTest.value
    request = trees.BridgeTreeTest.request

    def setUp(self):
        archives.AutoArchiveTest.setUp(self)
        environment = mock.patch.dict(os.environ, {"RC_OPENCODE_URL": "http://127.0.0.1:0"})
        environment.start()
        self.addCleanup(environment.stop)

    def logs(self):
        return (self.work / "state/bridge.log").read_text()

    def test_permissions_and_info_answer_while_a_tick_holds_the_lock(self):
        parent, _ = self.transcript(age=0)
        self.value(parent)
        # A published answer is what a busy tick makes /info fall back to.
        self.assertEqual(self.request("GET", "/info", {})[0], 200)
        self.assertNotIn("stale", self.request("GET", "/info?auth=false", {})[1])
        held = threading.Barrier(2)

        def tick():
            # reap / auto_archive / refresh_snapshot keep Bridge.lock for ~2 s on a
            # loaded server; the light routes must not queue behind that hold.
            with self.bridge.lock:
                held.wait(timeout=5)
                time.sleep(2)

        def measure(method, path, body):
            holder = threading.Thread(target=tick, daemon=True)
            holder.start()
            held.wait(timeout=5)
            try:
                started = time.monotonic()
                result = self.request(method, path, body)
                return result, (time.monotonic() - started) * 1000
            finally:
                holder.join(timeout=10)

        (status, permissions), permissions_ms = measure("GET", "/permissions", {})
        (info_status, info), info_ms = measure("GET", "/info?auth=false", {})
        print("\nMEASURE permissions_ms=%.0f info_ms=%.0f" % (permissions_ms, info_ms))
        self.assertEqual((status, permissions), (200, []))
        self.assertEqual(info_status, 200)
        self.assertLess(permissions_ms, 200, "GET /permissions waited for Bridge.lock")
        self.assertLess(info_ms, 500, "GET /info waited for Bridge.lock")
        self.assertIs(info.get("stale"), True)

    def test_pending_cards_stay_visible_without_the_lock(self):
        parent, _ = self.transcript(age=0)
        request = {"id": "req-visible", "backend": "claude", "sessionId": parent, "tool": "Bash",
                   "input": {"command": "ls"}, "createdAt": rc.now()}
        with self.bridge.lock:
            self.bridge.explain_permission(request)
            self.bridge.pending[request["id"]] = {"request": request, "ready": threading.Event(),
                                                   "rule": (parent, "Bash", rc.encode({"command": "ls"}))}
            # Every mutation republishes the snapshot; the reader below takes no lock.
            self.assertEqual(self.bridge.pending.snapshot[0]["request"], request)
            self.assertEqual(self.bridge.permissions(), [request])
            self.assertIn("automationReason", self.bridge.permissions()[0])
            self.bridge.pending.pop(request["id"])
        self.assertEqual(self.bridge.permissions(), [])

    def test_concurrent_replies_for_one_request_resolve_once(self):
        parent, _ = self.transcript(age=0)
        request = {"id": "req-once", "backend": "claude", "sessionId": parent, "tool": "Bash",
                   "input": {"command": "ls"}, "createdAt": rc.now()}
        self.bridge.pending[request["id"]] = {"request": request, "ready": threading.Event(),
                                              "rule": (parent, "Bash", rc.encode({"command": "ls"}))}
        resolved = []
        channel = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, channel)
        start = threading.Barrier(3)
        results = []

        def reply(decision):
            start.wait(timeout=5)
            try:
                self.bridge.reply(request["id"], {"decision": decision})
                results.append("ok")
            except rc.ApiError as error:
                results.append(error.status)

        threads = [threading.Thread(target=reply, args=(decision,), daemon=True)
                   for decision in ("once", "reject")]
        for thread in threads:
            thread.start()
        start.wait(timeout=5)
        for thread in threads:
            thread.join(timeout=10)
        while True:
            try:
                event = channel.get_nowait()
            except Exception:
                break
            if event["type"] == "permission.resolved":
                resolved.append(event["data"]["id"])
        self.assertEqual(sorted(map(str, results)), ["404", "ok"])
        self.assertEqual(resolved, [request["id"]])
        self.assertEqual(self.bridge.permissions(), [])

    def test_completion_poll_logs_its_lock_hold(self):
        parent, _ = self.transcript(age=0)
        with self.bridge.lock:
            self.bridge.completion_watch[parent] = None
        original = self.bridge.session

        def slow_session(sid, *args, **kwargs):
            time.sleep(0.25)  # One transcript read that happens under the lock.
            return original(sid, *args, **kwargs)

        with mock.patch.object(self.bridge, "session", side_effect=slow_session):
            self.bridge.poll_completed_sessions(rc.LockMeter(self.bridge.lock))
        wait_for(lambda: "sessions.completion_poll " in self.logs(), description="completion poll metric")
        line = next(row for row in self.logs().splitlines() if "sessions.completion_poll " in row)
        self.assertRegex(line, r"sessions\.completion_poll duration_ms=\d+\.\d+ lock_held_ms=\d+\.\d+ "
                              r"lock_max_ms=\d+\.\d+ sessions=1")
        self.assertGreaterEqual(float(re.search(r"lock_held_ms=([\d.]+)", line)[1]), 200)
        self.assertNotIn(parent, line)

    def test_refresh_log_reports_lock_hold(self):
        monotonic, current, offset = rc.time.monotonic, threading.get_ident(), [0]

        def clock():
            return monotonic() + (offset[0] if threading.get_ident() == current else 0)

        def processes():
            offset[0] = 1.1
            return {}

        with mock.patch.object(rc.time, "monotonic", side_effect=clock), \
                mock.patch.object(rc, "process_snapshot", side_effect=processes):
            self.bridge.refresh_snapshot(force=True)
        line = next(row for row in reversed(self.logs().splitlines()) if "sessions.refresh_snapshot " in row)
        self.assertRegex(line, r"sessions\.refresh_snapshot duration_ms=\d+\.\d+ lock_held_ms=\d+\.\d+ "
                              r"lock_max_ms=\d+\.\d+ new_relations=\d+ ")

    def test_opencode_auto_approval_keeps_the_lock_free_during_its_post(self):
        # sweep_automation runs inside the reap tick. Its bounded POST to OpenCode
        # (timeout 2 s) used to run under Bridge.lock; a slow CLI then stalled every
        # reader for up to two seconds.
        key = self.bridge.automation_key("opencode", "ses_lock")
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("INSERT OR REPLACE INTO session_automation VALUES (?,?,?)", (key, 1, 1))
        entered, release = threading.Event(), threading.Event()

        def upstream(request, timeout):
            entered.set()
            release.wait(5)
            return io.BytesIO(b"{}")

        row = {"id": "req_lock", "sessionID": "ses_lock", "permission": "read", "metadata": {}}
        results = []
        with mock.patch.object(rc, "urlopen", side_effect=upstream):
            worker = threading.Thread(target=lambda: results.append(
                self.bridge.process_opencode_permission(row, "/project")), daemon=True)
            worker.start()
            self.assertTrue(entered.wait(5))
            free = self.bridge.lock.acquire(timeout=0.2)
            if free:
                self.bridge.lock.release()
            release.set()
            worker.join(5)
        self.assertTrue(free, "Bridge.lock was held through the OpenCode POST")
        self.assertEqual(results, [{"decision": "once", "handled": True, "reason": None}])

    def test_meter_measures_only_the_outer_hold(self):
        meter = rc.LockMeter(self.bridge.lock)
        with meter.hold():
            with meter.hold():
                time.sleep(0.05)
        self.assertGreaterEqual(meter.max_held_ms, 45)
        self.assertEqual(meter.held_ms, meter.max_held_ms)  # nested hold not added again


if __name__ == "__main__":
    unittest.main()
