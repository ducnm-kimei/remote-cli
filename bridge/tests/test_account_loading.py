"""Task 091: controlled probes, synthetic accounts and authenticated loopback only."""
from concurrent.futures import ThreadPoolExecutor
import socket
import sys
import threading
import unittest
from unittest import mock

import test_accounts_registry as registry
from test_bridge import lock_database, rc, wait_for


class DiscoveryProbeTtlTest(unittest.TestCase):
    def setUp(self):
        self.now = 100.0
        self.clock = mock.patch.object(rc.time, "monotonic", side_effect=lambda: self.now)
        self.clock.start()
        self.probes = rc.DiscoveryProbes(threading.Event(), workers=1)
        self.addCleanup(self.clock.stop)
        self.addCleanup(self.probes.close)

    def completed_probe(self):
        entered, release = threading.Event(), threading.Event()

        def held():
            entered.set()
            if not release.wait(2):
                raise AssertionError("Auth probe was not released")
            return {"loggedIn": True}

        self.probes.start("account", "fixture", held)
        self.assertTrue(entered.wait(2))
        release.set()
        self.probes.entries["account"]["future"].result(timeout=2)

    def test_delayed_delivery_does_not_extend_completed_auth_ttl(self):
        self.completed_probe()
        self.now = 129.9
        self.assertIs(self.probes.read("account", "fixture")["loggedIn"], True)
        self.now = 130.0
        self.assertTrue(self.probes.start("account", "fixture", lambda: {"loggedIn": False}))
        self.assertIs(self.probes.read("account", "fixture", deadline=131)["loggedIn"], False)

    def test_expired_undelivered_auth_is_rechecked(self):
        self.completed_probe()
        self.now = 130.0
        self.assertTrue(self.probes.start("account", "fixture", lambda: {"loggedIn": False}, refresh=True))
        self.assertIs(self.probes.read("account", "fixture", deadline=131)["loggedIn"], False)

    def test_passive_read_does_not_deliver_expired_auth(self):
        self.completed_probe()
        self.assertIs(self.probes.read("account", "fixture")["loggedIn"], True)
        self.now = 130.0
        self.assertIsNone(self.probes.read("account", "fixture", consume=False))

    def test_refresh_preserves_verified_auth_only_until_its_original_ttl(self):
        self.completed_probe()
        self.assertIs(self.probes.read("account", "fixture")["loggedIn"], True)
        entered, release = threading.Event(), threading.Event()

        def held():
            entered.set()
            if not release.wait(2):
                raise AssertionError("Refresh was not released")
            return {"loggedIn": False}

        self.now = 101.0
        self.assertTrue(self.probes.start("account", "fixture", held, refresh=True))
        try:
            self.assertTrue(entered.wait(2))
            self.assertEqual(self.probes.read("account", "fixture"), {"loggedIn": True})
            self.now = 130.0
            self.assertIsNone(self.probes.read("account", "fixture"))
        finally:
            release.set()
        self.assertIs(self.probes.read("account", "fixture", deadline=131)["loggedIn"], False)


class AccountLoadingTest(unittest.TestCase):
    setUp = registry.AccountsRegistryTest.setUp
    tearDown = registry.AccountsRegistryTest.tearDown
    open_bridge = registry.AccountsRegistryTest.open_bridge
    stop_bridge = registry.AccountsRegistryTest.stop_bridge
    request = registry.AccountsRegistryTest.request
    add = registry.AccountsRegistryTest.add

    def test_cold_health_returns_while_version_discovery_is_held(self):
        entered, release = threading.Event(), threading.Event()
        run = rc.subprocess.run

        def held(command, **kwargs):
            if command == [str(self.fake), "--version"]:
                entered.set()
                if not release.wait(5):
                    raise AssertionError("Version probe was not released")
            return run(command, **kwargs)

        with mock.patch.object(rc.subprocess, "run", side_effect=held), ThreadPoolExecutor(max_workers=1) as pool:
            health = pool.submit(self.request, "GET", "/info?auth=false")
            try:
                self.assertTrue(entered.wait(2))
                # Allow slow hosts, but stay below the version probe's 5s hold.
                code, info = health.result(timeout=3)
                self.assertEqual(code, 200)
                self.assertTrue(info["backends"][0]["capabilities"]["sessions"])
                self.assertTrue(info["backends"][0]["discoveryPending"])
                self.assertNotIn("loggedIn", info["backends"][0])
            finally:
                release.set()

    def test_account_refresh_does_not_scan_sessions_or_discover_antigravity(self):
        with mock.patch.object(self.bridge, "refresh_snapshot", side_effect=OSError("fixture scan failure")) as scan, \
                mock.patch.object(self.bridge.agy, "profile", side_effect=OSError("fixture backend failure")) as agy:
            code, rows = self.request("GET", "/accounts?includeHidden=1&refresh=1")
            self.assertEqual(code, 200)
            self.assertEqual(rows[0]["id"], self.bridge.default_account)
            self.assertIs(rows[0]["loggedIn"], True)
            scan.assert_not_called()
            agy.assert_not_called()

    def test_health_and_claude_accounts_are_independent_of_held_failing_backend_discovery(self):
        entered, release = threading.Event(), threading.Event()

        def held():
            entered.set()
            if not release.wait(5):
                raise AssertionError("Backend discovery was not released")
            raise OSError("private backend fixture output")

        with mock.patch.object(self.bridge.agy, "profile", side_effect=held), ThreadPoolExecutor(max_workers=2) as pool:
            health = pool.submit(self.request, "GET", "/info?auth=false")
            try:
                self.assertTrue(entered.wait(2))
                code, info = health.result(timeout=0.5)
                self.assertEqual(code, 200)
                self.assertTrue(info["backends"][0]["capabilities"]["prompt"])
                self.assertTrue(info["backends"][1]["discoveryPending"])
                self.assertNotIn("loggedIn", info["backends"][1])
                self.assertTrue(pool.submit(self.request, "GET", "/accounts?refresh=1").result(timeout=2)[1][0]["loggedIn"])
            finally:
                release.set()
        self.assertNotIn("private backend fixture output", (self.state / "bridge.log").read_text())

    def test_held_auth_does_not_block_health_sessions_or_permissions(self):
        lock_database(self)
        self.bridge.refresh_snapshot(force=True)
        entered, release = threading.Event(), threading.Event()

        def held(*args, **kwargs):
            entered.set()
            if not release.wait(5):
                raise AssertionError("Auth probe was not released")
            return {"loggedIn": True}

        with mock.patch.object(rc.BackendCredentials, "status", side_effect=held), ThreadPoolExecutor(max_workers=2) as pool:
            accounts = pool.submit(self.request, "GET", "/accounts?refresh=1")
            try:
                self.assertTrue(entered.wait(2))
                for path in ("/info?auth=false", "/permissions", "/sessions?backend=claude"):
                    self.assertEqual(pool.submit(self.request, "GET", path).result(timeout=0.5)[0], 200)
            finally:
                release.set()
            self.assertEqual(accounts.result(timeout=3)[0], 200)

    def test_multiple_accounts_coalesce_refresh_and_keep_identity_hidden_and_limit(self):
        added = [self.add("Work " + str(i)) for i in range(5)]
        hidden = added[-1]["id"]
        self.bridge.accounts[hidden]["hidden"] = True
        self.bridge.selected_account = added[0]["id"]
        self.bridge.set_account_limit(added[0]["id"], {"scope": "five_hour"})
        selected = self.bridge.selected_account
        entered, release = threading.Event(), threading.Event()
        calls, guard = [], threading.Lock()

        def held(credentials, backend, binary, base=None):
            with guard:
                calls.append(base["CLAUDE_CONFIG_DIR"])
                if len(calls) == 4:
                    entered.set()
            if not release.wait(5):
                raise AssertionError("Account probes were not released")
            return {"loggedIn": True, "email": "fixture@example.test", "plan": "pro"}

        with mock.patch.object(rc.BackendCredentials, "status", autospec=True, side_effect=held), \
                mock.patch.object(self.bridge, "refresh_snapshot", side_effect=AssertionError("Account list scanned sessions")), \
                ThreadPoolExecutor(max_workers=4) as pool:
            requests = [pool.submit(self.request, "GET", "/accounts?includeHidden=1&refresh=1") for _ in range(4)]
            try:
                self.assertTrue(entered.wait(2))
                for future in requests:
                    code, rows = future.result(timeout=2)
                    self.assertEqual(code, 200)
                    self.assertEqual({row["id"] for row in rows}, set(self.bridge.accounts))
                    self.assertTrue(all(row["loggedIn"] is None and row["authReason"] == "checking" for row in rows))
                    self.assertTrue(next(row for row in rows if row["id"] == hidden)["hidden"])
                    self.assertTrue(next(row for row in rows if row["id"] == selected)["limit"]["blocked"])
                self.assertEqual(len(calls), 4)
                no_auth = self.request("GET", "/accounts?auth=false&includeHidden=1&refresh=1")
                self.assertEqual(no_auth[0], 200)
                self.assertEqual(len(calls), 4)
            finally:
                release.set()
            def completed():
                rows = self.request("GET", "/accounts?includeHidden=1")[1]
                return rows if all(row.get("loggedIn") is True for row in rows) else None
            rows = wait_for(completed, timeout=3)
            self.assertEqual(len(calls), 6)
            self.assertEqual(self.bridge.selected_account, selected)
            self.assertEqual(len({row["configDir"] for row in rows}), 6)
            self.assertTrue(all(row["email"] == "fixture@example.test" for row in rows))
            self.assertEqual(len(self.request("GET", "/accounts")[1]), 5)
            self.assertEqual(len(calls), 6)  # Warm reads reuse the per-account cache.

    def test_unknown_is_retryable_and_auth_false_never_launches_auth(self):
        with mock.patch.object(rc.BackendCredentials, "status", side_effect=[
                ValueError("private fixture output"), {"loggedIn": True}]) as status:
            code, rows = self.request("GET", "/accounts?refresh=1&auth=false")
            self.assertEqual(code, 200)
            self.assertIsNone(rows[0]["loggedIn"])
            self.assertEqual(rows[0]["authReason"], "not_checked")
            status.assert_not_called()
            rows = self.request("GET", "/accounts?refresh=1")[1]
            self.assertIsNone(rows[0]["loggedIn"])
            self.assertEqual(rows[0]["authReason"], "probe_failed")
            rows = self.request("GET", "/accounts?refresh=1")[1]
            self.assertIs(rows[0]["loggedIn"], True)
            self.assertEqual(status.call_count, 2)
        self.assertNotIn("private fixture output", (self.state / "bridge.log").read_text())

    def test_refresh_delivers_slow_auth_completed_between_http_requests(self):
        entered, release, finished = threading.Event(), threading.Event(), threading.Event()

        def held(*args, **kwargs):
            entered.set()
            if not release.wait(5):
                raise AssertionError("Slow auth was not released")
            finished.set()
            return {"loggedIn": True}

        with mock.patch.object(rc.BackendCredentials, "status", side_effect=held) as status, \
                ThreadPoolExecutor(max_workers=1) as pool:
            first = pool.submit(self.request, "GET", "/accounts?refresh=1")
            try:
                self.assertTrue(entered.wait(2))
                self.assertIsNone(first.result(timeout=2)[1][0]["loggedIn"])
            finally:
                release.set()
            self.assertTrue(finished.wait(2))
            # Wait for the future itself, not a non-refresh read which consumes
            # the result and misses the app's actual retry path.
            self.bridge.account_probes.entries[self.bridge.default_account]["future"].result(timeout=2)
            code, rows = self.request("GET", "/accounts?refresh=1")
            self.assertEqual(code, 200)
            self.assertIs(rows[0]["loggedIn"], True)
            self.assertEqual(status.call_count, 1)

    def test_account_change_discards_an_inflight_auth_result(self):
        entered, release = threading.Event(), threading.Event()

        def held(*args, **kwargs):
            entered.set()
            if not release.wait(5):
                raise AssertionError("Stale auth probe was not released")
            return {"loggedIn": True}

        with mock.patch.object(rc.BackendCredentials, "status", side_effect=held), ThreadPoolExecutor(max_workers=1) as pool:
            request = pool.submit(self.request, "GET", "/accounts?refresh=1")
            try:
                self.assertTrue(entered.wait(2))
                with self.bridge.lock:
                    self.bridge.accounts_changed()
            finally:
                release.set()
            self.assertIsNone(request.result(timeout=2)[1][0]["loggedIn"])
        with mock.patch.object(rc.BackendCredentials, "status", return_value={"loggedIn": False}) as status:
            self.assertIs(self.request("GET", "/accounts?refresh=1")[1][0]["loggedIn"], False)
            status.assert_called_once()

    def test_account_refresh_does_not_wait_for_a_scan_or_release_unverified_tree_guards(self):
        entered, release = threading.Event(), threading.Event()
        self.bridge.session_links.native_degraded = True
        before = self.bridge.scanned_at

        def held():
            entered.set()
            if not release.wait(5):
                raise AssertionError("Session scan was not released")
            return {}

        with mock.patch.object(rc, "process_snapshot", side_effect=held), \
                mock.patch.object(self.bridge, "auto_archive") as archive, ThreadPoolExecutor(max_workers=2) as pool:
            scan = pool.submit(self.bridge.refresh_snapshot, force=True)
            try:
                self.assertTrue(entered.wait(2))
                code, rows = pool.submit(self.request, "GET", "/accounts?refresh=1").result(timeout=2)
                self.assertEqual(code, 200)
                self.assertTrue(rows[0]["loggedIn"])
                self.assertEqual(self.bridge.scanned_at, before)
                self.assertTrue(self.bridge.session_links.native_degraded)
                archive.assert_not_called()
                self.assertFalse(scan.done())
            finally:
                release.set()
            scan.result(timeout=3)

    def test_close_joins_inflight_probes_before_sqlite_close(self):
        lock_database(self)
        bridge, connection = self.bridge, self.bridge.db
        entered, release = threading.Event(), threading.Event()

        def held(*args, **kwargs):
            entered.set()
            if not release.wait(5):
                raise AssertionError("Closing auth probe was not released")
            return {"loggedIn": True}

        with mock.patch.object(rc.BackendCredentials, "status", side_effect=held), ThreadPoolExecutor(max_workers=2) as pool:
            request = pool.submit(self.request, "GET", "/accounts?refresh=1")
            try:
                self.assertTrue(entered.wait(2))
                closing = pool.submit(bridge.close)
                self.assertTrue(bridge.closed.wait(0.5))
                with bridge.lock:
                    self.assertFalse(connection.closed)
                self.assertFalse(closing.done())
            finally:
                release.set()
            self.assertEqual(request.result(timeout=3)[1]["error"]["code"], "bridge_closed")
            closing.result(timeout=5)
        self.assertTrue(connection.closed)
        self.assertEqual(connection.violations, [])
        self.assertTrue(all(not worker.is_alive() for cache in (bridge.account_probes, bridge.backend_probes)
                            for worker in cache.pool._threads))
        for action in (bridge.info, bridge.list_accounts):
            with self.assertRaises(rc.ApiError) as failure:
                action()
            self.assertEqual(failure.exception.code, "bridge_closed")

    def test_real_unresponsive_subprocess_survives_http_budget_and_is_not_duplicated(self):
        # A socket handshake proves the CLI reached auth and holds it without sleeps.
        self.fake.write_text("#!" + sys.executable + "\n" + '''
import json, os, socket, sys
from pathlib import Path
if sys.argv[1:] == ['--version']:
    print('2.1.337')
elif sys.argv[1:] == ['auth', 'status', '--json']:
    port = int((Path(os.environ['CLAUDE_CONFIG_DIR']) / 'probe-port').read_text())
    with socket.create_connection(('127.0.0.1', port), timeout=5) as channel:
        channel.sendall(b'auth-entered')
        assert channel.recv(1) == b'1'
    print(json.dumps({'loggedIn': True, 'authMethod': 'oauth_token'}))
''')
        with socket.socket() as listener:
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            listener.settimeout(3)
            (self.home / ".claude/probe-port").write_text(str(listener.getsockname()[1]))
            with mock.patch.object(rc.subprocess, "Popen", wraps=rc.subprocess.Popen) as launch, \
                    ThreadPoolExecutor(max_workers=1) as pool:
                request = pool.submit(self.request, "GET", "/accounts?refresh=1")
                channel, _ = listener.accept()
                with channel:
                    self.assertEqual(channel.recv(64), b"auth-entered")
                    try:
                        code, rows = request.result(timeout=2)
                        self.assertEqual(code, 200)
                        self.assertIsNone(rows[0]["loggedIn"])
                        self.assertEqual(rows[0]["authReason"], "checking")
                        self.assertIsNone(self.request("GET", "/accounts?refresh=1")[1][0]["loggedIn"])
                        self.assertEqual(launch.call_count, 1)
                        self.assertEqual(launch.call_args.args[0][1:], ["auth", "status", "--json"])
                    finally:
                        channel.sendall(b"1")
                wait_for(lambda: self.request("GET", "/accounts")[1][0].get("loggedIn") is True, timeout=3)
                self.assertEqual(launch.call_count, 1)


if __name__ == "__main__":
    unittest.main()
