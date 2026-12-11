"""Task 158: identical concurrent GET /sessions share one computation (the app's connect burst)."""
from concurrent.futures import ThreadPoolExecutor
import threading
import time
import unittest

import test_bridge as helpers


class PageCoalesceTest(unittest.TestCase):
    tearDown = helpers.BridgeTest.tearDown
    request = helpers.BridgeTest.request

    def setUp(self):
        helpers.BridgeTest.setUp(self)
        self.calls = []
        self.gate = threading.Event()

        def slow(*args, **kwargs):
            self.calls.append(args)
            self.gate.wait(5)
            return [{"id": "s%d" % len(self.calls)}], None
        self.bridge.session_page = slow

    def burst(self, count, **kwargs):
        with ThreadPoolExecutor(count) as pool:
            futures = [pool.submit(self.bridge.session_page_coalesced, "claude", 50, **kwargs) for _ in range(count)]
            time.sleep(0.3)
            self.gate.set()
            return [future.result(10) for future in futures]

    def test_identical_concurrent_requests_compute_once(self):
        results = self.burst(12)
        self.assertEqual(1, len(self.calls))
        self.assertTrue(all(result == results[0] for result in results))

    def test_results_are_independent_copies(self):
        first, second = self.burst(2)
        first[0][0]["id"] = "mutated"
        self.assertNotEqual("mutated", second[0][0]["id"])

    def test_different_parameters_do_not_share(self):
        self.gate.set()
        self.bridge.session_page_coalesced("claude", 50)
        self.bridge.session_page_coalesced("claude", 50, directory="/x")
        self.bridge.session_page_coalesced("codex", 50)
        self.assertEqual(3, len(self.calls))

    def test_finished_page_is_reused_briefly_until_a_session_event(self):
        self.gate.set()
        self.bridge.session_page_coalesced("claude", 50)
        self.bridge.session_page_coalesced("claude", 50)
        self.assertEqual(1, len(self.calls))
        self.bridge.bus.emit("session.updated", "x", {}, "claude")
        self.bridge.session_page_coalesced("claude", 50)
        self.assertEqual(2, len(self.calls))

    def test_finished_page_expires(self):
        self.gate.set()
        self.bridge.page_cache_seconds = 0.05
        self.bridge.session_page_coalesced("claude", 50)
        time.sleep(0.1)
        self.bridge.session_page_coalesced("claude", 50)
        self.assertEqual(2, len(self.calls))

    def test_manual_refresh_never_reuses_a_finished_page(self):
        self.gate.set()
        self.bridge.session_page_coalesced("claude", 50, refresh=True)
        self.bridge.session_page_coalesced("claude", 50, refresh=True)
        self.assertEqual(2, len(self.calls))

    def test_twenty_simultaneous_identical_requests_compute_at_most_twice(self):
        self.burst(20)
        self.assertLessEqual(len(self.calls), 2)

    def test_create_and_archive_are_visible_to_the_next_page(self):
        self.bridge.__dict__.pop("session_page", None)
        self.bridge.page_cache_seconds = 2.0
        self.bridge.session_page_coalesced("claude", 200)
        session = self.bridge.create({"backend": "claude", "directory": str(self.work)})
        page, _ = self.bridge.session_page_coalesced("claude", 200)
        self.assertIn(session["id"], {row["id"] for row in page})
        self.bridge.archive(session["id"], {"archived": True})
        page, _ = self.bridge.session_page_coalesced("claude", 200)
        self.assertNotIn(session["id"], {row["id"] for row in page})

    def test_error_reaches_every_waiter_and_is_not_cached(self):
        def boom(*args, **kwargs):
            self.calls.append(args)
            self.gate.wait(5)
            raise helpers.rc.ApiError(400, "invalid_limit", "x")
        self.bridge.session_page = boom
        with ThreadPoolExecutor(4) as pool:
            futures = [pool.submit(self.bridge.session_page_coalesced, "claude", 50) for _ in range(4)]
            time.sleep(0.3)
            self.gate.set()
            for future in futures:
                with self.assertRaises(helpers.rc.ApiError):
                    future.result(10)
        self.assertEqual(1, len(self.calls))


if __name__ == "__main__":
    unittest.main()
