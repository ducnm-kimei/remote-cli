"""Owned CLI abort/resend contract over HTTP and deterministic subprocesses."""
from concurrent.futures import ThreadPoolExecutor
import threading
import unittest
from unittest import mock

import test_bridge as helpers
import test_antigravity as agy_helpers

rc, wait_for = helpers.rc, helpers.wait_for


class AbortResumeCases:
    request = helpers.BridgeTest.request
    prompt = helpers.BridgeTest.prompt
    idle = helpers.BridgeTest.idle
    tearDown = helpers.BridgeTest.tearDown

    def lock_database(self):
        helpers.lock_database(self)

    def hold_completion(self):
        patch = mock.patch.object(self.bridge, "completion_protected", return_value=True)
        patch.start()
        self.addCleanup(patch.stop)

    def received(self, count):
        if self.backend == "claude":
            return helpers.wait_file(self.work / "prompts.count", lambda text: len(text.splitlines()) == count)
        return helpers.wait_rows(self.work / "agy-prompts.jsonl", count=count)

    def native(self, sid):
        if self.backend == "antigravity":
            return self.bridge.agy.conversation(sid)
        return self.bridge.session(sid)["nativeId"]

    def interrupt(self, sid):
        return self.request("POST", "/sessions/" + sid + "/interrupt")

    def test_repeated_abort_new_message_keeps_session_context_and_id(self):
        self.hold_completion()
        sid = self.create()
        for index in range(3):
            self.assertEqual(self.prompt(sid, "wait", "wait-%d" % index)[0], 202)
            self.received(2 * index + 1)
            native = wait_for(lambda: self.native(sid), description="bridge to record the conversation ID")
            before = self.bridge.session(sid)
            self.assertEqual(self.interrupt(sid)[0], 200)
            self.assertEqual(self.native(sid), native)
            stopped = self.bridge.session(sid)
            self.assertEqual((stopped["status"], stopped["state"]), ("idle", "stopped"))
            self.assertEqual(stopped["directory"], before["directory"])
            self.assertEqual(stopped.get("model"), before.get("model"))
            self.assertEqual(stopped.get("account"), before.get("account"))
            with self.bridge.lock:
                self.assertFalse(self.bridge.flag(sid).get("archived", False))
            with self.assertRaises(rc.ApiError):
                self.bridge.complete_session(sid)
            self.assertEqual(self.prompt(sid, "next", "next-%d" % index)[0], 202)
            self.idle(sid)
            self.assertTrue(self.prompt(sid, "next", "next-%d" % index)[1]["duplicate"])
            self.received(2 * index + 2)
            self.assertEqual(self.native(sid), native)
        messages = self.request("GET", "/sessions/" + sid + "/messages")[1]
        self.assertEqual(sum(message["role"] == "user" for message in messages), 6)

    def test_send_and_duplicate_interrupt_wait_for_actual_process_exit(self):
        self.hold_completion()
        sid = self.create()
        self.assertEqual(self.prompt(sid, "wait", "old")[0], 202)
        self.received(1)
        runtime = self.bridge.runtimes[sid]
        entered, release = threading.Event(), threading.Event()
        real_stop = runtime.stop

        def slow_stop(interrupt=False):
            entered.set()
            if not release.wait(20):
                raise OSError("fake stop deadline")
            real_stop(interrupt=interrupt)

        with mock.patch.object(runtime, "stop", side_effect=slow_stop) as stop, ThreadPoolExecutor(max_workers=4) as pool:
            stopping = pool.submit(self.interrupt, sid)
            try:
                self.assertTrue(entered.wait(20))
                closing = self.bridge.completion_closures[sid]
                real_wait = closing.wait
                arrived, callers, arrival_lock = threading.Event(), set(), threading.Lock()

                def wait_close(timeout=None):
                    with arrival_lock:
                        callers.add(threading.get_ident())
                        if len(callers) == 3:
                            arrived.set()
                    return real_wait(timeout)

                with mock.patch.object(closing, "wait", side_effect=wait_close):
                    duplicate_stop = pool.submit(self.interrupt, sid)
                    sending = pool.submit(self.prompt, sid, "next", "new")
                    retry = pool.submit(self.prompt, sid, "next", "new")
                    # All three HTTP handlers must join the old closure before
                    # it is released; a late interrupt could stop the *new* turn.
                    self.assertTrue(arrived.wait(20))
                    self.assertFalse(sending.done())
                    self.assertFalse(retry.done())
                    self.assertIsNone(runtime.process.poll())
                    with self.bridge.lock:
                        self.assertIsNone(self.bridge.db.execute(
                            "SELECT 1 FROM prompts WHERE session=? AND id='new'", (sid,)).fetchone())
            finally:
                release.set()
            self.assertEqual(stopping.result()[0], 200)
            self.assertEqual(duplicate_stop.result()[0], 200)
            receipts = [sending.result(), retry.result()]
            self.assertEqual([receipt[0] for receipt in receipts], [202, 202])
            self.assertEqual(sorted(receipt[1]["duplicate"] for receipt in receipts), [False, True])
            stop.assert_called_once_with(interrupt=True)
        self.idle(sid)
        self.received(2)
        self.assertIsNotNone(runtime.process.poll())

    def test_failed_interrupt_keeps_live_runtime_and_unsent_id(self):
        self.hold_completion()
        sid = self.create()
        self.assertEqual(self.prompt(sid, "wait", "old")[0], 202)
        self.received(1)
        runtime = self.bridge.runtimes[sid]
        with mock.patch.object(runtime, "stop", side_effect=OSError("fake stop failure")):
            status, error = self.interrupt(sid)
            self.assertEqual((status, error["error"]["code"]), (503, "interrupt_failed"))
            self.assertIsNone(runtime.process.poll())
            status, error = self.prompt(sid, "next", "retry-same-id")
            self.assertEqual((status, error["error"]["code"]), (503, "interrupt_failed"))
            self.assertIs(self.bridge.runtimes[sid], runtime)
            with self.bridge.lock:
                self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM prompts").fetchone()[0], 1)
        self.assertEqual(self.interrupt(sid)[0], 200)
        self.assertEqual(self.prompt(sid, "next", "retry-same-id")[0], 202)
        self.idle(sid)
        self.received(2)

    def test_reconnect_restart_and_archived_send_need_no_abort_event(self):
        self.hold_completion()
        sid = self.create()
        self.assertEqual(self.prompt(sid, "wait", "old")[0], 202)
        self.received(1)
        native = self.native(sid)
        self.assertEqual(self.interrupt(sid)[0], 200)
        # No subscriber is listening to the stop event; all subsequent state is durable.
        self.restart()
        self.hold_completion()
        self.assertEqual(self.native(sid), native)
        self.assertTrue(self.prompt(sid, "wait", "old")[1]["duplicate"])
        self.assertIsNone(self.bridge.runtimes.get(sid))  # Abort/reconnect never resumes itself.
        self.assertEqual(self.request("PATCH", "/sessions/" + sid, {"archived": True})[0], 200)
        self.assertEqual(self.prompt(sid, "next", "after-restart")[0], 202)
        self.idle(sid)
        with self.bridge.lock:
            self.assertFalse(self.bridge.flag(sid).get("archived", False))
        self.received(2)
        self.assertEqual(self.native(sid), native)
        self.restart()
        self.assertTrue(self.prompt(sid, "next", "after-restart")[1]["duplicate"])
        self.received(2)

    def test_cancelled_permissions_removed_but_other_session_permission_survives(self):
        self.hold_completion()
        sid, other = self.create(), self.create()
        self.assertEqual(self.prompt(sid, "permission", "cancelled")[0], 202)
        pending = wait_for(self.bridge.permissions)[0]
        self.assertEqual(self.prompt(other, "permission", "live")[0], 202)
        wait_for(lambda: len(self.bridge.permissions()) == 2)
        live = next(row for row in self.bridge.permissions() if row["sessionId"] == other)
        self.assertEqual(self.interrupt(sid)[0], 200)
        self.assertEqual(self.bridge.permissions(), [live])
        self.assertEqual(self.request("POST", "/permissions/" + pending["id"] + "/reply", {"decision": "once"})[0], 404)
        self.assertEqual(self.prompt(sid, "next", "after-permission")[0], 202)
        self.idle(sid)
        self.assertEqual(self.bridge.permissions(), [live])
        self.assertEqual(self.request("POST", "/permissions/" + live["id"] + "/reply", {"decision": "reject"})[0], 200)


class ClaudeAbortResumeTest(AbortResumeCases, unittest.TestCase):
    backend = "claude"
    def setUp(self):
        helpers.BridgeTest.setUp(self)
        self.lock_database()
    create = helpers.BridgeTest.create
    def restart(self):
        helpers.BridgeTest.restart_bridge(self)
        self.lock_database()

    def test_abort_rotates_native_only_for_actual_orphan_and_preserves_logical_history(self):
        self.hold_completion()
        sid = self.create()
        self.assertEqual(self.prompt(sid, "wait", "old")[0], 202)
        self.received(1)
        path = helpers.BridgeTest.orphan_transcript(self, sid)
        original = path.read_bytes()
        self.assertEqual(self.interrupt(sid)[0], 200)
        self.assertEqual(self.native(sid), sid)
        self.assertEqual(self.prompt(sid, "next", "recovered")[0], 202)
        self.idle(sid)
        native = self.native(sid)
        self.assertNotEqual(native, sid)
        self.assertTrue(self.prompt(sid, "next", "recovered")[1]["duplicate"])
        self.assertEqual(self.native(sid), native)
        self.assertEqual(path.read_bytes(), original)
        self.received(2)
        messages = self.request("GET", "/sessions/" + sid + "/messages")[1]
        self.assertIn("old-user", [row["id"] for row in messages])

    def test_abort_does_not_claim_external_owner_or_clear_its_requests(self):
        sid = self.create()
        session = dict(self.bridge.session(sid), liveOnTerminal=True, liveKind="headless")
        pending = {"request": {"id": "external", "sessionId": sid}}
        self.bridge.pending["external"] = pending
        try:
            with mock.patch.object(self.bridge, "_session", return_value=session):
                self.assertEqual(self.interrupt(sid)[0], 409)
            self.assertIs(self.bridge.pending["external"], pending)
            self.assertEqual(self.bridge.runtimes, {})
        finally:
            self.bridge.pending.clear()


class AntigravityAbortResumeTest(AbortResumeCases, unittest.TestCase):
    backend = "antigravity"
    def setUp(self):
        agy_helpers.AntigravityTest.setUp(self)
        self.lock_database()
    create = agy_helpers.AntigravityTest.create
    start = agy_helpers.AntigravityTest.start
    def restart(self):
        agy_helpers.AntigravityTest.restart(self)
        self.lock_database()

    def test_headless_abort_new_message_keeps_conversation(self):
        (self.work / "agy-no-acp").touch()
        self.bridge.agy.profile_at = None
        self.test_repeated_abort_new_message_keeps_session_context_and_id()

    def test_owned_stop_beats_cached_busy_but_fresh_native_activity_is_preserved(self):
        sid = self.create()
        self.assertEqual(self.prompt(sid, "wait", "old")[0], 202)
        self.received(1)
        native = self.native(sid)
        self.assertEqual(self.interrupt(sid)[0], 200)
        with mock.patch.object(self.bridge.agy, "cached_statuses", return_value={native: "active"}):
            stopped = self.bridge.session(sid)
            self.assertEqual((stopped["status"], stopped["state"]), ("idle", "stopped"))
            self.bridge.agy.status_modified[native] = "2099-01-01T00:00:00Z"
            self.assertEqual(self.bridge.session(sid)["status"], "active")
            self.bridge.agy.status_modified.clear()
            self.assertEqual(self.prompt(sid, "next", "after-cached-busy")[0], 202)
        self.idle(sid)
        self.received(2)
