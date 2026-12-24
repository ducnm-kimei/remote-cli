"""Account management uses synthetic HOME/state and a non-networked CLI."""
import base64
from concurrent.futures import ThreadPoolExecutor
import http.client
import json
import os
from pathlib import Path
import stat
import sys
import tempfile
import threading
import time
import unittest
import uuid
from unittest import mock

from test_bridge import ROOT, rc, wait_for


class AccountsRegistryTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="registry-", dir=ROOT / "bridge")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.home.mkdir()
        self.state = self.work / "state"
        self.fake = self.work / "claude"
        self.fake.write_text("#!" + sys.executable + "\n" + '''
import json, os, sys, time
from pathlib import Path
config = Path(os.environ['CLAUDE_CONFIG_DIR']) if 'CLAUDE_CONFIG_DIR' in os.environ else None
args = sys.argv[1:]
if args == ['--version']:
    print('2.1.337')
elif args == ['auth', '--help']:
    print('Commands:\\n  status   Status\\n  logout   Log out')
elif args == ['auth', 'logout']:
    (config / 'logout-env.json').write_text(json.dumps({'config': str(config), 'args': args}))
    if (config / 'logout-delay').exists():
        time.sleep(2)
    (config / 'logged-out').touch()
    print('RAW_CLI_OUTPUT')
elif args == ['auth', 'status', '--json']:
    logged = config.name == '.claude' and not (config / 'logged-out').exists()
    print(json.dumps({'loggedIn': logged, 'authMethod': 'oauth_token' if logged else 'none',
                      'email': 'fixture@example.test' if logged else None,
                      'subscriptionType': 'pro' if logged else None}))
''')
        self.fake.chmod(0o700)
        self.bridge = self.server = None
        self.process_patch = mock.patch.object(rc, "process_snapshot", return_value={})
        self.process_patch.start()
        self.session_patch = mock.patch.object(rc, "login_session_info", return_value={"session": "fixture", "keychain": True})
        self.session_patch.start()
        (self.home / ".claude").mkdir()
        self.open_bridge()

    def open_bridge(self, aliases=""):
        self.bridge = rc.Bridge("fixture", state=self.state, home=self.home,
            alias_output=aliases, binary=str(self.fake), agy_binary=False, auto_archive_minutes=0)
        self.server = rc.BridgeHTTPServer(0, self.bridge)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def stop_bridge(self):
        if self.server:
            self.server.shutdown()
            self.server.server_close()
            self.thread.join()
            self.server = None
        if self.bridge:
            self.bridge.close()
            self.bridge = None

    def tearDown(self):
        self.stop_bridge()
        self.process_patch.stop()
        self.session_patch.stop()
        self.temp.cleanup()

    def request(self, method, path, body=None, auth=True):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=10)
        try:
            headers = {"Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode()} if auth else {}
            connection.request(method, path, body=None if body is None else json.dumps(body), headers=headers)
            response = connection.getresponse()
            return response.status, json.loads(response.read())
        finally:
            connection.close()

    def add(self, label="Công việc"):
        code, row = self.request("POST", "/accounts", {"label": label})
        self.assertEqual(code, 201, row)
        return row

    def test_empty_app_account_idempotency_permissions_restart_and_alias_merge(self):
        row = self.add()
        self.assertEqual(row["createdBy"], "app")
        self.assertFalse(row["loggedIn"])
        config = Path(row["configDir"])
        self.assertEqual(config.name, ".claude-cong-viec")
        self.assertEqual(list(config.iterdir()), [])
        self.assertEqual(stat.S_IMODE(config.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE((self.state / "account-registry.json").stat().st_mode), 0o600)
        self.assertEqual(self.add("CÔNG VIỆC")["id"], row["id"])
        self.stop_bridge()
        self.open_bridge("alias work='CLAUDE_CONFIG_DIR=$HOME/.claude-cong-viec claude'")
        rows = self.request("GET", "/accounts")[1]
        self.assertEqual(len(rows), 2)
        self.assertEqual(next(a for a in rows if a["id"] == row["id"])["label"], "Công việc")
        self.assertFalse(next(a for a in rows if a["id"] == row["id"])["loggedIn"])
        self.assertEqual(self.add()["id"], row["id"])
        (config / "projects").mkdir()
        discovered = rc.discover_claude_accounts(self.home, alias_output="alias work='CLAUDE_CONFIG_DIR=$HOME/.claude-cong-viec claude'",
            registry=self.bridge.account_registry.value)
        self.assertEqual(len(discovered), 2)
        self.assertEqual(discovered[row["id"]]["createdBy"], "app")

    def test_validation_slug_collisions_and_symlink_never_write_outside_home(self):
        before = set(self.home.iterdir())
        for label in ("../x", "a/b", "", "   ", "x" * 65, "x;y", "$(x)", "a.b", "a\\b", "x\n", None, 12):
            with self.subTest(label=label):
                self.assertEqual(self.request("POST", "/accounts", {"label": label})[0], 400)
        self.assertEqual(set(self.home.iterdir()), before)
        self.assertEqual(self.request("POST", "/accounts", {"label": "x", "configDir": str(self.work)})[0], 400)
        outside = self.work / "outside"
        outside.mkdir()
        (self.home / ".claude-work").symlink_to(outside, target_is_directory=True)
        row = self.add("Work")
        self.assertEqual(Path(row["configDir"]).name, ".claude-work-2")
        other = self.add("Work_2")
        self.assertNotEqual(other["configDir"], row["configDir"])
        long = self.add("a" * 64)
        self.assertLessEqual(len(Path(long["configDir"]).name[len(".claude-"):]), 24)
        self.assertEqual(list(outside.iterdir()), [])
        self.assertTrue(all(Path(a["configDir"]).parent == self.home for a in (row, other, long)))

    def test_hide_default_and_app_account_preserves_files_and_restores_after_restart(self):
        added = self.add("Personal")
        config = Path(added["configDir"])
        payload = config / "keep.txt"
        payload.write_text("local data")
        aid = added["id"]
        self.assertEqual(self.request("DELETE", "/accounts/" + aid)[0], 200)
        registry = json.loads((self.state / "account-registry.json").read_text())
        self.assertEqual(registry["added"], [])
        self.assertIn(aid, registry["hidden"])
        self.stop_bridge()
        self.open_bridge()
        self.assertEqual(len(self.request("GET", "/accounts")[1]), 1)
        self.assertEqual(len(self.request("GET", "/accounts?includeHidden=1")[1]), 2)
        self.assertTrue(next(a for a in self.request("GET", "/info?includeHidden=1")[1]["backends"][0]["accounts"]
                             if a["id"] == aid)["hidden"])
        self.assertEqual(self.request("POST", "/accounts/" + aid + "/restore")[0], 200)
        default = self.bridge.default_account
        self.assertEqual(self.request("DELETE", "/accounts/" + default)[0], 200)
        self.assertTrue((self.home / ".claude").is_dir())
        self.assertEqual(self.request("DELETE", "/accounts/" + aid)[1]["error"]["code"], "last_account")
        self.assertEqual(payload.read_text(), "local data")
        self.assertEqual(self.request("DELETE", "/accounts/" + aid + "?mode=delete")[0], 400)

    def test_hidden_sessions_disappear_and_return_without_transcript_changes(self):
        added = self.add("Work")
        config = Path(added["configDir"])
        project = config / "projects" / "fixture"
        project.mkdir(parents=True)
        path = project / (str(uuid.uuid4()) + ".jsonl")
        text = json.dumps({"type": "user", "uuid": "fixture", "cwd": str(self.work), "message": {"content": "Fixture"}}) + "\n"
        path.write_text(text)
        os.utime(path, (1700000000, 1700000000))
        rows = self.request("GET", "/sessions?backend=claude")[1]
        self.assertEqual(len(rows), 1)
        self.assertEqual(self.request("GET", "/accounts")[1][1]["sessionCount"], 1)
        self.assertEqual(self.request("DELETE", "/accounts/" + added["id"])[0], 200)
        self.assertNotIn(rows[0]["id"], self.bridge.completion_watch)
        self.assertEqual(self.request("GET", "/sessions?backend=claude")[1], [])
        self.assertEqual(self.request("POST", "/accounts/" + added["id"] + "/restore")[0], 200)
        self.assertEqual(self.request("GET", "/sessions?backend=claude")[1], rows)
        self.assertEqual(path.read_text(), text)

    def test_busy_guards_runtime_and_terminal_and_all_endpoints_authenticate(self):
        added = self.add("Busy")
        aid = added["id"]
        runtime = mock.Mock(status="busy", stopping=False, process=None)
        self.bridge.runtimes[aid + ":" + str(uuid.uuid4())] = runtime
        for method, endpoint, body in (("POST", "/accounts", {"label": "X"}),
                ("GET", "/accounts", None), ("DELETE", "/accounts/" + aid, None),
                ("POST", "/accounts/" + aid + "/logout", None), ("POST", "/accounts/" + aid + "/restore", None)):
            self.assertEqual(self.request(method, endpoint, body, auth=False)[0], 401)
        for endpoint, method in (("/accounts/" + aid, "DELETE"), ("/accounts/" + aid + "/logout", "POST")):
            code, body = self.request(method, endpoint)
            self.assertEqual((code, body["error"]["code"]), (409, "account_busy"))
        self.bridge.runtimes.clear()
        with mock.patch.object(self.bridge, "refresh_snapshot"):
            self.bridge.process_live[aid + ":" + str(uuid.uuid4())] = {"backend": "claude"}
            self.assertEqual(self.request("DELETE", "/accounts/" + aid)[0], 409)
        self.bridge.process_live.clear()
        for invalid in ("../x", "wrong", "a" * 17):
            self.assertEqual(self.request("POST", "/accounts/" + invalid + "/restore")[0], 400 if "/" not in invalid else 404)

    def test_logout_correct_cli_environment_info_refresh_and_no_raw_logs(self):
        self.add("Other")
        aid = self.bridge.default_account

        def check_login(expected):
            for _ in range(10):
                account = self.request("GET", "/info")[1]["backends"][0]
                if "loggedIn" in account:
                    self.assertIs(account["loggedIn"], expected)
                    return
                time.sleep(0.1)
            self.fail("Claude login status was not published")

        check_login(True)
        code, row = self.request("POST", "/accounts/" + aid + "/logout")
        self.assertEqual(code, 200)
        self.assertFalse(row["loggedIn"])
        launch = json.loads((self.home / ".claude/logout-env.json").read_text())
        self.assertEqual(launch, {"config": str(self.home / ".claude"), "args": ["auth", "logout"]})
        check_login(False)
        self.assertNotIn("RAW_CLI_OUTPUT", (self.state / "bridge.log").read_text())

    def test_unsupported_logout_keeps_every_file(self):
        payload = self.home / ".claude/keep.txt"
        payload.write_text("local data")
        self.fake.write_text("#!" + sys.executable + "\nprint('Commands: status login')\n")
        code, body = self.request("POST", "/accounts/" + self.bridge.default_account + "/logout")
        self.assertEqual((code, body["error"]["code"]), (501, "unsupported"))
        self.assertEqual(payload.read_text(), "local data")
        self.assertFalse((self.home / ".claude/logged-out").exists())
        self.assertNotIn(self.bridge.default_account, self.bridge.logging_out)

    def test_slow_logout_does_not_block_info_and_guards_only_the_logging_out_account(self):
        other = self.add("Other")
        aid = self.bridge.default_account
        endpoint = "/accounts/" + aid + "/logout"
        repo = self.work / "repo"
        rc.subprocess.run(["git", "init", "-q", str(repo)], check=True)
        body = {"backend": "claude", "directory": str(repo), "account": aid}
        code, session = self.request("POST", "/sessions", body)
        self.assertEqual(code, 201)
        packet = self.bridge.handoff_packet(session["id"], {
            "target": {"backend": "claude", "account": aid}, "reason": "manual"})
        handoff = dict(body, handoffPacketId=packet["packetId"])
        (self.home / ".claude/logout-delay").touch()
        with ThreadPoolExecutor(max_workers=1) as pool:
            logout = pool.submit(self.request, "POST", endpoint)
            wait_for(lambda: (self.home / ".claude/logout-env.json").exists())
            started = time.perf_counter()
            code, info = self.request("GET", "/info")
            elapsed = time.perf_counter() - started
            self.assertEqual(code, 200)
            self.assertLess(elapsed, 1)
            self.assertTrue(next(a for a in info["backends"][0]["accounts"] if a["id"] == aid)["busy"])
            self.assertFalse(logout.done())
            for method, path, payload in (("POST", "/sessions", body), ("POST", "/sessions", handoff),
                    ("POST", "/sessions/" + session["id"] + "/prompt", {"id": "p", "text": "Fixture"}),
                    ("POST", endpoint, None), ("DELETE", "/accounts/" + aid, None)):
                status, result = self.request(method, path, payload)
                self.assertEqual((status, result["error"]["code"]), (409, "account_busy"))
            with self.bridge.lock:
                self.assertEqual(self.bridge.db.execute("SELECT COUNT(*) FROM handoff_links").fetchone()[0], 0)
            self.assertEqual(self.request("POST", "/sessions", dict(body, account=other["id"]))[0], 201)
            self.assertEqual(logout.result(timeout=5)[0], 200)
        self.assertNotIn(aid, self.bridge.logging_out)
        self.assertEqual(self.request("POST", "/sessions", body)[0], 201)
        status, target = self.request("POST", "/sessions", handoff)
        self.assertEqual(status, 201)
        self.assertEqual(target["account"], aid)
        self.assertEqual(target["handoffFrom"], session["id"])
        self.assertEqual(self.request("POST", "/sessions", handoff)[1]["id"], target["id"])
        with self.bridge.lock:
            self.assertEqual(self.bridge.db.execute("SELECT COUNT(*) FROM handoff_links").fetchone()[0], 1)
        self.assertFalse(self.request("GET", "/info")[1]["backends"][0]["loggedIn"])
        print("Concurrent /info during 2s logout: %.3fms" % (elapsed * 1000))

    def test_account_metadata_keeps_limit_on_cold_cached_refresh_hidden_and_restart_paths(self):
        added = self.add("Limited")
        aid = added["id"]
        clear = {"blocked": False, "until": None, "scope": "unknown"}
        self.assertEqual(added["limit"], clear)
        self.bridge.create({"backend": "claude", "account": aid, "directory": str(self.work)})
        self.bridge.refresh_snapshot(force=True)
        expected = {"blocked": True, "until": "2030-01-01T00:00:00.000000Z", "scope": "five_hour"}
        self.bridge.set_account_limit(aid, {"resetsAt": expected["until"], "scope": expected["scope"]})

        def account_at(endpoint, hidden=False):
            code, result = self.request("GET", endpoint)
            self.assertEqual(code, 200)
            rows = result["backends"][0]["accounts"] if endpoint.startswith("/info") else result
            row = next(a for a in rows if a["id"] == aid)
            for key in ("label", "configDir", "createdBy", "isDefault"):
                self.assertEqual(row[key], added[key])
            self.assertEqual(row["hidden"], hidden)
            self.assertEqual(row["limit"], expected)
            self.assertEqual(row["sessionCount"], 1)
            self.assertFalse(row["busy"])
            if "auth=false" not in endpoint:
                self.assertIs(row["loggedIn"], False)

        for endpoint in ("/info?auth=false", "/info", "/info", "/accounts", "/accounts?refresh=1", "/accounts?auth=false"):
            account_at(endpoint)
        code, hidden = self.request("DELETE", "/accounts/" + aid)
        self.assertEqual(code, 200)
        self.assertEqual(hidden["limit"], expected)
        self.assertTrue(hidden["hidden"])
        self.stop_bridge()
        self.open_bridge()
        self.bridge.refresh_snapshot(force=True)
        self.assertNotIn(aid, [row["id"] for row in self.request("GET", "/accounts")[1]])
        for endpoint in ("/info?includeHidden=1", "/accounts?includeHidden=1&refresh=1"):
            account_at(endpoint, hidden=True)
        code, restored = self.request("POST", "/accounts/" + aid + "/restore")
        self.assertEqual(code, 200)
        self.assertEqual(restored["limit"], expected)
        account_at("/info")
        self.bridge.clock = lambda: 1893456001
        expected = clear
        account_at("/accounts")
        account_at("/info")

    def test_logout_failure_and_timeout_always_clear_flag_and_invalidate_info(self):
        aid = self.bridge.default_account
        real_run = rc.subprocess.run
        for stage in (["auth", "--help"], ["auth", "logout"]):
            for failure in (OSError("fixture"), rc.subprocess.TimeoutExpired("claude", 1), "exit"):
                with self.subTest(stage=stage, failure=type(failure).__name__):
                    cached = self.bridge.info()
                    def run(command, **kwargs):
                        if command[1:] == stage:
                            self.assertIn(aid, self.bridge.logging_out)
                            self.assertFalse(self.bridge.lock._is_owned())
                            if failure == "exit":
                                return rc.subprocess.CompletedProcess(command, 1, "", "")
                            raise failure
                        return real_run(command, **kwargs)
                    with mock.patch.object(rc.subprocess, "run", side_effect=run):
                        code, result = self.request("POST", "/accounts/" + aid + "/logout")
                    expected = (501, "unsupported") if stage == ["auth", "--help"] and failure == "exit" else (502, "logout_failed")
                    self.assertEqual((code, result["error"]["code"]), expected)
                    self.assertNotIn(aid, self.bridge.logging_out)
                    self.assertIsNone(self.bridge.info_cache)
                    self.assertIsNot(self.bridge.info(), cached)
                    self.assertEqual(self.request("POST", "/sessions", {
                        "backend": "claude", "directory": str(self.work), "account": aid})[0], 201)

    def test_management_refreshes_busy_signals_without_applying_session_archives(self):
        row = self.add("Work")
        with mock.patch.object(self.bridge, "auto_archive", return_value=0) as archive:
            self.assertEqual(self.request("DELETE", "/accounts/" + row["id"])[0], 200)
            archive.assert_not_called()
            self.assertEqual(self.request("POST", "/accounts/" + self.bridge.default_account + "/logout")[0], 200)
            archive.assert_not_called()

    def test_info_counts_deduplicate_native_metadata_and_invalidate_after_writes_scans_and_restart(self):
        self.bridge.refresh_snapshot(force=True)
        aid = self.bridge.default_account
        session = self.bridge.create({"backend": "claude", "directory": str(self.work)})
        native = session["nativeId"]
        def counts():
            return {row["id"]: row["sessionCount"] for row in self.bridge.info()["backends"][0]["accounts"]}
        self.assertEqual(counts()[aid], 1)
        files = self.bridge.file_accounts[aid]
        with self.bridge.lock:
            files.index = [(0, str(self.home / ".claude/projects/fixture" / (native + ".jsonl")), None),
                           (0, str(self.home / ".claude/projects/fixture/only-native.jsonl"), None)]
            self.bridge.scanned_at = rc.now()
        self.assertEqual(counts()[aid], 2)
        with self.bridge.lock:
            value = dict(session, id=aid + ":alias")
            self.bridge.db.execute("INSERT INTO sessions VALUES (?,?)", (value["id"], json.dumps(value)))
            self.bridge.db.commit()
        self.assertEqual(counts()[aid], 2)
        other = self.add("Other")
        self.assertIsNone(counts()[other["id"]])
        # A scan updates the native-only count without any DB write.
        self.bridge.refresh_snapshot(force=True)
        self.assertEqual(counts(), {aid: 1, other["id"]: 0})
        with self.bridge.lock:
            self.bridge.db.execute("UPDATE sessions SET value=? WHERE id=?", (
                json.dumps(dict(session, account=other["id"])), session["id"]))
            self.bridge.db.commit()
        self.assertEqual(counts(), {aid: 1, other["id"]: 1})
        # External commits are not included in Connection.total_changes.
        external = rc.sqlite3.connect(str(self.state / "bridge.sqlite3"))
        try:
            external.execute("DELETE FROM sessions")
            external.commit()
        finally:
            external.close()
        self.assertEqual(counts(), {aid: 0, other["id"]: 0})
        self.stop_bridge()
        self.open_bridge()
        self.bridge.refresh_snapshot(force=True)
        self.assertEqual(counts(), {aid: 0, other["id"]: 0})

    def test_10000_stored_sessions_four_accounts_cached_info_budget_and_single_query(self):
        for label in ("One", "Two", "Three"):
            self.add(label)
        self.bridge.refresh_snapshot(force=True)
        aids = list(self.bridge.accounts)
        self.request("GET", "/info")  # Warm the unrelated auth/version cache.
        def measured_info():
            started = time.perf_counter()
            code, info = self.request("GET", "/info")
            elapsed = time.perf_counter() - started
            self.assertEqual(code, 200)
            return elapsed, info
        baseline = sorted(measured_info()[0] for _ in range(5))[2]
        stored = []
        for i in range(10000):
            aid, native = aids[i % 4], str(uuid.UUID(int=i + 1))
            value = {"id": aid + ":" + native, "nativeId": native, "account": aid,
                     "backend": "claude", "directory": str(self.work), "title": "Fixture",
                     "createdAt": "2026-12-07T00:00:00Z", "updatedAt": "2026-12-07T00:00:00Z",
                     "status": "idle", "state": "idle"}
            stored.append((value["id"], json.dumps(value)))
        with self.bridge.lock:
            self.bridge.db.executemany("INSERT INTO sessions VALUES (?,?)", stored)
            self.bridge.db.commit()
        queries = []
        with self.bridge.lock:
            self.bridge.db.set_trace_callback(queries.append)
        try:
            cold, info = measured_info()
            self.assertEqual(sum("FROM sessions" in query for query in queries), 1)
            self.assertTrue(all(a["sessionCount"] == 2500 for a in info["backends"][0]["accounts"]))
            queries.clear()
            second, info = measured_info()
            cached = sorted(measured_info()[0] for _ in range(5))[2]
            self.assertFalse(any("FROM sessions" in query for query in queries))
            self.assertTrue(all(a["sessionCount"] == 2500 for a in info["backends"][0]["accounts"]))
            self.assertLess(second - baseline, 0.05)
            self.assertLess(cached - baseline, 0.05)
        finally:
            with self.bridge.lock:
                self.bridge.db.set_trace_callback(None)
        print("10k stored sessions /info (4 accounts): baseline=%.3fms cold=%.3fms second=%.3fms cached=%.3fms delta=%.3fms" %
              (baseline * 1000, cold * 1000, second * 1000, cached * 1000, (second - baseline) * 1000))


if __name__ == "__main__":
    unittest.main()
