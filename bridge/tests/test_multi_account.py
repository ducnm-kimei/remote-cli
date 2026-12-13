"""Synthetic HOME only: discovery, account isolation, paging and 10k HTTP timings."""
import base64
import http.client
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
from unittest import mock

from test_bridge import ROOT, rc, wait_for, wait_json, isolate_bridge_home


class MultiAccountTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="accounts-", dir=ROOT / "bridge")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.home.mkdir()
        isolate_bridge_home(self, self.home)
        self.configs = [self.home / name for name in (".claude", ".claude-acc1", ".claude-acc2", ".claude-acc3")]
        for config in self.configs:
            (config / "projects").mkdir(parents=True)
        self.aliases = "\n".join("alias claude%d='IGNORED_KEY=$UNDEFINED CLAUDE_CONFIG_DIR=$HOME/.claude-acc%d claude'" % (i, i)
                                 for i in range(1, 4))
        self.fake = self.work / "claude"
        source = (ROOT / "bridge/tests/fake_claude.py").read_text().replace(
            "#!/usr/bin/env python3", "#!" + sys.executable, 1)
        source = source.replace('"authMethod": "oauth_token"',
                                '"authMethod": "oauth_token", "email": "fixture@example.test", "subscriptionType": "pro"')
        source = source.replace('config = json.loads(',
            'Path("launch.json").write_text(json.dumps({"config": os.environ.get("CLAUDE_CONFIG_DIR"), "args": sys.argv[1:]}))\nconfig = json.loads(')
        self.fake.write_text(source)
        self.fake.chmod(0o700)
        self.bridge = None
        self.server = None

    def open_bridge(self):
        self.bridge = rc.Bridge("fixture", state=self.work / "state", home=self.home,
                                alias_output=self.aliases, binary=str(self.fake), agy_binary=False,
                                auto_archive_minutes=0)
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

    def test_native_subagent_scan_keeps_account_and_project_ownership_without_inference(self):
        native = str(uuid.uuid4())
        paths = [self.transcript(config, native, directory=str(self.work / ("project-%d" % index)))
                 for index, config in enumerate(self.configs[:2])]
        for path in paths:
            directory = path.parent / path.stem / "subagents"
            directory.mkdir(parents=True)
            (directory / "agent-owned.jsonl").write_text('{"type":"assistant"}\n')
            # An unrelated directory is never ownership evidence for this parent.
            unrelated = path.parent / "not-an-indexed-session" / "subagents"
            unrelated.mkdir(parents=True)
            (unrelated / "agent-unrelated.jsonl").write_text('{"type":"assistant"}\n')
        self.open_bridge()
        self.bridge.refresh_snapshot(force=True)
        edges = self.bridge.relation_snapshot()["edges"]
        expected = {
            self.bridge.relation_key("claude", row["id"]): row["id"]
            for row in self.bridge.sessions("claude", archived=None)
        }
        self.assertEqual(len(expected), 2)
        self.assertEqual({(rc.session_ref(edge["opener"]), rc.session_ref(edge["opened"])) for edge in edges},
                         {(parent, parent + ":agent-owned") for parent in expected})

    def tearDown(self):
        self.stop_bridge()
        self.temp.cleanup()

    def request(self, path):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=10)
        try:
            connection.request("GET", path, headers={"Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode()})
            response = connection.getresponse()
            return response.status, json.loads(response.read()), response.getheader("X-RC-Next-Cursor")
        finally:
            connection.close()

    def transcript(self, config, sid, directory=None, age=600, size=0):
        directory = directory or str(self.work)
        project = config / "projects" / rc.re.sub(r"[^a-zA-Z0-9]", "-", directory)
        project.mkdir(exist_ok=True)
        path = project / (sid + ".jsonl")
        row = {"type": "user", "uuid": "user-" + sid, "cwd": directory,
               "message": {"content": "Fixture title " + config.name}}
        with path.open("wb") as stream:
            stream.write((json.dumps(row) + "\n").encode())
            if size:
                filler = (json.dumps({"type": "progress", "data": "x" * 1000}) + "\n").encode()
                stream.write(filler * max(0, (size - stream.tell()) // len(filler) + 1))
                stream.write(b'\n{"type":"assistant","message":{"model":"haiku"}}\n')
        modified = time.time() - age
        os.utime(path, (modified, modified))
        return path

    def test_shell_aliases_info_and_correct_environment_for_resume_prompt_permissions_interrupt(self):
        real_run = subprocess.run
        def run(command, **kwargs):
            if command[1:] == ["-ic", "alias"]:
                return subprocess.CompletedProcess(command, 0, self.aliases, "")
            return real_run(command, **kwargs)
        with mock.patch.object(rc.subprocess, "run", side_effect=run), mock.patch.object(
                rc.shutil, "which", return_value=str(self.fake)):
            accounts = rc.discover_claude_accounts(self.home, environment={"HOME": str(self.home)})
        self.assertEqual({a["label"] for a in accounts.values()}, {".claude", "claude1", "claude2", "claude3"})
        self.assertNotIn("IGNORED_KEY", json.dumps(accounts))
        self.assertEqual(rc.claude_aliases("bad='CLAUDE_CONFIG_DIR=$(touch /no) claude'", self.home), [])
        self.open_bridge()
        code, info, _ = self.request("/info")
        self.assertEqual(code, 200)
        self.assertEqual(len(info["backends"][0]["accounts"]), 4)
        self.assertTrue(all(a["loggedIn"] and a["email"] == "fixture@example.test" and a["plan"] == "pro"
                            for a in info["backends"][0]["accounts"]))
        sid = str(uuid.uuid4())
        for config in self.configs:
            self.transcript(config, sid)
        sessions = self.request("/sessions?backend=claude")[1]
        self.assertEqual(len({s["id"] for s in sessions}), 4)
        for session in sessions:
            account = accounts[session["account"]]
            self.assertEqual(session["id"], account["id"] + ":" + sid)
            self.assertEqual(len(self.bridge.messages(session["id"], 100, None)), 1)
            self.bridge.prompt(session["id"], {"id": "p", "text": "permission"})
            pending = wait_for(self.bridge.permissions)[0]
            self.assertEqual(pending["sessionId"], session["id"])
            launch = wait_json(self.work / "launch.json", lambda row: row.get("config") == account["configDir"],
                               description="Claude launch in account " + account["label"])
            self.assertEqual(launch["config"], account["configDir"])
            self.assertEqual(launch["args"][launch["args"].index("--resume") + 1], sid)
            self.bridge.reply(pending["id"], {"decision": "once"})
            wait_for(lambda: self.bridge.runtimes[session["id"]].status == "idle")
            self.bridge.prompt(session["id"], {"id": "wait", "text": "wait"})
            self.bridge.interrupt(session["id"])

    def test_active_confirmation_paging_directory_and_invalid_parameters(self):
        self.open_bridge()
        for i in range(7):
            for config in self.configs:
                self.transcript(config, str(uuid.UUID(int=i + 1)), age=i * 60)
        code, first, cursor = self.request("/sessions?backend=claude&limit=2")
        self.assertEqual(code, 200)
        self.assertEqual(len(first), 8)
        self.assertEqual({s["status"] for s in first}, {"active"})
        active = first[0]
        with self.assertRaises(rc.ApiError) as error:
            self.bridge.prompt(active["id"], {"id": "p", "text": "pong"})
        self.assertEqual(error.exception.code, "session_active")
        self.bridge.prompt(active["id"], {"id": "p", "text": "pong", "confirmActive": True})
        wait_for(lambda: self.bridge.runtimes[active["id"]].status == "idle")
        ids = {s["id"] for s in first}
        while cursor:
            _, page, cursor = self.request("/sessions?backend=claude&limit=2&before=" + cursor)
            self.assertFalse(ids.intersection(s["id"] for s in page))
            ids.update(s["id"] for s in page)
        self.assertIsNone(cursor)
        self.assertEqual(len(ids), 8)
        from urllib.parse import quote
        self.assertEqual(len(self.request("/sessions?directory=" + quote(str(self.work)))[1]), 28)
        self.assertEqual(self.request("/sessions?limit=0")[0], 400)
        self.assertEqual(self.request("/sessions?before=invalid")[0], 400)

    def test_discovery_and_info_are_local_to_each_server_and_ignore_stale_aliases(self):
        home_b = self.work / "server-b"
        (home_b / ".claude/projects").mkdir(parents=True)
        (self.home / ".claude-unrelated").mkdir()
        shell = self.work / "zsh"
        shell.write_text("#!" + sys.executable + "\nimport os\nprint(" + repr(self.aliases) +
                         ") if os.environ['HOME'] == " + repr(str(self.home)) + " else None\n")
        shell.chmod(0o700)
        real_which = rc.shutil.which
        with mock.patch.object(rc.shutil, "which", side_effect=lambda name: str(shell)
                               if name in ("zsh", "bash") else real_which(name)):
            with mock.patch.dict(os.environ, {"HOME": str(self.home), "CLAUDE_CONFIG_DIR": ""}):
                a = rc.Bridge("fixture", state=self.work / "state-a", home=self.home,
                              binary=str(self.fake), agy_binary=False)
            with mock.patch.dict(os.environ, {"HOME": str(home_b), "CLAUDE_CONFIG_DIR": ""}):
                b = rc.Bridge("fixture", state=self.work / "state-b", home=home_b,
                              binary=str(self.fake), agy_binary=False)
        try:
            accounts_a = a.info()["backends"][0]["accounts"]
            accounts_b = b.info()["backends"][0]["accounts"]
            self.assertEqual({row["label"] for row in accounts_a},
                             {".claude", "claude1", "claude2", "claude3"})
            self.assertEqual([row["label"] for row in accounts_b], [".claude"])
            self.assertTrue(all(Path(row["configDir"]).parent == self.home for row in accounts_a))
            self.assertEqual(accounts_b[0]["configDir"], str(home_b / ".claude"))
            self.assertTrue({row["id"] for row in accounts_a}.isdisjoint(row["id"] for row in accounts_b))
            self.assertEqual(b.sessions("claude"), [])
        finally:
            a.close()
            b.close()
        stale = "stale='CLAUDE_CONFIG_DIR=$HOME/.claude-missing claude'"
        discovered = rc.discover_claude_accounts(home_b, environment={"CLAUDE_CONFIG_DIR": str(home_b / "missing")},
                                                alias_output=stale)
        self.assertEqual([row["label"] for row in discovered.values()], [".claude"])
        self.assertIsNone(rc.claude_config_path("$HOME_OTHER/.claude", self.home))

    def test_metadata_cache_invalidates_on_size_or_mtime_and_preserves_old_uuid_links(self):
        sid = str(uuid.uuid4())
        path = self.transcript(self.configs[0], sid)
        self.open_bridge()
        first = self.bridge.sessions("claude")[0]
        original = path.stat()
        with path.open("a") as stream:
            stream.write('{"type":"custom-title","customTitle":"Changed fixture title"}\n')
        os.utime(path, ns=(original.st_atime_ns, original.st_mtime_ns))
        self.bridge.scan_at = None
        self.bridge.refresh_snapshot(True)
        self.assertEqual(self.bridge.sessions("claude")[0]["title"], "Changed fixture title")
        os.utime(path, (original.st_mtime + 1, original.st_mtime + 1))
        self.bridge.scan_at = None
        self.bridge.refresh_snapshot(True)
        original_open, reads = Path.open, []
        def record_open(target, *args, **kwargs):
            reads.append(target)
            return original_open(target, *args, **kwargs)
        with mock.patch.object(Path, "open", record_open):
            self.assertEqual(self.bridge.sessions("claude")[0]["title"], "Changed fixture title")
        self.assertEqual(reads, [path])  # Metadata and recovery share one open per signature.
        self.assertEqual(self.bridge.session(sid)["id"], first["id"])
        self.assertEqual(len(self.bridge.messages(sid, 100, None)), 1)
        self.bridge.prompt(sid, {"id": "old-link", "text": "pong"})
        wait_for(lambda: self.bridge.runtimes[first["id"]].status == "idle")
        self.assertTrue(self.bridge.prompt(first["id"], {"id": "old-link", "text": "pong"})["duplicate"])
        self.bridge.interrupt(sid)

    def test_subsecond_mtime_sort_and_account_directory_filter_before_metadata(self):
        from urllib.parse import quote
        sid_new, sid_old = str(uuid.UUID(int=1)), str(uuid.UUID(int=2))
        path = self.transcript(self.configs[0], sid_new)
        os.utime(path, ns=(1700000000500000000, 1700000000500000000))
        path = self.transcript(self.configs[0], sid_old)
        os.utime(path, ns=(1700000000000000000, 1700000000000000000))
        other_directory = str(self.work / "other-project")
        self.transcript(self.configs[0], str(uuid.uuid4()), directory=other_directory)
        self.open_bridge()
        aid = self.bridge.default_account
        files = self.bridge.file_accounts[aid]
        with mock.patch.object(files, "metadata", wraps=files.metadata) as read:
            _, page, cursor = self.request("/sessions?backend=claude&limit=1&account=" + aid +
                                           "&directory=" + quote(str(self.work)))
            self.assertEqual(read.call_count, 1)
        self.assertEqual(page[0]["nativeId"], sid_new)
        _, older, _ = self.request("/sessions?backend=claude&limit=1&account=" + aid +
                                   "&directory=" + quote(str(self.work)) + "&before=" + cursor)
        self.assertEqual(older[0]["nativeId"], sid_old)

    def test_ssh_auth_helper_status_and_login_keep_the_selected_config(self):
        probe = self.work / "auth-probe"
        probe.write_text("#!" + sys.executable + "\n" +
                         "import json, os\nfrom pathlib import Path\n" +
                         'Path("auth-launch.json").write_text(json.dumps({"config": os.environ.get("CLAUDE_CONFIG_DIR"), '
                         '"defaultKeyPresent": "ANTHROPIC_API_KEY" in os.environ or "CLAUDE_CODE_OAUTH_TOKEN" in os.environ}))\n' +
                         'print(json.dumps({"loggedIn": True, "email": "fixture@example.test", "subscriptionType": "pro"}))\n')
        probe.chmod(0o700)
        config = self.configs[3]
        environment = {**os.environ, "HOME": str(self.home), "ANTHROPIC_API_KEY": "fixture-only",
                       "CLAUDE_CODE_OAUTH_TOKEN": "fixture-only", "CLAUDE_CONFIG_DIR": str(self.configs[1])}
        for action in ("status", "login"):
            result = subprocess.run([sys.executable, str(ROOT / "bridge/rc_bridge.py"),
                                     "--auth-action", action, "--auth-backend", "claude",
                                     "--auth-binary", str(probe), "--auth-config-dir", str(config)],
                                    env=environment, cwd=self.work, capture_output=True, text=True, timeout=20)
            self.assertEqual(result.returncode, 0)
            launch = wait_json(self.work / "auth-launch.json", lambda row: row.get("config") == str(config),
                               description="auth helper to use the selected config")
            self.assertEqual(launch, {"config": str(config), "defaultKeyPresent": False})
            if action == "status":
                self.assertEqual(json.loads(result.stdout), {"loggedIn": True, "email": "fixture@example.test", "plan": "pro"})
        self.assertTrue((config / "remote-cli/claude.json").is_file())
        self.assertFalse((self.configs[0] / "remote-cli").exists())

    def test_10000_transcripts_http_budget_and_durable_sqlite_cache(self):
        # The official registry must not add work proportional to transcript count.
        for config in self.configs:
            (config / "sessions").mkdir()
        for i in range(10000):
            self.transcript(self.configs[i % 4], str(uuid.UUID(int=i + 1)), age=i + 600,
                            size=5 * 1024 * 1024 if i % 197 == 0 else 8192 if i % 3 == 0 else 0)
        # Subagent transcripts must never enter the top-level scan.
        nested = self.configs[0] / "projects/subagents/nested"
        nested.mkdir(parents=True)
        (nested / (str(uuid.uuid4()) + ".jsonl")).write_text("{}\n")
        self.open_bridge()
        timings = []
        original_open = Path.open
        reads = []

        def record_open(path, *args, **kwargs):
            if path.suffix == ".jsonl":
                reads.append(path)
            return original_open(path, *args, **kwargs)

        for index in range(2):
            started = time.perf_counter()
            reads.clear()
            with mock.patch.object(Path, "open", record_open):
                code, page, cursor = self.request("/sessions?backend=claude")
            timings.append(time.perf_counter() - started)
            self.assertEqual(len(reads), 200 if index == 0 else 0,
                             "A warm HTTP page must reuse cached transcript metadata")
            self.assertEqual(code, 200)
            self.assertEqual(len(page), 200)  # 4 accounts x 50
            self.assertIsNone(cursor)
        self.assertLess(max(timings), 15)  # Hang guard; opens and metadata rows enforce the budget.
        with self.bridge.lock:
            self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM claude_metadata").fetchone()[0], 200)
        self.stop_bridge()
        self.open_bridge()
        def no_transcript_read(path, *args, **kwargs):
            if path.suffix == ".jsonl":
                raise AssertionError("Restart read transcript instead of SQLite")
            return original_open(path, *args, **kwargs)
        with mock.patch.object(Path, "open", no_transcript_read):
            started = time.perf_counter()
            self.assertEqual(len(self.request("/sessions?backend=claude")[1]), 200)
            restarted = time.perf_counter() - started
        self.assertLess(restarted, 15)
        with self.bridge.lock:
            self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM claude_metadata").fetchone()[0], 200)
        oldest_account = next(aid for aid, account in self.bridge.accounts.items()
                              if account["configDir"] == str(self.configs[3].resolve()))
        self.assertEqual(len(self.bridge.messages(oldest_account + ":" + str(uuid.UUID(int=10000)), 100, None)), 1)
        print("10k HTTP /sessions: cold=%.3fs warm=%.3fs restart=%.3fs (800 metadata rows)" %
              (*timings, restarted))

    def test_restart_migrates_managed_uuid_and_keeps_history_and_idempotency(self):
        legacy = rc.Bridge("fixture", state=self.work / "state", projects=self.configs[0] / "projects",
                           binary=str(self.fake), agy_binary=False)
        try:
            session = legacy.create({"backend": "claude", "directory": str(self.work)})
            legacy.prompt(session["id"], {"id": "durable", "text": "pong"})
            wait_for(lambda: legacy.runtimes[session["id"]].status == "idle")
        finally:
            legacy.close()
        self.open_bridge()
        updated = self.bridge.sessions("claude")[0]
        self.assertEqual(updated["nativeId"], session["id"])
        self.assertNotEqual(updated["id"], session["id"])
        self.assertTrue(self.bridge.prompt(updated["id"], {"id": "durable", "text": "pong"})["duplicate"])
        self.assertEqual(self.bridge.messages(updated["id"], 100, None)[0]["id"], "durable")

    def test_old_transcript_with_process_hint_and_bounded_invalid_metadata(self):
        sid = str(uuid.uuid4())
        self.transcript(self.configs[0], sid, age=900)
        self.open_bridge()
        processes = {123: {"ppid": 1, "started": int(time.time()), "backend": "claude",
                           "nativeId": sid, "headless": True}}
        with mock.patch.object(rc, "process_snapshot", return_value=processes):
            page = self.bridge.sessions("claude")
            self.assertEqual(page[0]["status"], "active")
        self.assertEqual(self.bridge.session(page[0]["id"])["status"], "active")
        project = next((self.configs[0] / "projects").iterdir())
        for i in range(25):
            path = project / (str(uuid.uuid4()) + ".jsonl")
            path.write_text('{"unfinished":')
        self.bridge.scan_at = None
        self.bridge.refresh_snapshot(True)
        files = self.bridge.file_accounts[self.bridge.default_account]
        with mock.patch.object(files, "metadata", wraps=files.metadata) as read:
            first, cursor = self.bridge.session_page("claude", limit=3)
            self.assertEqual(read.call_count, 3)
            self.assertEqual(first, [])
            self.assertIsNone(cursor)

    def test_list_keeps_fifty_newest_per_account_while_cleanup_pages_everything(self):
        for config in self.configs[:2]:
            for i in range(60):
                self.transcript(config, str(uuid.uuid4()), age=1000 + i)
        self.open_bridge()
        rows, cursor = self.bridge.session_page("claude", limit=200, archived=None)
        self.assertIsNone(cursor)
        counts = {}
        for row in rows:
            counts[row["account"]] = counts.get(row["account"], 0) + 1
        self.assertEqual(sorted(counts.values()), [50, 50])
        seen, cursor = set(), None
        while True:
            page, cursor = self.bridge._session_page("claude", limit=40, before=cursor, archived=None)
            seen.update(row["id"] for row in page)
            if cursor is None:
                break
        self.assertEqual(len(seen), 120)

    def test_equal_mtime_across_projects_has_no_missing_or_duplicate_page(self):
        for i in range(9):
            path = self.transcript(self.configs[0], str(uuid.UUID(int=i + 1)), directory=str(self.work / str(9 - i)))
            os.utime(path, (1700000000, 1700000000))
        self.open_bridge()
        seen, cursor = set(), None
        while True:
            page, cursor = self.bridge._session_page("claude", limit=2, before=cursor)
            self.assertFalse(seen.intersection(row["id"] for row in page))
            seen.update(row["id"] for row in page)
            if cursor is None:
                break
        self.assertEqual(len(seen), 9)

    def classified_transcript(self, rows, entrypoint="cli", sid=None, age=600):
        sid = sid or str(uuid.uuid4())
        path = self.transcript(self.configs[0], sid, age=age)
        header = {"type": "user", "uuid": "fixture-user", "cwd": str(self.work),
                  "entrypoint": entrypoint, "message": {"content": "Fixture"}}
        path.write_text("".join(json.dumps(row) + "\n" for row in [header, *rows]))
        modified = time.time() - age
        os.utime(path, (modified, modified))
        return sid, path

    def test_origins_prioritize_app_sessions_and_prompts_over_sdk_cli_after_restart(self):
        self.open_bridge()
        for entrypoint, expected in (("cli", "terminal"), ("claude-desktop", "desktop"),
                                     ("sdk-cli", "workflow"), (None, "terminal"), ("other", "terminal")):
            sid, _ = self.classified_transcript([], entrypoint)
            wire_id = self.bridge.default_account + ":" + sid
            self.assertEqual(self.bridge.session(wire_id)["origin"], expected)
        created = self.bridge.create({"backend": "claude", "directory": str(self.work)})
        self.classified_transcript([], "sdk-cli", sid=created["nativeId"])
        sid, _ = self.classified_transcript([], "sdk-cli")
        prompted = self.bridge.default_account + ":" + sid
        with self.bridge.lock:
            # A durable prompt alone must identify app interaction too.
            self.bridge.db.execute("INSERT INTO prompts VALUES (?,?,?,?)", (prompted, "p", "digest", "uuid"))
            self.bridge.db.commit()
        self.stop_bridge()
        self.open_bridge()
        rows = {row["id"]: row for row in self.bridge.sessions("claude")}
        for sid in (created["id"], prompted):
            self.assertEqual(rows[sid]["origin"], "app")
            self.assertEqual(self.bridge.session(sid)["origin"], "app")
        # Taking over an external SDK session changes its origin immediately.
        external = next(row for row in rows.values() if row["origin"] == "workflow")
        self.bridge.prompt(external["id"], {"id": "takeover", "text": "pong"})
        wait_for(lambda: self.bridge.runtimes[external["id"]].status == "idle")
        self.assertEqual(self.bridge.session(external["id"])["origin"], "app")

    def test_last_turn_classification_uses_bounded_metadata_and_tolerates_missing_fields(self):
        answer = {"type": "assistant", "message": {"content": [{"type": "text", "text": "Fixture answer"}],
                                                    "stop_reason": "end_turn"}}
        tool = {"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t"}]}}
        result = {"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t"}]}}
        cases = [([answer], "finished"), ([tool], "stopped"),
                 ([tool, result], "idle"), ([tool, result, answer], "finished"),
                 ([answer, {"type": "assistant", "isApiErrorMessage": True, "message": {}}], "stopped"),
                 ([answer, {"type": "assistant", "isApiErrorMessage": True, "message": None}], "stopped"),
                 ([answer, {"type": "system", "subtype": "interrupt"}], "stopped"),
                 ([answer, {"type": "user", "message": {"content": "[Request interrupted by user]"}}], "stopped"),
                 ([answer, {"type": "user", "message": {"content": "Next turn"}}], "idle"),
                 ([answer, {"type": "progress"}], "finished"),
                 ([{"type": "assistant", "message": {"content": [{"type": "thinking"}]}}], "idle"),
                 ([{}, {"type": "assistant", "message": None}], "idle")]
        self.open_bridge()
        for rows, expected in cases:
            with self.subTest(expected=expected, rows=rows):
                sid, _ = self.classified_transcript(rows)
                value = self.bridge.session(self.bridge.default_account + ":" + sid)
                self.assertEqual(value["state"], expected)
        sid, path = self.classified_transcript([answer, {"type": "progress", "data": "x" * 50000}])
        # An answer only in the head is not evidence about the unknown tail.
        self.assertEqual(self.bridge.session(self.bridge.default_account + ":" + sid)["state"], "idle")
        with path.open("a") as stream:
            stream.write(json.dumps(answer) + "\n")
        modified = time.time() - 600
        os.utime(path, (modified, modified))
        files = self.bridge.files
        original_open, reads = Path.open, []
        def bounded_open(target, *args, **kwargs):
            stream = original_open(target, *args, **kwargs)
            if target == path:
                reads.append(stream)
                original_read = stream.read
                def read(size=-1):
                    self.assertGreaterEqual(size, 0)
                    self.assertLessEqual(size, 16384)
                    return original_read(size)
                stream.read = read
            return stream
        with mock.patch.object(Path, "open", bounded_open):
            self.assertEqual(files.find(sid)[0]["state"], "finished")
        self.assertEqual(len(reads), 1)

    def test_live_busy_waiting_finish_interrupt_and_error_states_are_durable(self):
        self.open_bridge()
        session = self.bridge.create({"backend": "claude", "directory": str(self.work)})
        sid = session["id"]
        self.assertEqual(session["state"], "idle")
        self.bridge.prompt(sid, {"id": "permission", "text": "permission"})
        wait_for(self.bridge.permissions)
        self.assertEqual(self.bridge.sessions("claude")[0]["state"], "waiting")
        request = self.bridge.permissions()[0]
        self.bridge.reply(request["id"], {"decision": "once"})
        wait_for(lambda: self.bridge.runtimes[sid].status == "idle")
        self.assertEqual(self.bridge.session(sid)["state"], "finished")
        self.bridge.prompt(sid, {"id": "wait", "text": "wait"})
        self.assertEqual(self.bridge.session(sid)["state"], "running")
        self.bridge.interrupt(sid)
        wait_for(lambda: self.bridge.session(sid)["state"] == "stopped",
                 description="interrupted session lookup to observe the exited process")
        self.assertEqual(self.bridge.session(sid)["state"], "stopped")
        self.stop_bridge()
        self.open_bridge()
        self.assertEqual(self.bridge.sessions("claude")[0]["state"], "stopped")
        self.bridge.prompt(sid, {"id": "crash", "text": "crash"})
        wait_for(lambda: self.bridge.runtimes[sid].status == "error")
        self.assertEqual(self.bridge.session(sid)["state"], "stopped")
        self.stop_bridge()
        self.open_bridge()
        self.assertEqual(self.bridge.sessions("claude")[0]["state"], "stopped")

    def test_runtime_orphan_tool_and_api_error_remain_stopped_without_native_history(self):
        self.open_bridge()
        session = self.bridge.create({"backend": "claude", "directory": str(self.work)})
        sid = session["id"]
        self.bridge.prompt(sid, {"id": "first", "text": "pong"})
        wait_for(lambda: self.bridge.runtimes[sid].status == "idle")
        runtime = self.bridge.runtimes[sid]
        with self.bridge.lock:
            runtime.begin()
            runtime.consume({"type": "assistant", "message": {"id": "orphan", "content": [
                {"type": "tool_use", "id": "t", "name": "Read", "input": {}}]}})
            runtime.finish()
            self.assertEqual(self.bridge.session(sid)["state"], "stopped")
            runtime.begin()
            runtime.consume({"type": "assistant", "isApiErrorMessage": True, "message": {}})
            self.assertEqual(self.bridge.session(sid)["state"], "stopped")

    def test_active_hint_wins_and_old_metadata_cache_is_upgraded_once(self):
        sid, path = self.classified_transcript([], "sdk-cli", age=1)
        self.open_bridge()
        value = self.bridge.sessions("claude")[0]
        self.assertEqual((value["origin"], value["state"]), ("workflow", "running"))
        with self.bridge.lock:
            raw = self.bridge.db.execute("SELECT value FROM claude_metadata WHERE path=?", (str(path),)).fetchone()[0]
            legacy = json.loads(raw)
            legacy.pop("origin")
            legacy.pop("state")
            self.bridge.db.execute("UPDATE claude_metadata SET value=? WHERE path=?", (json.dumps(legacy), str(path)))
            self.bridge.db.commit()
        self.stop_bridge()
        self.open_bridge()
        self.assertEqual(self.bridge.sessions("claude")[0]["origin"], "workflow")
        self.stop_bridge()
        self.open_bridge()
        with mock.patch.object(Path, "open", side_effect=AssertionError("Unexpected transcript read")):
            self.assertEqual(self.bridge.sessions("claude")[0]["state"], "running")

    def test_antigravity_classifies_only_available_summary_metadata_without_history(self):
        self.open_bridge()
        rows = [{"sessionId": "unknown", "cwd": str(self.work)},
                {"sessionId": "bg", "cwd": str(self.work), "origin": "background", "state": "finished"},
                {"sessionId": "live", "cwd": str(self.work), "status": "active"},
                {"sessionId": "wait", "cwd": str(self.work), "state": "waiting"}]
        self.bridge.agy.native = rows
        with mock.patch.object(
                self.bridge.agy, "history", side_effect=AssertionError("List loaded history")):
            result = {row["id"]: row for row in self.bridge.sessions("antigravity")}
        self.assertEqual((result["agy:unknown"]["origin"], result["agy:unknown"]["state"]), ("terminal", "idle"))
        self.assertEqual((result["agy:bg"]["origin"], result["agy:bg"]["state"]), ("background", "finished"))
        self.assertEqual(result["agy:live"]["state"], "running")
        self.assertEqual(result["agy:wait"]["state"], "waiting")


if __name__ == "__main__":
    unittest.main()
