"""167: transport fakes exercise the actual bridge policy without listeners."""
import io
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import threading
import types
import unittest
from unittest.mock import Mock, patch

from test_automation import rc, MergeParityTest  # Also run the shared 047 parser vectors.


class ServerAutomationTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=Path(__file__).parent)
        self.addCleanup(self.temp.cleanup)
        environment = patch.dict(os.environ, {"XDG_DATA_HOME": str(Path(self.temp.name) / "data"),
                                              "RC_OPENCODE_URL": "http://127.0.0.1:1"})
        environment.start()
        self.addCleanup(environment.stop)
        self.path = Path(self.temp.name) / "state.sqlite3"
        self.bridge = self.make_bridge()
        self.addCleanup(lambda: self.bridge.db.close())

    def make_bridge(self):
        bridge = object.__new__(rc.Bridge)
        bridge.lock = threading.RLock()
        bridge.db = sqlite3.connect(self.path, check_same_thread=False, factory=rc.BridgeConnection)
        bridge.db.executescript("""
            CREATE TABLE IF NOT EXISTS session_automation(id TEXT PRIMARY KEY, auto_access INTEGER, auto_merge INTEGER);
            CREATE TABLE IF NOT EXISTS opencode_automation_sent(session TEXT, request TEXT, PRIMARY KEY(session,request));
            CREATE TABLE IF NOT EXISTS opencode_automation_completed(session TEXT, request TEXT, PRIMARY KEY(session,request));
            CREATE TABLE IF NOT EXISTS opencode_automation_context(session TEXT PRIMARY KEY, directory TEXT);
        """)
        bridge.home = Path(self.temp.name)
        bridge.closed = threading.Event()
        self.parents = getattr(self, "parents", {})
        bridge.session_links = types.SimpleNamespace(tree_parent=self.parents.get, add=lambda parent, child: self.parents.update({child: parent}))
        bridge.session_id = lambda sid: sid
        bridge.pending, bridge.runtimes, bridge.always = {}, {}, set()
        bridge.bus, bridge.log = Mock(), Mock()
        bridge.permission_seconds = 0
        return bridge

    def flags(self, sid, access=True, merge=False):
        return self.bridge.set_automation(sid, {"autoAccess": access, "autoMerge": merge})

    def codex(self, sid="cdx:test"):
        bridge = self.bridge
        runtime = types.SimpleNamespace(sid=sid, turn_id="turn", status="busy", stopping=False,
                                        directory="/workspace", items={}, emit=Mock())
        bridge.runtimes[sid] = runtime
        adapter = object.__new__(rc.CodexAdapter)
        adapter.bridge, adapter.unsupported = bridge, False
        adapter.loaded = {sid}
        adapter.external = lambda *args: (False, False, True)
        adapter.rpc = types.SimpleNamespace(write=Mock(), closed=threading.Event())
        bridge.codex = adapter
        return adapter

    def codex_request(self, adapter, command="cat README.md", identity="rpc1"):
        adapter.request({"id": identity, "method": "item/commandExecution/requestApproval", "params": {
            "threadId": "test", "turnId": "turn", "itemId": identity,
            "command": command, "cwd": "/workspace"}})

    def test_each_cli_flags_manual_boundaries_and_session_isolation(self):
        for sid, backend in (("claude:default:test", "claude"), ("cdx:test", "codex"),
                             ("agy:test", "antigravity"), ("ses_test", "opencode")):
            with self.subTest(backend=backend):
                self.flags(sid)
                self.assertTrue(self.bridge.automation_allows(sid, backend, "bash", {"command": "cat file"}))
                self.assertFalse(self.bridge.automation_allows(sid + "other", backend, "bash", {"command": "cat file"}))
                for tool, values, reason in (
                    ("bash", {"command": "git merge topic"}, "Auto merge"),
                    ("AskUserQuestion", {}, "câu hỏi"),
                    ("login", {}, "đăng nhập"),
                    ("bash", {"command": "read -s password"}, "đăng nhập"),
                    ("bash", {"command": 'eval "$X"'}, "an toàn"),
                    ("bash", {}, "an toàn"),
                ):
                    decision = self.bridge.evaluate_automation({"session": {"backend": backend, "id": sid},
                                                               "tool": tool, "input": values})
                    self.assertEqual(decision["decision"], "ask", (backend, tool, values))
                    self.assertIn(reason, decision["reason"])
                self.flags(sid, False)
                self.assertFalse(self.bridge.automation_allows(sid, backend, "Read", {}))

    def test_codex_before_chat_returns_once_without_a_card_or_notification(self):
        self.flags("cdx:test")
        adapter = self.codex()
        self.bridge.bus.reset_mock()
        self.codex_request(adapter)
        self.codex_request(adapter)  # A repeated RPC frame cannot reply twice.
        adapter.rpc.write.assert_called_once_with({"id": "rpc1", "result": {"decision": "accept"}})
        self.assertEqual(self.bridge.pending, {})
        self.assertEqual([c.args[0] for c in self.bridge.bus.emit.call_args_list], ["permission.automated"])
        self.assertNotIn("cat", str(self.bridge.bus.emit.call_args_list))

    def test_codex_pending_then_toggle_sweeps_exactly_once(self):
        adapter = self.codex()
        self.codex_request(adapter)
        pending = next(iter(self.bridge.pending.values()))
        self.assertIn("Auto access", pending["request"]["automationReason"])
        self.flags("cdx:test")
        self.bridge.sweep_automation()
        self.codex_request(adapter)
        adapter.rpc.write.assert_called_once_with({"id": "rpc1", "result": {"decision": "accept"}})
        self.assertEqual(self.bridge.pending, {})

    def test_codex_merge_credentials_and_unknown_commands_stay_manual_with_reasons(self):
        self.flags("cdx:test")
        adapter = self.codex()
        for index, command in enumerate(("git merge topic", "gh auth login", "read -s password", 'eval "$X"')):
            self.codex_request(adapter, command, "manual" + str(index))
        adapter.rpc.write.assert_not_called()
        self.assertEqual(len(self.bridge.pending), 4)
        for pending in self.bridge.pending.values():
            self.assertTrue(pending["request"]["automationReason"])

    def test_tool_input_is_not_changed_by_a_manual_explanation(self):
        sid = "claude:default:test"
        self.bridge.runtimes[sid] = types.SimpleNamespace(status="busy")
        original = {"command": "git merge topic"}
        self.bridge.approve(sid, {"tool_name": "bash", "input": original})
        self.assertEqual(original, {"command": "git merge topic"})
        event = next(c for c in self.bridge.bus.emit.call_args_list if c.args[0] == "permission.requested")
        self.assertIn("Auto merge", event.args[2]["automationReason"])
        self.assertNotIn("automationReason", event.args[2]["input"])

    def test_claude_and_antigravity_once_and_manual(self):
        for sid, backend in (("claude:default:test", "claude"), ("agy:test", "antigravity")):
            self.flags(sid)
            runtime = types.SimpleNamespace(sid=sid, native="test", status="busy", stopping=False,
                                            tools={}, process=types.SimpleNamespace(poll=lambda: None))
            self.bridge.runtimes[sid] = runtime
            for command, allowed in (("cat file", True), ("git merge topic", False),
                                     ("read -s password", False), ('eval "$X"', False)):
                self.bridge.bus.reset_mock()
                if backend == "claude":
                    result = self.bridge.approve(sid, {"tool_name": "bash", "input": {"command": command}})
                    self.assertEqual(result["behavior"], "allow" if allowed else "deny")
                else:
                    result = self.bridge.approve_agy(runtime, {"sessionId": "test", "toolCall": {
                        "name": "bash", "rawInput": {"command": command}}, "options": [
                        {"kind": "allow_once", "optionId": "one"}, {"kind": "reject_once", "optionId": "no"}]})
                    self.assertEqual(result["outcome"]["optionId"], "one" if allowed else "no")
                kinds = [c.args[0] for c in self.bridge.bus.emit.call_args_list]
                self.assertEqual(kinds.count("permission.requested"), 0 if allowed else 1)
                self.assertEqual(kinds.count("permission.automated"), 1 if allowed else 0)

    def test_inheritance_and_restart_for_all_backends(self):
        for sid, key in (("claude:default:test", "claude:default:test"), ("cdx:test", "codex:test"),
                         ("agy:test", "antigravity:agy:test"), ("ses_test", "opencode:ses_test")):
            self.flags(sid)
            self.parents[key + "child"] = key
            state = self.bridge.automation_state(key + "child")
            self.assertTrue(state["autoAccess"])
            self.assertEqual(state["autoAccessInheritedFrom"], key)
            self.flags(key + "child", False)
            self.assertFalse(self.bridge.automation_state(key + "child")["autoAccess"])
        replacement = self.make_bridge()
        try:
            for sid in ("claude:default:test", "cdx:test", "agy:test", "ses_test"):
                self.assertTrue(replacement.automation_state(sid)["autoAccess"])
        finally:
            replacement.db.close()

    def test_opencode_native_pending_sweep_v1_and_v2_once_after_restart(self):
        for version in (1, 2):
            sid = "ses_v" + str(version)
            self.flags(sid)
            row = {"id": "request", "sessionID": sid, "metadata": {"command": "cat file"},
                   "permission" if version == 1 else "action": "bash"}
            posts = []

            def upstream(request, timeout):
                if isinstance(request, str):
                    if "/experimental/session" in request or (version == 2 and request.endswith("/permission")):
                        raise rc.HTTPError(request, 404, "unsupported", {}, None)
                    return io.BytesIO(json.dumps([row] if version == 1 else {"data": [row]}).encode())
                posts.append((request.full_url, json.loads(request.data)))
                return io.BytesIO(b'{}')

            with patch.object(rc, "urlopen", side_effect=upstream):
                self.assertEqual(self.bridge.sweep_opencode_automation(), 1)
                self.assertEqual(self.bridge.sweep_opencode_automation(), 0)
                replacement = self.make_bridge()
                try:
                    self.assertEqual(replacement.sweep_opencode_automation(), 0)
                finally:
                    replacement.db.close()
            self.assertEqual(len(posts), 1)
            self.assertEqual(posts[0][1], {"reply" if version == 1 else "decision": "once"})
            if version == 2:
                self.assertIn("/session/" + sid + "/permission/request/reply", posts[0][0])

    def test_claude_and_antigravity_pending_before_toggle(self):
        self.bridge.permission_seconds = 2
        for sid, backend in (("claude:default:test", "claude"), ("agy:test", "antigravity")):
            runtime = types.SimpleNamespace(sid=sid, native="test", status="busy", stopping=False,
                                            tools={}, process=types.SimpleNamespace(poll=lambda: None))
            self.bridge.runtimes[sid] = runtime
            waiting = threading.Event()
            original_emit = self.bridge.bus.emit
            self.bridge.bus.emit = lambda kind, *args: waiting.set() if kind == "permission.requested" else None
            result = []
            if backend == "claude":
                call = lambda: self.bridge.approve(sid, {"tool_name": "bash", "input": {"command": "cat file"}})
            else:
                call = lambda: self.bridge.approve_agy(runtime, {"sessionId": "test", "toolCall": {
                    "name": "bash", "rawInput": {"command": "cat file"}}, "options": [
                    {"kind": "allow_once", "optionId": "one"}]})
            thread = threading.Thread(target=lambda: result.append(call()))
            thread.start()
            self.assertTrue(waiting.wait(1))
            self.flags(sid)
            self.bridge.sweep_automation()
            thread.join(2)
            self.assertFalse(thread.is_alive())
            self.assertEqual(len(result), 1)
            self.assertEqual(self.bridge.pending, {})
            self.assertEqual(result[0].get("behavior", result[0].get("outcome")),
                             "allow" if backend == "claude" else {"outcome": "selected", "optionId": "one"})
            self.bridge.bus.emit = original_emit

    def test_opencode_sse_answers_immediately_once_without_reaper_or_app(self):
        self.flags("ses_test")
        listener = rc.OpenCodePermissions(self.bridge)
        row = {"id": "req_sse", "sessionID": "ses_test", "permission": "bash",
               "metadata": {"command": "cat file"}}
        event = {"directory": "/worktree", "payload": {"type": "permission.asked", "properties": row}}
        data = ("data: " + json.dumps(event) + "\n\n").encode()
        self.bridge.bus.reset_mock()
        with patch.object(rc, "urlopen", return_value=io.BytesIO(b'{}')) as post:
            listener.consume(io.BytesIO(data + data))
            self.assertEqual(post.call_count, 1)
            request = post.call_args.args[0]
            self.assertTrue(request.full_url.endswith("/permission/req_sse/reply?directory=%2Fworktree"))
            self.assertEqual(json.loads(request.data), {"reply": "once"})
            result = self.bridge.evaluate_automation({"session": {"backend": "opencode", "id": "ses_test"},
                "requestID": "req_sse", "directory": "/worktree", "tool": "bash", "input": row["metadata"]})
            self.assertTrue(result["handled"])
            self.assertEqual(post.call_count, 1)
        self.assertEqual([c.args[0] for c in self.bridge.bus.emit.call_args_list], ["permission.automated"])

    def test_opencode_app_and_sse_race_share_one_real_reply(self):
        self.flags("ses_test")
        row = {"id": "race", "sessionID": "ses_test", "permission": "read", "metadata": {}}
        entered, release = threading.Event(), threading.Event()
        results = []
        def upstream(request, timeout):
            entered.set()
            self.assertTrue(release.wait(1))
            return io.BytesIO(b'{}')
        def process():
            results.append(self.bridge.process_opencode_permission(row, "/project"))
        with patch.object(rc, "urlopen", side_effect=upstream) as post:
            threads = [threading.Thread(target=process) for _ in range(2)]
            threads[0].start()
            self.assertTrue(entered.wait(1))
            threads[1].start()
            release.set()
            for thread in threads:
                thread.join(2)
                self.assertFalse(thread.is_alive())
            self.assertEqual(post.call_count, 1)
        self.assertEqual(len(results), 2)
        self.assertTrue(all(result["handled"] for result in results))

    def test_opencode_permission_v2_event_uses_same_session_scoped_reservation(self):
        self.flags("ses_test")
        listener = rc.OpenCodePermissions(self.bridge)
        row = {"id": "req_v2", "sessionID": "ses_test", "permission": "bash",
               "metadata": {"command": "cat file"}}
        def frame(kind, value):
            return ("data: " + json.dumps({"directory": "/worktree", "payload": {
                "type": kind, "properties": value}}) + "\n\n").encode()
        with patch.object(rc, "urlopen", return_value=io.BytesIO(b'{}')) as post:
            listener.consume(io.BytesIO(frame("permission.v2.asked", row) +
                                        frame("permission.asked", row)))
            self.assertEqual(post.call_count, 1)
            self.assertTrue(post.call_args.args[0].full_url.endswith(
                "/permission/req_v2/reply?directory=%2Fworktree"))
            self.assertEqual(json.loads(post.call_args.args[0].data), {"reply": "once"})
            # The alias must not grant flags to a different session, or bypass
            # the manual credential boundary on the enabled session.
            listener.consume(io.BytesIO(frame("permission.v2.asked", dict(row, sessionID="ses_other"))))
            listener.consume(io.BytesIO(frame("permission.v2.asked", dict(row, id="secret",
                metadata={"command": "read -s password"}))))
            self.assertEqual(post.call_count, 1)

    def test_opencode_reconnect_server_connected_sweeps_pending_in_known_directory(self):
        self.flags("ses_test")
        self.bridge.remember_opencode_session({"id": "ses_test", "directory": "/project"})
        row = {"id": "missed", "sessionID": "ses_test", "permission": "read", "metadata": {}}
        posts = []
        def upstream(request, timeout):
            if not isinstance(request, str):
                posts.append(request.full_url)
                return io.BytesIO(b'{}')
            if "/experimental/session" in request:
                raise rc.HTTPError(request, 404, "older server", {}, None)
            rows = [row] if "directory=%2Fproject" in request else []
            return io.BytesIO(json.dumps(rows).encode())
        listener = rc.OpenCodePermissions(self.bridge)
        with patch.object(rc, "urlopen", side_effect=upstream):
            listener.consume(io.BytesIO(b'data: {"payload":{"type":"server.connected","properties":{}}}\n\n'))
        self.assertEqual(len(posts), 1)
        self.assertIn("directory=%2Fproject", posts[0])

    def test_opencode_two_directories_including_inherited_worktree_after_restart(self):
        self.flags("ses_parent")
        self.flags("ses_other", False)
        sessions = [{"id": "ses_parent", "directory": "/project"},
                    {"id": "ses_child", "parentID": "ses_parent", "directory": "/project/.worktrees/child"},
                    {"id": "ses_other", "directory": "/project/.worktrees/child"}]
        rows = {session["id"]: {"id": "req_" + session["id"], "sessionID": session["id"],
                                "permission": "read", "metadata": {}} for session in sessions}
        posts, gets = [], []
        def upstream(request, timeout):
            if not isinstance(request, str):
                posts.append(request.full_url)
                return io.BytesIO(b'{}')
            url = rc.urlsplit(request)
            if url.path == "/experimental/session":
                response = io.BytesIO(json.dumps(sessions).encode())
                response.headers = {}
                return response
            directory = rc.parse_qs(url.query).get("directory", [""])[0]
            gets.append(directory)
            return io.BytesIO(json.dumps([rows[s["id"]] for s in sessions if s["directory"] == directory]).encode())
        with patch.object(rc, "urlopen", side_effect=upstream):
            self.assertEqual(self.bridge.sweep_opencode_automation(), 2)
            self.assertIn("/project", gets)
            self.assertIn("/project/.worktrees/child", gets)
            replacement = self.make_bridge()
            try:
                self.assertEqual(replacement.sweep_opencode_automation(), 0)
            finally:
                replacement.db.close()
        self.assertEqual(len(posts), 2)
        self.assertTrue(any("directory=%2Fproject%2F.worktrees%2Fchild" in url for url in posts))
        self.assertFalse(any("req_ses_other" in url for url in posts))

    def test_opencode_manual_reasons_and_failed_post_do_not_claim_handled(self):
        self.flags("ses_test")
        for tool, values in (("bash", {"command": "git merge topic"}), ("login", {}),
                             ("AskUserQuestion", {}), ("bash", {"command": 'eval "$X"'})):
            with patch.object(rc, "urlopen") as post:
                result = self.bridge.process_opencode_permission({"id": "manual", "sessionID": "ses_test",
                    "permission": tool, "metadata": values}, "/project")
                self.assertFalse(result["handled"])
                self.assertTrue(result["reason"])
                post.assert_not_called()
        row = {"id": "timeout", "sessionID": "ses_test", "permission": "read", "metadata": {}}
        with patch.object(rc, "urlopen", side_effect=rc.URLError("timeout")) as post:
            self.assertFalse(self.bridge.process_opencode_permission(row, "/project")["handled"])
            self.assertFalse(self.bridge.process_opencode_permission(row, "/project")["handled"])
            self.assertEqual(post.call_count, 1)

    def test_plugin_upgrade_removes_password_file_and_only_exports_shell_context(self):
        directory = Path(self.temp.name) / ".config/opencode/plugin"
        directory.mkdir(parents=True)
        obsolete = directory / "remote-cli-automation.json"
        obsolete.write_text("obsolete managed config")
        with patch.dict(rc.os.environ, {"XDG_CONFIG_HOME": str(Path(self.temp.name) / ".config")}):
            path = rc.install_opencode_plugin(Path(self.temp.name))
        self.assertIsNotNone(path)
        self.assertFalse(obsolete.exists())
        source = path.read_text()
        self.assertIn('"shell.env"', source)
        self.assertNotIn("permission.ask", source)
        self.assertNotIn("fetch", source)
        self.assertNotIn("authorization", source.lower())

    def test_readonly_auth_tools_are_not_login_requests_for_all_clis(self):
        for sid, backend in (("ses_test", "opencode"), ("cdx:test", "codex"),
                             ("claude:default:test", "claude"), ("agy:test", "antigravity")):
            self.flags(sid)
            for tool in ("mcp__auth__login_status", "mcp__github__get_credential_info", "read_credentials"):
                self.assertTrue(self.bridge.automation_allows(sid, backend, tool, {}), tool)
            for tool, values in (("mcp__auth__login", {}), ("read", {"requiresSecret": True}),
                                 ("read", {"requiresLogin": True}), ("read", {"type": "input_password"})):
                self.assertIn("đăng nhập", self.bridge.automation_reason(sid, backend, tool, values))

    def test_incomplete_loop_and_process_substitution_keep_legacy_boundaries(self):
        self.flags("ses_test")
        for command in ("while true; do ls", "cat <(ls)", "diff <(cat a) <(cat b)", "cat > >(cat)"):
            self.assertTrue(self.bridge.automation_allows("ses_test", "opencode", "bash", {"command": command}), command)
        for command in ("while true; do git merge topic", "cat <(git merge topic)",
                        "cat <(read -s password)", "while true; do read -s password",
                        'eval "$X"', "read -s pw"):
            self.assertFalse(self.bridge.automation_allows("ses_test", "opencode", "bash", {"command": command}), command)

    def test_shared_shell_contract_decisions(self):
        self.flags("ses_test", True, True)
        for row in json.loads((Path(__file__).parent / "fixtures/permission_automation_cases.json").read_text())["commands"]:
            reason = rc.permission_manual_reason("bash", {"command": row["command"]})
            allowed = self.bridge.automation_allows("ses_test", "opencode", "bash", {"command": row["command"]})
            self.assertEqual(allowed, reason is None, row["command"])


if __name__ == "__main__":
    unittest.main()
