from concurrent.futures import ThreadPoolExecutor
import threading
from unittest import mock

from test_usage_limit import BridgeCase
from test_bridge import rc


class HandoffRecoveryTest(BridgeCase):
    def body(self, **changes):
        return dict(backend="claude", directory=str(self.repo), account=self.bridge.default_account,
                    title="Native handoff", idempotencyKey="handoff-stable", **changes)

    def test_create_key_is_durable_and_changed_payload_is_rejected(self):
        body = self.body()
        status, created = self.request("POST", "/sessions", body)
        self.assertEqual(status, 201)
        self.restart()
        status, retried = self.request("POST", "/sessions", body)
        self.assertEqual(status, 201)
        self.assertEqual(retried["id"], created["id"])
        self.assertEqual(len(self.bridge.sessions("claude")), 1)
        for field, value in (("title", "Changed"), ("directory", str(self.home)),
                             ("account", next(a for a in self.bridge.accounts if a != self.bridge.default_account)),
                             ("permissions", {"autoAccess": True})):
            status, response = self.request("POST", "/sessions", dict(body, **{field: value}))
            self.assertEqual(status, 409)
            self.assertEqual(response["error"]["code"], "idempotency_conflict")

    def test_in_flight_create_retry_waits_and_reuses_one_transaction(self):
        entered, release = threading.Event(), threading.Event()
        original = self.bridge.require_session_account

        def slow(account):
            entered.set()
            self.assertTrue(release.wait(5))
            return original(account)

        with mock.patch.object(self.bridge, "require_session_account", side_effect=slow):
            with ThreadPoolExecutor(max_workers=2) as pool:
                first = pool.submit(self.request, "POST", "/sessions", self.body())
                self.assertTrue(entered.wait(5))
                retry = pool.submit(self.request, "POST", "/sessions", self.body())
                release.set()
                a, b = first.result(timeout=10), retry.result(timeout=10)
        self.assertEqual((a[0], b[0]), (201, 201))
        self.assertEqual(a[1]["id"], b[1]["id"])
        self.assertEqual(len(self.bridge.sessions("claude")), 1)

    def test_failed_create_does_not_reserve_key_or_partial_session(self):
        with mock.patch.object(self.bridge, "require_session_account",
                               side_effect=rc.ApiError(409, "account_busy", "Fixture busy")):
            self.assertEqual(self.request("POST", "/sessions", self.body())[0], 409)
        with self.bridge.lock:
            self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM session_creates").fetchone()[0], 0)
            self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM sessions").fetchone()[0], 0)
        self.assertEqual(self.request("POST", "/sessions", self.body())[0], 201)

    def test_create_transaction_rolls_back_session_when_key_write_fails(self):
        with self.bridge.lock:
            self.bridge.db.execute("CREATE TRIGGER fixture_reject_create BEFORE INSERT ON session_creates "
                                   "BEGIN SELECT RAISE(ABORT, 'fixture'); END")
            self.bridge.db.commit()
        self.assertEqual(self.request("POST", "/sessions", self.body())[0], 500)
        with self.bridge.lock:
            self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM sessions").fetchone()[0], 0)
            self.bridge.db.execute("DROP TRIGGER fixture_reject_create")
            self.bridge.db.commit()
        self.assertEqual(self.request("POST", "/sessions", self.body())[0], 201)

    def test_resume_read_recovers_reschedules_failure_and_cancel_without_prompt(self):
        sid = self.create()
        path = "/sessions/" + sid + "/resume-at"
        self.assertEqual(self.request("GET", path), (200, None))
        at = rc.timestamp(self.clock + 1)
        status, job = self.request("POST", path, {"at": at, "prompt": "Continue fixture"})
        self.assertEqual(status, 200)
        self.restart()
        status, restored = self.request("GET", path)
        self.assertEqual(status, 200)
        self.assertEqual(restored, dict(job, state="pending", retries=0))
        self.assertNotIn("prompt", restored)
        self.bridge.set_account_limit(self.bridge.default_account,
            {"scope": "five_hour", "resetsAt": None})
        for retry in range(1, 4):
            self.clock += 61
            self.bridge.run_due_resumes()
            restored = self.request("GET", path)[1]
            self.assertEqual(restored["retries"], retry)
            self.assertEqual(restored["state"], "pending")
        self.clock += 61
        self.bridge.run_due_resumes()
        self.restart()
        failed = self.request("GET", path)[1]
        self.assertEqual((failed["id"], failed["state"], failed["retries"]), (job["id"], "failed", 3))
        self.assertEqual(self.request("DELETE", path)[0], 200)
        self.assertEqual(self.request("GET", path), (200, None))

    def test_resume_read_reports_sent_after_missed_event(self):
        sid = self.create()
        path = "/sessions/" + sid + "/resume-at"
        self.request("POST", path, {"at": rc.timestamp(self.clock + 1), "prompt": "Continue fixture"})
        self.clock += 2
        with mock.patch.object(self.bridge, "prompt") as prompt:
            self.bridge.run_due_resumes()
            self.bridge.run_due_resumes()
            self.assertEqual(prompt.call_count, 1)
        self.restart()
        self.assertEqual(self.request("GET", path)[1]["state"], "sent")
