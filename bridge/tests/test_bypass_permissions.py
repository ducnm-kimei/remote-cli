"""191: one bridge switch that runs every session and child CLI without prompts."""
import json
import os
from pathlib import Path
import stat
import sys
import threading
import time
import types
import unittest
from unittest import mock
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit

import test_bridge as bridge_tests
import test_antigravity as agy_tests
import test_codex_sessions as codex_tests

rc = bridge_tests.rc
wait_for = bridge_tests.wait_for

SKIP = "--dangerously-skip-permissions"
CODEX = "--dangerously-bypass-approvals-and-sandbox"


class Switch:
    def switch(self, enabled):
        status, value = self.request("POST", "/bypass-permissions", {"enabled": enabled})
        self.assertEqual((status, value), (200, {"enabled": enabled}))


class BypassApiAndClaudeTest(Switch, unittest.TestCase):
    setUp = bridge_tests.BridgeTest.setUp
    tearDown = bridge_tests.BridgeTest.tearDown
    request = bridge_tests.BridgeTest.request
    create = bridge_tests.BridgeTest.create
    prompt = bridge_tests.BridgeTest.prompt
    idle = bridge_tests.BridgeTest.idle

    def test_api_default_persistence_and_validation(self):
        self.assertIs(self.request("GET", "/info")[1]["bypassPermissions"], False)
        self.assertEqual(self.request("POST", "/bypass-permissions", {"enabled": True}, auth=False)[0], 401)
        for body in ({}, {"enabled": 1}, {"enabled": "true"}, {"enabled": None}):
            status, value = self.request("POST", "/bypass-permissions", body)
            self.assertEqual((status, value["error"]["code"]), (400, "invalid_request"), body)
        self.switch(True)
        self.assertIs(self.request("GET", "/info")[1]["bypassPermissions"], True)
        path = self.state / rc.BYPASS_FILE
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        # What a restarted bridge and the --track-cli process read.
        self.assertTrue(rc.bypass_permissions_enabled(self.state))
        for damaged in ("", "{", "[]", '{"enabled": "yes"}'):
            path.write_text(damaged)
            self.assertFalse(rc.bypass_permissions_enabled(self.state), damaged)
        self.assertFalse(rc.bypass_permissions_enabled(self.state / "missing"))

    def run_turn(self, sid):
        status, value = self.prompt(sid)
        self.assertEqual(status, 202, value)
        self.idle(sid)

    def test_argv_follows_the_switch_and_idle_processes_are_replaced(self):
        sid = self.create()
        launched = []
        original = rc.subprocess.Popen

        def spy(command, *args, **kwargs):
            if "--permission-prompt-tool" in command:
                launched.append(command)
            return original(command, *args, **kwargs)

        with mock.patch.object(rc.subprocess, "Popen", side_effect=spy):
            self.run_turn(sid)
            self.assertNotIn("--permission-mode", launched[-1])
            self.switch(True)
            self.assertNotIn(sid, self.bridge.runtimes)
            self.run_turn(sid)
            position = launched[-1].index("--permission-mode")
            self.assertEqual(launched[-1][position + 1], "bypassPermissions")
            old = self.bridge.runtimes.get(sid)
            self.switch(False)
            self.assertNotIn(sid, self.bridge.runtimes)
            if old:
                self.assertIsNotNone(old.process.poll())
            self.run_turn(sid)
            self.assertNotIn("--permission-mode", launched[-1])
            with mock.patch.object(rc, "claude_bypass_refused", return_value=True):
                self.switch(True)
                self.run_turn(sid)
                self.assertNotIn("--permission-mode", launched[-1])

    def test_running_turn_is_kept_then_closed_once_idle(self):
        stopped = []
        runtime = types.SimpleNamespace(sid="claude:x:y", backend="claude", status="busy", stopping=False,
                                        turn_done=None, bypass=True, process=None,
                                        stop=lambda: stopped.append(True), last_used=time.monotonic())
        with mock.patch.object(self.bridge, "_stop_stuck_turns"):
            self.bridge.runtimes[runtime.sid] = runtime
            self.bridge.close_stale_runtimes()
            self.assertEqual(stopped, [])
            runtime.status = "idle"
            self.bridge.close_stale_runtimes()
            self.assertEqual(stopped, [True])
            self.assertNotIn(runtime.sid, self.bridge.runtimes)

    def test_requests_are_allowed_but_questions_wait(self):
        sid = self.create()
        self.bridge.runtimes[sid] = types.SimpleNamespace(
            sid=sid, backend="claude", status="busy", process=None, stop=lambda: None,
            turn_done=None, stopping=False, last_used=time.monotonic())
        self.addCleanup(self.bridge.runtimes.pop, sid, None)
        merge = {"tool_name": "Bash", "input": {"command": "git merge topic"}}
        results = []
        waiting = threading.Thread(target=lambda: results.append(self.bridge.approve(sid, merge)), daemon=True)
        waiting.start()
        wait_for(lambda: self.bridge.pending)
        events = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, events)
        self.switch(True)  # The request already waiting is approved at once.
        waiting.join(5)
        self.assertEqual(results[0]["behavior"], "allow")
        self.assertEqual(self.bridge.approve(sid, merge)["behavior"], "allow")
        kinds = []
        while not events.empty():
            kinds.append(events.get_nowait()["type"])
        self.assertIn("permission.automated", kinds)
        self.assertNotIn("permission.requested", kinds)
        question = {"tool_name": "AskUserQuestion", "input": {"questions": [
            {"question": "Tea?", "options": [{"label": "yes"}]}]}}
        asking = threading.Thread(target=self.bridge.approve, args=(sid, question), daemon=True)
        asking.start()
        wait_for(lambda: self.bridge.pending)
        self.bridge.sweep_automation()
        self.assertEqual(len(self.bridge.pending), 1)
        self.request("POST", "/permissions/" + next(iter(self.bridge.pending)) + "/reply", {"decision": "reject"})
        asking.join(5)
        self.assertFalse(asking.is_alive())


class BypassAgyTest(Switch, unittest.TestCase):
    setUp = agy_tests.AntigravityTest.setUp
    tearDown = agy_tests.AntigravityTest.tearDown
    start = agy_tests.AntigravityTest.start
    create = agy_tests.AntigravityTest.create
    wait_rows = agy_tests.AntigravityTest.wait_rows
    request = bridge_tests.BridgeTest.request
    prompt = bridge_tests.BridgeTest.prompt
    idle = bridge_tests.BridgeTest.idle

    def test_acp_argv(self):
        sid = self.create()
        self.switch(True)
        with mock.patch.object(self.bridge.agy, "login_status", return_value=True):
            self.assertEqual(self.prompt(sid)[0], 202)
        wait_for(lambda: (self.work / "agy-invocations.jsonl").exists() and SKIP in self.argv())
        self.assertNotIn("--settings", self.argv())

    def argv(self):
        rows = (self.work / "agy-invocations.jsonl").read_text().splitlines()
        return json.loads(rows[-1])["argv"]

    def test_headless_argv_without_settings_support(self):
        for enabled in (False, True):
            self.switch(enabled)
            self.bridge.agy.profile()
            sid = self.create()
            session = self.bridge.session(sid)
            with mock.patch.object(rc.AntigravityProcess, "launch"):
                command = rc.AntigravityProcess(self.bridge, session, None).command
            self.assertEqual(SKIP in command, enabled, command)
            self.assertEqual("--settings" in command, not enabled, command)
            self.bridge.agy.settings = False
            if enabled:
                self.bridge.agy.require_safe_permissions()
            else:
                self.assertRaises(rc.ApiError, self.bridge.agy.require_safe_permissions)
            self.bridge.agy.settings = True

    def test_permission_options(self):
        runtime = types.SimpleNamespace(native="n", sid="agy:x", stopping=False, status="busy", tools={},
                                        process=types.SimpleNamespace(poll=lambda: None))
        self.bridge.permission_seconds = 0.05

        def ask(kinds, tool="shell", value=None):
            return self.bridge.approve_agy(runtime, {"sessionId": "n",
                "toolCall": {"name": tool, "rawInput": value or {"command": "git merge topic"}},
                "options": [{"optionId": kind, "kind": kind, "name": kind} for kind in kinds]})["outcome"]

        self.switch(True)
        self.assertEqual(ask(["allow_always", "allow_once", "reject_once"])["optionId"], "allow_once")
        self.assertEqual(ask(["allow_always", "reject_once"])["optionId"], "allow_always")
        self.assertEqual(ask(["allow_once", "reject_once"], "ask_question")["optionId"], "reject_once")


class BypassCodexTest(Switch, unittest.TestCase):
    setUp = codex_tests.CodexSessionsTest.setUp
    tearDown = codex_tests.CodexSessionsTest.tearDown
    create = codex_tests.CodexSessionsTest.create
    request = bridge_tests.BridgeTest.request

    def sent(self, method):
        rows = [json.loads(line) for line in (self.state / "codex-audit.jsonl").read_text().splitlines()]
        return [row["params"] for row in rows if row.get("method") == method]

    def turn(self, sid):
        before = len(self.sent("turn/start"))
        status, value = self.request("POST", "/sessions/" + sid + "/prompt",
                                     {"id": "p%d" % before, "text": "pong"})
        self.assertEqual(status, 202, value)
        wait_for(lambda: self.bridge.runtimes[sid].status != "busy")
        return self.sent("turn/start")[-1]

    def test_params_follow_the_switch_and_drafts_are_rewritten(self):
        sid = self.create()
        start = self.sent("thread/start")[-1]
        self.assertEqual((start["approvalPolicy"], start["sandbox"]), ("untrusted", "workspace-write"))
        self.switch(True)
        turn = self.turn(sid)
        self.assertEqual((turn["approvalPolicy"], turn["sandboxPolicy"]), ("never", {"type": "dangerFullAccess"}))
        self.switch(False)
        turn = self.turn(sid)
        self.assertEqual((turn["approvalPolicy"], turn["sandboxPolicy"]["type"]), ("untrusted", "workspaceWrite"))
        resume = self.sent("thread/resume")[-1]
        self.assertEqual((resume["approvalPolicy"], resume["sandbox"]), ("untrusted", "workspace-write"))
        self.switch(True)
        self.create()
        start = self.sent("thread/start")[-1]
        self.assertEqual((start["approvalPolicy"], start["sandbox"]), ("never", "danger-full-access"))
        self.turn(sid)
        resume = self.sent("thread/resume")[-1]
        self.assertEqual((resume["approvalPolicy"], resume["sandbox"]), ("never", "danger-full-access"))

    def test_attached_thread_is_released_when_the_switch_changes(self):
        sid = self.create()
        self.turn(sid)
        self.bridge.attach_session(sid)
        self.assertIn(sid, self.bridge.codex.loaded)
        self.switch(True)
        self.assertNotIn(sid, self.bridge.codex.loaded)

    def test_read_only_config_is_overridden_but_managed_policy_is_not(self):
        (self.state / "codex-mode.txt").write_text("read-only")
        self.switch(True)
        self.create()
        self.assertEqual(self.sent("thread/start")[-1]["sandbox"], "danger-full-access")

    def test_managed_policy_keeps_the_restricted_sandbox(self):
        (self.state / "codex-mode.txt").write_text("managed-no-never")
        self.switch(True)
        sid = self.create()
        start = self.sent("thread/start")[-1]
        self.assertEqual((start["approvalPolicy"], start["sandbox"]), ("untrusted", "workspace-write"))
        self.assertEqual(self.turn(sid)["approvalPolicy"], "untrusted")

    def test_manual_requests_are_accepted(self):
        runtime = types.SimpleNamespace(sid="cdx:test", backend="codex", turn_id="turn", status="busy",
                                        stopping=False, directory="/workspace", items={}, emit=mock.Mock())
        adapter = object.__new__(rc.CodexAdapter)
        adapter.bridge, adapter.unsupported, adapter.loaded = self.bridge, False, {runtime.sid}
        adapter.external = lambda *args: (False, False, True)
        adapter.rpc = types.SimpleNamespace(write=mock.Mock(), closed=threading.Event())
        self.switch(True)
        with mock.patch.dict(self.bridge.runtimes, {runtime.sid: runtime}):
            for method, params, result in (
                    ("item/commandExecution/requestApproval", {"command": "git merge topic", "cwd": "/elsewhere"},
                     {"decision": "accept"}),
                    ("item/permissions/requestApproval", {"permissions": {"network": {"enabled": True}}},
                     {"permissions": {"network": {"enabled": True}}, "scope": "turn"})):
                adapter.request({"id": method, "method": method, "params": dict(
                    params, threadId="test", turnId="turn", itemId=method)})
                adapter.rpc.write.assert_called_with({"id": method, "result": result})
        self.assertEqual(self.bridge.pending, {})


class BypassOpenCodeTest(Switch, unittest.TestCase):
    tearDown = bridge_tests.BridgeTest.tearDown
    request = bridge_tests.BridgeTest.request

    def setUp(self):
        replies, asks = self.replies, self.asks = [], {}

        class Fake(BaseHTTPRequestHandler):
            def log_message(self, *args):
                pass

            def answer(self, value):
                raw = json.dumps(value).encode()
                self.send_response(200)
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self):
                url = urlsplit(self.path)
                if url.path == "/permission":
                    self.answer(asks.get(url.query, []))
                elif url.path == "/global/event":
                    self.send_response(503)
                    self.end_headers()
                else:
                    self.answer([])

            def do_POST(self):
                body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
                replies.append((urlsplit(self.path).path, body))
                self.answer(True)

        fake = ThreadingHTTPServer(("127.0.0.1", 0), Fake)
        threading.Thread(target=fake.serve_forever, daemon=True).start()
        self.addCleanup(fake.server_close)
        self.addCleanup(fake.shutdown)
        bridge_tests.BridgeTest.setUp(self)
        environment = mock.patch.dict(os.environ, {"RC_OPENCODE_URL": "http://127.0.0.1:%d" % fake.server_port})
        environment.start()
        self.addCleanup(environment.stop)

    def test_every_request_but_questions_is_replied_once(self):
        merge = {"id": "per_1", "sessionID": "ses_child", "permission": "bash",
                 "patterns": ["git merge topic"], "metadata": {}}
        question = {"id": "per_2", "sessionID": "ses_child", "permission": "question", "metadata": {}}
        self.assertEqual(self.bridge.process_opencode_permission(merge)["decision"], "ask")
        # Already waiting in a worktree without any automation flag.
        self.bridge.remember_opencode_session({"id": "ses_child", "directory": str(self.work)})
        self.asks["directory=" + rc.urlencode({"d": str(self.work)})[2:]] = [merge, question]
        self.switch(True)
        wait_for(lambda: self.replies)
        self.bridge.sweep_automation()
        self.assertEqual(self.replies, [("/permission/per_1/reply", {"reply": "once"})])
        self.assertEqual(self.bridge.process_opencode_permission(question)["decision"], "ask")


class BypassChildCliTest(unittest.TestCase):
    def args(self, name, *args):
        return rc.bypass_cli_args(name, list(args), "/fixture/" + name)

    def test_flags_per_cli(self):
        with mock.patch.object(rc, "claude_bypass_refused", return_value=False):
            for args in (["-p", "fix"], ["--model", "opus", "-p", "fix"], ["--bg", "fix"], ["--resume", "abc"], []):
                self.assertEqual(self.args("claude", *args), args + [SKIP])
            self.assertEqual(self.args("claude", "-p", "--", "--help"), ["-p", SKIP, "--", "--help"])
            for args in (["auth", "status"], ["mcp", "list"], ["config"], ["agents"], ["--version"], ["-v"],
                         ["--help"], ["--permission-mode", "plan", "-p"], ["--permission-mode=plan"], [SKIP]):
                self.assertEqual(self.args("claude", *args), args)
        with mock.patch.object(rc, "claude_bypass_refused", return_value=True):
            self.assertEqual(self.args("claude", "-p"), ["-p"])
        for args in (["exec", "fix"], ["fix the bug"], [], ["resume", "--last"], ["-m", "mcp", "exec", "x"],
                     ["exec", "resume", "id"]):
            self.assertEqual(self.args("codex", *args), args + [CODEX])
        for args in (["login"], ["mcp", "list"], ["app-server"], ["review"], ["-V"], ["--help"],
                     ["exec", "-a", "never"], ["-anever"], ["exec", "-s", "read-only"], ["--sandbox=read-only"],
                     ["exec", "--full-auto"], [CODEX]):
            self.assertEqual(self.args("codex", *args), args)
        for args in (["-p", "fix"], ["--conversation", "id"], []):
            self.assertEqual(self.args("agy", *args), [SKIP] + args)
        for args in (["models"], ["mcp", "list"], ["--version"], [SKIP]):
            self.assertEqual(self.args("agy", *args), args)

    def test_opencode_needs_binary_support(self):
        with mock.patch.object(rc.subprocess, "run",
                               return_value=types.SimpleNamespace(stdout="  --auto  Approve", stderr="")) as run:
            self.assertEqual(self.args("opencode", "run", "fix"), ["run", "fix", "--auto"])
            self.assertEqual(run.call_args.args[0], ["/fixture/opencode", "run", "--help"])
            self.assertEqual(self.args("opencode"), ["--auto"])
            for args in (["serve"], ["auth", "login"], ["models"], ["--version"], ["run", "--auto"]):
                self.assertEqual(self.args("opencode", *args), args)
        with mock.patch.object(rc.subprocess, "run",
                               return_value=types.SimpleNamespace(stdout="--autocompact", stderr="")):
            self.assertEqual(self.args("opencode", "run", "fix"), ["run", "fix"])

    def test_wrapper_needs_both_the_switch_and_a_parent(self):
        import tempfile
        with tempfile.TemporaryDirectory(dir=Path(__file__).parent) as temp:
            state = Path(temp)
            fake = state / "fake"
            fake.mkdir()
            (fake / "codex").write_text("#!" + sys.executable + "\nimport sys\nprint(' '.join(sys.argv[1:]))\n")
            (fake / "codex").chmod(0o700)
            base = {"PATH": str(fake) + os.pathsep + os.environ["PATH"], "HOME": str(state),
                    "RC_LINK_STATE": str(state)}
            command = [sys.executable, rc.__file__, "--track-cli", "codex", "--", "exec", "--json", "fix"]
            for enabled in (False, True):
                (state / rc.BYPASS_FILE).write_text(json.dumps({"enabled": enabled}))
                for parent in ({}, {"RC_OPENER": "claude:fixture:parent"}):
                    result = rc.subprocess.run(command, env=dict(base, **parent), capture_output=True,
                                               text=True, timeout=30)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(CODEX in result.stdout, bool(enabled and parent), (enabled, parent))


if __name__ == "__main__":
    unittest.main()
