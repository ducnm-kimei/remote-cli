"""Official state discovery in synthetic config roots; no real credentials/CLI."""
import json
import io
import os
from pathlib import Path
import subprocess
import sys
import threading
import time
import unittest
import uuid
from unittest import mock

from test_bridge import rc, wait_for
import test_multi_account as accounts


class OfficialStateTest(unittest.TestCase):
    open_bridge = accounts.MultiAccountTest.open_bridge
    stop_bridge = accounts.MultiAccountTest.stop_bridge
    transcript = accounts.MultiAccountTest.transcript
    request = accounts.MultiAccountTest.request

    def setUp(self):
        accounts.MultiAccountTest.setUp(self)
        # Sleeper cleanups run before HOME removal: startup can still write cache.
        self.addCleanup(self.temp.cleanup)

    def tearDown(self):
        self.stop_bridge()

    def current(self, sid):
        self.bridge.single_at.clear()
        return self.bridge.session(sid)

    def test_projection_rejects_malformed_ignored_values_without_decoding_output(self):
        for text in ('{"state":"done","output":invalid}',
                     '{"state":"done","output":[1,]}',
                     '{"state":"done","output":{"x":}}',
                     '{"state":"done","output":"\\q"}',
                     '{"state":"done","output":01}',
                     '{"state":"done",}',
                     '{"state":"done","state":"blocked"}'):
            with self.subTest(text=text), self.assertRaises(ValueError):
                rc.projected_json(io.StringIO(text), {"state"})
        value = rc.projected_json(io.StringIO('{"state":"done","output":{"x":[null,true,false,1.2e3,"\\u0061"]}}'), {"state"})
        self.assertEqual(value, {"state": "done"})

    def registry(self, config, sid, pid, started, status="busy"):
        directory = config / "sessions"
        directory.mkdir(exist_ok=True)
        path = directory / (str(pid) + ".json")
        path.write_text(json.dumps({"sessionId": sid, "pid": pid, "procStart": started,
                                    "kind": "interactive", "status": status, "cwd": str(self.work)}))
        return path

    def sleeper(self):
        child = subprocess.Popen([sys.executable, "-c", "import sys; sys.stdin.read()"],
                                 cwd=self.work, stdin=subprocess.PIPE)
        def stop():
            child.stdin.close()
            try:
                child.wait(timeout=20)
            finally:
                if child.poll() is None:
                    child.kill()
                    child.wait(timeout=20)
        self.addCleanup(stop)
        return child, rc.process_started(child.pid)

    def test_alive_idle_busy_dead_and_reused_pid_across_accounts(self):
        child, started = self.sleeper()
        sid = str(uuid.uuid4())
        for config in self.configs:
            self.transcript(config, sid, age=600)
            (config / "sessions").mkdir()
        path = self.registry(self.configs[0], sid, child.pid, started * 1000)
        self.registry(self.configs[1], sid, child.pid, started - 60)
        # A pid which has exited cannot count even if its lstart was once valid.
        dead = subprocess.Popen(["sleep", "0"], cwd=self.work)
        dead.wait(timeout=3)
        self.registry(self.configs[2], sid, dead.pid, started)
        self.open_bridge()
        values = {s["accountLabel"]: s for s in self.bridge.sessions("claude")}
        live = values[".claude"]
        self.assertEqual((live["state"], live["liveOnTerminal"], live["liveKind"]), ("running", True, "interactive"))
        self.assertTrue(all(not row["liveOnTerminal"] and row["state"] == "idle"
                            for name, row in values.items() if name != ".claude"))
        self.assertTrue(self.bridge.session(live["id"])["liveOnTerminal"])
        with self.assertRaises(rc.ApiError) as error:
            self.bridge.prompt(live["id"], {"id": "unconfirmed", "text": "fixture"})
        self.assertEqual(error.exception.code, "terminal_busy")
        directory_mtime = path.parent.stat().st_mtime_ns
        self.registry(self.configs[0], sid, child.pid, started, "idle")
        self.assertEqual(path.parent.stat().st_mtime_ns, directory_mtime)
        value = self.current(live["id"])
        self.assertEqual((value["state"], value["status"], value["liveOnTerminal"]), ("idle", "idle", True))
        # Idle but live still needs takeover confirmation.
        with self.assertRaises(rc.ApiError):
            self.bridge.prompt(live["id"], {"id": "unconfirmed", "text": "fixture"})
        child.terminate()
        child.wait(timeout=3)
        value = self.current(live["id"])
        self.assertFalse(value["liveOnTerminal"])
        # The short handoff grace period preserves running until it expires.
        self.bridge.missing_since[live["id"]] = rc.time.monotonic() - 8
        value = self.current(live["id"])
        self.assertNotEqual(value["status"], "active")

    def test_recent_unfinished_fallback_is_independent_of_registry_availability(self):
        sid = str(uuid.uuid4())
        self.transcript(self.configs[0], sid, age=0)
        self.open_bridge()
        self.assertEqual(self.bridge.sessions("claude")[0]["state"], "running")
        signals = self.bridge.claude_signals[self.bridge.default_account]
        with mock.patch.object(signals, "directory", side_effect=PermissionError):
            self.assertEqual(self.bridge.sessions("claude")[0]["status"], "active")
        (self.configs[0] / "sessions").mkdir()
        self.bridge.scan_at = None
        self.assertEqual(self.bridge.sessions("claude")[0]["state"], "running")

    def test_info_reports_snapshot_mismatches_without_rescanning_or_reprobing_auth(self):
        child, started = self.sleeper()
        sid = str(uuid.uuid4())
        paths = [self.registry(config, sid, child.pid, started - 60) for config in self.configs[:2]]
        self.open_bridge()
        self.assertEqual(self.request("/info")[1]["diagnostics"]["claudeProcStartMismatches"], 0)
        cached_at = self.bridge.info_at
        for remaining in (2, 1, 0):
            self.bridge.scan_at = None
            # Task 158 caches identical pages: ask for a fresh one to rescan.
            self.request("/sessions?backend=claude&refresh=1")
            with mock.patch.object(rc.ClaudeSignals, "snapshot", side_effect=AssertionError("Info rescanned registry")), mock.patch.object(
                    self.bridge.credentials, "status", side_effect=AssertionError("Info bypassed auth cache")):
                for endpoint in ("/info", "/info?auth=false"):
                    code, info, _ = self.request(endpoint)
                    self.assertEqual(code, 200)
                    self.assertEqual(info["diagnostics"]["claudeProcStartMismatches"], remaining)
                    self.assertEqual(self.bridge.info_at, cached_at)
            if remaining == 2:
                self.registry(self.configs[0], sid, child.pid, started)
            elif remaining == 1:
                paths[1].unlink()

    def job(self, name, sid=None, **fields):
        directory = self.configs[0] / "jobs" / name
        directory.mkdir(parents=True, exist_ok=True)
        if sid:
            fields["sessionId"] = sid
        path = directory / "state.json"
        path.write_text(json.dumps(fields))
        return path

    def test_jobs_link_only_explicit_ids_redact_and_do_not_decode_outputs(self):
        sid = str(uuid.uuid4())
        transcript = self.transcript(self.configs[0], sid, age=0)
        (self.configs[0] / "sessions").mkdir()
        self.open_bridge()
        wire = self.bridge.default_account + ":" + sid
        marker = uuid.uuid4().hex + uuid.uuid4().hex
        for state, expected in (("done", "running"), ("stopped", "stopped"), ("blocked", "waiting")):
            self.job("linked", sid, state=state, detail="Review", tokens={"output": marker})
            self.assertEqual(self.current(wire)["state"], expected)
        self.job("linked", state="busy", linkScanPath=str(transcript),
                 needs="Review https://example.test/" + marker + " token=" + marker + " " + "x" * 300)
        value = self.current(wire)
        self.assertEqual(value["state"], "waiting")
        self.assertLessEqual(len(value["waitingFor"]), 200)
        self.assertNotIn(marker, json.dumps(value))
        self.assertNotIn("https://", value["waitingFor"])
        self.assertIn("[đã che]", value["waitingFor"])
        self.job("linked", sid, state="blocked", needs="Cần bạn kiểm tra tác vụ và xác nhận. " * 12)
        self.assertEqual(len(self.current(wire)["waitingFor"]), 200)
        self.job("linked", sid, state=["malformed"])
        self.assertEqual(self.current(wire)["state"], "running")
        # A job without an explicit link cannot change any session.
        self.job("linked", state="done")
        self.job("unlinked", state="blocked", detail="Review")
        self.assertEqual(self.current(wire)["state"], "running")
        decoded = []
        original = rc.json.loads
        def loads(text, *args, **kwargs):
            decoded.append(text)
            return original(text, *args, **kwargs)
        self.job("linked", sid, state="done", output=marker, tokens=marker)
        with mock.patch.object(rc.json, "loads", side_effect=loads):
            self.bridge.claude_signals[self.bridge.default_account].snapshot()
        self.assertFalse(any(marker in str(text) for text in decoded))

    def test_done_job_requires_a_successfully_completed_transcript(self):
        sid = str(uuid.uuid4())
        transcript = self.transcript(self.configs[0], sid, age=0)
        self.job("linked", sid, state="done")
        self.open_bridge()
        wire = self.bridge.default_account + ":" + sid
        value = self.current(wire)
        self.assertEqual(value["state"], "running")
        self.assertFalse(value["turnEnded"])
        with transcript.open("a") as stream:
            stream.write('{"type":"result","subtype":"success"}\n')
        value = self.current(wire)
        self.assertEqual((value["state"], value["status"]), ("finished", "idle"))
        self.assertTrue(value["turnEnded"])

    def test_key_never_opened_and_symlinks_cannot_escape_config(self):
        child, started = self.sleeper()
        sid = str(uuid.uuid4())
        self.transcript(self.configs[0], sid)
        registry = self.registry(self.configs[0], sid, child.pid, started)
        marker = uuid.uuid4().hex
        registry.with_suffix(".fixture.key").write_text(json.dumps({"peerToken": marker}))
        outside = self.work / "outside"
        outside.mkdir()
        (outside / "state.json").write_text('{"state":"blocked"}')
        (self.configs[0] / "jobs").mkdir()
        (self.configs[0] / "jobs/escape").symlink_to(outside, target_is_directory=True)
        (self.configs[0] / "sessions/123.json").symlink_to(outside / "state.json")
        real_open = os.open
        def guarded(path, *args, **kwargs):
            self.assertFalse(str(path).endswith(".key"))
            self.assertFalse(str(path).startswith(str(outside)))
            return real_open(path, *args, **kwargs)
        self.open_bridge()
        with mock.patch.object(rc.os, "open", side_effect=guarded):
            response = self.bridge.sessions("claude")
        self.assertTrue(response[0]["liveOnTerminal"])
        self.assertNotIn(marker, json.dumps(response))
        for path in (self.work / "state").glob("*.log*"):
            self.assertNotIn(marker, path.read_text())

    def test_directory_index_cached_but_in_place_changes_observed(self):
        child, started = self.sleeper()
        sid = str(uuid.uuid4())
        self.registry(self.configs[0], sid, child.pid, started)
        signals = rc.ClaudeSignals(self.configs[0])
        with mock.patch.object(rc.os, "listdir", wraps=os.listdir) as scan:
            self.assertTrue(signals.snapshot()[1][sid]["liveOnTerminal"])
            signals.snapshot()
            self.assertEqual(scan.call_count, 1)
            self.registry(self.configs[0], sid, child.pid, started, "idle")
            self.assertEqual(signals.snapshot()[1][sid]["state"], "idle")
            self.assertEqual(scan.call_count, 1)

    def test_live_session_without_first_transcript_is_discoverable(self):
        child, started = self.sleeper()
        sid = str(uuid.uuid4())
        self.registry(self.configs[0], sid, child.pid, started)
        self.open_bridge()
        page = self.bridge.sessions("claude")
        self.assertEqual(len(page), 1)
        self.assertEqual((page[0]["nativeId"], page[0]["state"]), (sid, "running"))
        value = self.bridge.session(page[0]["id"])
        self.assertTrue(value["liveOnTerminal"])
        self.assertFalse(value["needsRecovery"])
        self.assertEqual(self.bridge.messages(page[0]["id"], 100, None), [])


class AgyOfficialStateTest(unittest.TestCase):
    def test_reading_aged_cache_never_starts_background_cli_probe(self):
        adapter = rc.AntigravityAdapter(mock.Mock(), "fixture-agy", {})
        with mock.patch.object(adapter, "conversation_statuses") as cold_probe:
            self.assertEqual(adapter.cached_statuses(), {})
            cold_probe.assert_not_called()
        sid = str(uuid.uuid4())
        adapter.status_rows = {sid: "active"}
        adapter.status_at = rc.time.monotonic() - 4
        with mock.patch.object(adapter, "conversation_statuses") as probe:
            self.assertEqual(adapter.cached_statuses(), {sid: "active"})
            probe.assert_not_called()

    def test_fake_binary_active_idle_and_invalid_format(self):
        fixture = accounts.MultiAccountTest()
        fixture.setUp()
        try:
            fixture.open_bridge()
            adapter = fixture.bridge.agy
            binary = fixture.work / "agy-status"
            binary.write_text("#!" + sys.executable + "\nimport os\n"
                              "print('ID                                    STATUS  SIZE  MODIFIED  TITLE')\n"
                              "print(os.environ['FIXTURE_UUID'] + '  ' + os.environ['FIXTURE_STATUS'].ljust(8) + '1     now       Fixture')\n")
            binary.chmod(0o700)
            adapter.binary = str(binary)
            sid = str(uuid.uuid4())
            with mock.patch.object(adapter, "profile"), mock.patch.object(adapter, "login_status", return_value=True):
                for status in ("active", "idle", "unknown"):
                    adapter.base_env = dict(os.environ, FIXTURE_UUID=sid, FIXTURE_STATUS=status)
                    adapter.status_at = None
                    result = adapter.conversation_statuses()
                    self.assertEqual(result, {sid: status} if status != "unknown" else {})
        finally:
            fixture.tearDown()

    def test_table_columns_do_not_confuse_title_with_status(self):
        sid = str(uuid.uuid4())
        header = "ID                                    STATUS  SIZE  MODIFIED             TITLE"
        row = sid + "  active  123   2026-12-06 10:00:00  idle is a title"
        self.assertEqual(rc.AntigravityAdapter.parse_status_table(header + "\n" + row), {sid: "active"})
        self.assertEqual(rc.AntigravityAdapter.parse_status_table(header + "\n" + row.replace("active", "idle  ")), {sid: "idle"})
        self.assertIsNone(rc.AntigravityAdapter.parse_status_table("Unknown format"))
        self.assertIsNone(rc.AntigravityAdapter.parse_status_table(header + "\n" + sid + " active  123"))

    def test_cache_timeout_environment_and_logged_out_guard_outside_bridge_lock(self):
        with mock.patch.object(rc.AntigravityAdapter, "profile"):
            credentials = mock.Mock()
            credentials.environment.return_value = {"FIXTURE_ENV": "selected"}
            bridge = mock.Mock(credentials=credentials, state=Path(__file__).parent, agy_accounts=None)
            adapter = rc.AntigravityAdapter(bridge, "fixture-agy", {"BASE": "fixture"})
            sid = str(uuid.uuid4())
            output = "ID                                    STATUS  SIZE  MODIFIED  TITLE\n" + sid + "  active  1     now       Fixture"
            with mock.patch.object(adapter, "login_status", return_value=True), mock.patch.object(
                    rc.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, output, "")) as run:
                self.assertEqual(adapter.conversation_statuses(), {sid: "active"})
                adapter.conversation_statuses()
                self.assertEqual(run.call_count, 1)
                self.assertEqual(run.call_args.args[0], ["fixture-agy", "conversations", "list", "--limit", "0"])
                self.assertLessEqual(run.call_args.kwargs["timeout"], 5)
                self.assertEqual(run.call_args.kwargs["env"], {"FIXTURE_ENV": "selected"})
            for login in (False, None):
                adapter.status_at = None
                with mock.patch.object(adapter, "login_status", return_value=login), mock.patch.object(rc.subprocess, "run") as run:
                    self.assertEqual(adapter.conversation_statuses(), {})
                    run.assert_not_called()
            adapter.status_at = None
            with mock.patch.object(adapter, "login_status", return_value=True), mock.patch.object(
                    rc.subprocess, "run", side_effect=subprocess.TimeoutExpired("fixture", 3)):
                self.assertEqual(adapter.conversation_statuses(), {})

    def test_background_status_probe_does_not_block_sessions_or_common_lock(self):
        fixture = accounts.MultiAccountTest()
        fixture.setUp()
        try:
            fixture.open_bridge()
            bridge = fixture.bridge
            adapter = bridge.agy
            sid = str(uuid.uuid4())
            native = {"sessionId": sid, "cwd": str(fixture.work), "title": "Fixture"}
            adapter.native = [native]
            adapter.status_rows, adapter.status_at = {sid: "active"}, time.monotonic() - 4
            output = "ID                                    STATUS  SIZE  MODIFIED  TITLE\n" + sid + "  active  1     now       Fixture"
            entered, release = threading.Event(), threading.Event()
            def command(*args, **kwargs):
                if args and args[0] and args[0][0] == "ps":
                    return subprocess.CompletedProcess([], 0, "", "")  # The scan is not the probe under test.
                entered.set()
                if not release.wait(20):
                    raise AssertionError("Agy status probe was not released")
                return subprocess.CompletedProcess([], 0, output, "")
            adapter.binary = "fixture-agy"
            with mock.patch.object(adapter, "profile"), mock.patch.object(adapter, "login_status", return_value=True), mock.patch.object(
                    rc.subprocess, "run", side_effect=command):
                worker = threading.Thread(target=adapter.conversation_statuses)
                worker.start()
                try:
                    self.assertTrue(entered.wait(20), "Agy status probe did not start")
                    # The request path serves the cached native/status snapshot and
                    # must not queue behind the CLI probe or hold the common lock.
                    result = bridge.sessions("antigravity")
                    self.assertTrue(bridge.lock.acquire(timeout=5), "Agy status probe held the common lock")
                    bridge.lock.release()
                    self.assertEqual((result[0]["state"], result[0]["liveOnTerminal"]), ("running", True))
                finally:
                    release.set()
                worker.join(20)
                self.assertFalse(worker.is_alive())
        finally:
            fixture.tearDown()


if __name__ == "__main__":
    unittest.main()
