import http.client
import json
import os
from pathlib import Path
import secrets
import sys
import tempfile
import threading
import time
import unittest
import uuid
from unittest import mock

import test_bridge as helpers

rc, ROOT, wait_for = helpers.rc, helpers.ROOT, helpers.wait_for


class AntigravityTest(unittest.TestCase):
    request = helpers.BridgeTest.request
    prompt = helpers.BridgeTest.prompt
    tearDown = helpers.BridgeTest.tearDown
    idle = helpers.BridgeTest.idle

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="a-", dir=str(ROOT / "bridge"))
        self.work = Path(self.temp.name)
        helpers.isolate_bridge_home(self, self.work)
        self.state = self.work / "s"
        for name in ("claude", "agy"):
            path = self.work / name
            path.write_text((ROOT / ("bridge/tests/fake_" + name + ".py")).read_text().replace(
                "#!/usr/bin/env python3", "#!" + sys.executable, 1))
            path.chmod(0o700)
        self.password = secrets.token_urlsafe(32)
        self.agy_env = dict(os.environ, HOME=str(self.work), RC_FAKE_AGY_ROOT=str(self.work),
                             RC_FAKE_AGY_FIXTURES=str(ROOT / "bridge/tests/fixtures"))
        for key in ("GEMINI_API_KEY", "GOOGLE_API_KEY", "GOOGLE_GENAI_USE_VERTEXAI", "AGY_ADC_AUTH"):
            self.agy_env.pop(key, None)
        self.connections = []
        self.start()

    def start(self):
        import base64
        self.bridge = rc.Bridge(self.password, state=self.state, projects=self.work / "projects",
                                binary=str(self.work / "claude"), agy_binary=str(self.work / "agy"),
                                agy_env=self.agy_env, heartbeat_seconds=0.05)
        helpers.lock_database(self)
        self.server = rc.BridgeHTTPServer(0, self.bridge)
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()
        self.auth = "Basic " + base64.b64encode(("rc:" + self.password).encode()).decode()

    def restart(self):
        self.server.shutdown()
        self.server.server_close()
        self.bridge.close()
        self.thread.join(timeout=3)
        self.start()

    def create(self):
        status, session = self.request("POST", "/sessions", {
            "backend": "antigravity", "directory": str(self.work), "model": "flash"})
        self.assertEqual(status, 201, session)
        return session["id"]

    def frames(self, channel, sid, *, error=False):
        kind = "session.error" if error else "session.status"
        return helpers.wait_frames(channel, lambda rows: any(
            row["sessionId"] == sid and row["type"] == kind and
            (error or row["data"]["status"] == "idle") for row in rows),
            description="session %s terminal %s event" % (sid, kind))

    def wait_rows(self, name, predicate=None, **kwargs):
        return helpers.wait_rows(self.work / name, predicate, **kwargs)

    def refresh(self):
        self.bridge.info_cache = None
        self.bridge.agy.profile_at = None
        self.bridge.agy.native_at = None
        self.bridge.agy.auth_at = None

    def discovered_info(self):
        # /info now publishes metadata while bounded probes are still running.
        # These legacy assertions concern the completed CLI result; task 091
        # separately tests the pending response and its strict HTTP budget.
        def ready():
            code, info = self.request("GET", "/info")
            self.assertEqual(code, 200)
            agy = info["backends"][1]
            return info if agy.get("version") and agy.get("authReason") != "checking" else None
        return wait_for(ready, description="Antigravity discovery and auth probes to complete")

    def test_info_auth_and_conservative_unknown_status_without_prompt(self):
        info = self.discovered_info()
        claude, agy = info["backends"]
        self.assertEqual(agy["id"], "antigravity")
        self.assertEqual(agy["version"], "1.5.25")
        self.assertTrue(agy["installed"])
        self.assertTrue(agy["loggedIn"])
        self.assertTrue(claude["capabilities"]["permissions"])
        self.assertEqual(agy["capabilities"], {"sessions": True, "prompt": True, "interrupt": True, "models": False,
                                               "stream": True, "resume": True, "permissions": True,
                                               "history": True, "permissionMode": "interactive", "imageInput": True,
                                                "terminalQueue": True,
                                                "messageQueue": True, "automationRules": True,
                                               "archive": True, "complete": True, "forceArchive": True, "bgAttach": True,
                                               "sessionTree": True, "permissionAutomation": True,
                                               "compact": True,
                                               "compactReason": "Antigravity chỉ hỗ trợ /compact cho phiên đang chạy ở terminal (rcc); chưa hỗ trợ qua ACP/stream-json."})
        for auth, expected in (("false", False), ("unknown", None)):
            (self.work / "agy-auth").write_text(auth)
            self.refresh()
            agy = self.discovered_info()["backends"][1]
            if expected is None:
                self.assertNotIn("loggedIn", agy)
            else:
                self.assertIs(agy["loggedIn"], expected)
                sid = self.create()
                status, error = self.prompt(sid)
                self.assertEqual((status, error["error"]["code"]), (401, "auth_required"))
        self.assertFalse((self.work / "agy-prompts.jsonl").exists())
        self.assertNotIn("private-auth-diagnostic", (self.state / "bridge.log").read_text())

    def test_health_skips_both_backend_auth_probes(self):
        with mock.patch.object(self.bridge.credentials, "status", side_effect=AssertionError("Unexpected auth probe")) as status:
            code, body = self.request("GET", "/info?auth=false")
            self.assertEqual(code, 200)
            self.assertEqual(len(body["backends"]), 2)
            self.assertNotIn("loggedIn", body["backends"][1])
            status.assert_not_called()

    def test_info_uses_task_029_status_even_when_acp_discovery_succeeds(self):
        with mock.patch.object(rc, "agy_login_status_detail", return_value={"loggedIn": False}) as status:
            self.assertEqual(self.bridge.agy.list_native(), [])
            self.assertFalse(self.discovered_info()["backends"][1]["loggedIn"])
            self.assertEqual(status.call_count, 1)
            self.assertEqual(status.call_args.args[0], str(self.work / "agy"))
        self.refresh()
        with mock.patch.object(rc, "agy_login_status_detail", return_value={"loggedIn": None}):
            self.assertNotIn("loggedIn", self.discovered_info()["backends"][1])

    def test_auth_probe_reaps_child_when_pty_group_signal_is_denied(self):
        (self.work / "agy-auth-wait").touch()
        processes = []
        original_popen = rc.subprocess.Popen

        def launch(*args, **kwargs):
            process = original_popen(*args, **kwargs)
            processes.append(process)
            return process

        def cleanup():
            for process in processes:
                if process.poll() is None:
                    process.kill()
                process.wait(timeout=3)

        self.addCleanup(cleanup)
        with mock.patch.object(rc.subprocess, "Popen", side_effect=launch), mock.patch.object(
                rc.os, "killpg", side_effect=PermissionError(1, "Process group is exiting")) as kill_group:
            for auth, expected in (("true", True), ("false", False)):
                (self.work / "agy-auth").write_text(auth)
                self.refresh()
                agy = self.discovered_info()["backends"][1]
                self.assertIs(agy["loggedIn"], expected)
            # SIGTERM then SIGKILL of the whole group per probe: helpers that ignore SIGTERM must not be orphaned.
            self.assertEqual(kill_group.call_count, 4)
        self.assertTrue(processes)
        self.assertTrue(all(process.poll() is not None for process in processes))
        self.assertFalse((self.work / "agy-prompts.jsonl").exists())

    def test_credentials_reach_acp_and_headless_and_restart_idle_children(self):
        # This test inspects/restarts idle children; automatic completion must
        # not close them between observing idle and checking their credentials.
        completion = mock.patch.object(self.bridge, "completion_protected", return_value=True)
        completion.start()
        self.addCleanup(completion.stop)
        inherited = secrets.token_urlsafe(32)
        self.agy_env["GEMINI_API_KEY"] = inherited
        invocations = 0

        def authenticated_info():
            # The watcher may already be refreshing auth after the key changed.
            # Re-read its published result instead of caching the in-flight None.
            self.bridge.info_cache = None
            info = self.request("GET", "/info")[1]["backends"][1]
            return info if info.get("loggedIn") is True else None

        for acp in (True, False):
            if not acp:
                (self.work / "agy-no-acp").touch()
                self.refresh()
            sid = self.create()
            previous = None
            for key in (secrets.token_urlsafe(32), secrets.token_urlsafe(32), None):
                self.bridge.credentials.save("antigravity", key)
                original_popen = rc.subprocess.Popen
                with mock.patch.object(rc.subprocess, "Popen", wraps=original_popen) as launch:
                    info = wait_for(authenticated_info, description="agy credential auth refresh to finish")
                    self.assertTrue(info["loggedIn"])
                    self.assertEqual(self.prompt(sid)[0], 202)
                    self.idle(sid)
                invocations += 1
                recorded = self.wait_rows("agy-invocations.jsonl", count=invocations)
                runtime = self.bridge.runtimes[sid]
                if previous is not None:
                    self.assertIsNot(previous, runtime.process)
                    self.assertIsNotNone(previous.poll())
                previous = runtime.process
                calls = [call for call in launch.call_args_list if call.args[0][0] == str(self.work / "agy")]
                self.assertTrue(calls)
                for call in calls:
                    environment = call.kwargs["env"]
                    self.assertTrue(environment.get("RC_FAKE_AGY_ROOT") == str(self.work))
                    if key is None:
                        self.assertNotIn("GEMINI_API_KEY", environment)
                    else:
                        self.assertTrue(environment.get("GEMINI_API_KEY") == key)
                self.assertEqual(runtime.auth_signature, self.bridge.credentials.signature("antigravity"))
                if key is not None:
                    self.assertNotIn(key, (self.state / "bridge.log").read_text())
                    self.assertNotIn(key, json.dumps(recorded))

    def test_real_subprocess_stream_sse_routing_and_history(self):
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=20)
        self.connections.append(connection)
        connection.request("GET", "/events", headers={"Authorization": self.auth})
        response = connection.getresponse()
        self.assertEqual(response.status, 200)
        self.assertEqual(response.readline(), b": hb\n")
        response.readline()
        sid = self.create()
        text = "Tiếng Việt\n'$(touch injected)' `pwd`"
        self.assertEqual(self.prompt(sid, text, "p1")[0], 202)
        events = []
        while not any(row["type"] == "message.completed" for row in events):
            line = response.readline()
            if line.startswith(b"data: "):
                events.append(json.loads(line[6:]))
        self.idle(sid)
        self.assertTrue(all(row["backend"] == "antigravity" and row["sessionId"] == sid for row in events))
        self.assertEqual([row["data"]["delta"] for row in events if row["type"] == "part.delta"], ["pong", "\n"])
        self.assertEqual(len([row for row in events if row["type"] == "message.completed"]), 1)
        created = [row for row in events if row["type"] == "message.created" and row["data"]["role"] == "assistant"]
        self.assertEqual(created[0]["data"]["parts"], [])
        messages = self.request("GET", "/sessions/" + sid + "/messages")[1]
        self.assertEqual(messages[0]["parts"][0]["text"], text)
        tool = next(part for part in messages[1]["parts"] if part["type"] == "tool")
        self.assertEqual(tool["input"], {"CommandLine": "echo hello_headless_demo"})
        self.assertEqual(tool["output"], "hello_headless_demo\r\n")
        self.assertEqual(tool["status"], "completed")
        self.assertFalse((self.work / "injected").exists())
        self.assertEqual(self.wait_rows("agy-prompts.jsonl", count=1)[0]["text"], text)
        self.assertNotIn(text, (self.state / "bridge.log").read_text())
        self.assertNotIn(self.password, (self.state / "bridge.log").read_text())
        response.close()

    def test_multiple_backends_and_durable_idempotency_resume(self):
        sid = self.create()
        # A scheduled completion must not race the explicit pipe-reuse assertions.
        completion = mock.patch.object(self.bridge, "completion_protected", return_value=True)
        completion.start()
        self.addCleanup(completion.stop)
        _, claude = self.request("POST", "/sessions", {"backend": "claude", "directory": str(self.work)})
        self.assertEqual({row["backend"] for row in self.request("GET", "/sessions")[1]}, {"claude", "antigravity"})
        self.assertEqual([row["id"] for row in self.request("GET", "/sessions?backend=claude")[1]], [claude["id"]])
        self.assertEqual([row["id"] for row in self.request("GET", "/sessions?backend=antigravity")[1]], [sid])
        self.prompt(sid, "pong", "stable")
        self.idle(sid)
        process = self.bridge.runtimes[sid].process
        native = self.bridge.agy.conversation(sid)
        self.assertTrue(self.prompt(sid, "pong", "stable")[1]["duplicate"])
        self.assertEqual(self.prompt(sid, "different", "stable")[0], 409)
        self.prompt(sid)
        self.idle(sid)
        self.assertIs(process, self.bridge.runtimes[sid].process)
        calls = self.wait_rows("agy-invocations.jsonl", count=1)
        self.assertEqual(len(calls), 1)
        argv = calls[0]["argv"]
        self.assertIn("acp", argv)
        self.assertLess(argv.index("--settings"), argv.index("acp"))
        self.assertNotIn("-p", argv)
        self.assertNotIn("--dangerously-skip-permissions", argv)
        self.assertEqual(json.loads(argv[argv.index("--settings") + 1]), {"agentMode": "", "toolPermission": "request-review"})
        self.assertEqual(calls[0]["cwd"], str(self.work))
        self.restart()
        self.assertTrue(self.prompt(sid, "pong", "stable")[1]["duplicate"])
        self.prompt(sid)
        self.idle(sid)
        requests = self.wait_rows("agy-acp-requests.jsonl", lambda rows: any(
            row.get("method") == "session/load" for row in rows), description="ACP session/load after restart")
        load = [row for row in requests if row.get("method") == "session/load"][-1]
        self.assertEqual(load["params"]["sessionId"], native)
        self.assertEqual(len(self.wait_rows("agy-prompts.jsonl", count=3)), 3)

    def test_interrupt_busy_and_resume_after_process_dies(self):
        sid = self.create()
        self.assertEqual(self.prompt(sid, "wait")[0], 202)

        def waiting_for_cancel():
            with self.bridge.lock:
                runtime = self.bridge.runtimes.get(sid)
                return runtime if (runtime and runtime.status == "busy" and
                                   runtime.current is not None and runtime.tools) else None

        runtime = wait_for(waiting_for_cancel, description="ACP waiting turn and tool to be ready for cancel")
        native = self.bridge.agy.conversation(sid)
        self.assertIsNotNone(native)
        self.assertEqual(self.prompt(sid)[0], 409)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/interrupt")[0], 200)
        wait_for(lambda: runtime.process.poll() is not None and
                 not runtime.worker.is_alive() and not runtime.reader.is_alive(),
                 description="cancelled ACP process, worker and reader to exit")
        self.assertEqual(helpers.wait_file(self.work / "agy-cancelled", lambda text: text == native,
                                          description="cancelled native session ID"), native)
        self.assertFalse((self.work / "agy-interrupted").exists())
        self.assertEqual(self.request("GET", "/sessions?backend=antigravity")[1][0]["status"], "idle")
        self.assertEqual(self.prompt(sid)[0], 202)
        self.idle(sid)
        self.assertIsNot(self.bridge.runtimes[sid].process, runtime.process)
        self.assertEqual(self.wait_rows("agy-prompts.jsonl", count=2)[-1]["conversation_id"], native)

    def test_failed_runtime_restarts_on_same_conversation_and_deduplicates(self):
        sid = self.create()
        self.assertEqual(self.prompt(sid, "error", "failed-turn")[0], 202)
        self.idle(sid)
        runtime = self.bridge.runtimes[sid]
        native = self.bridge.agy.conversation(sid)
        channel = self.bridge.bus.subscribe()
        status, receipt = self.prompt(sid, "next", "next-turn")
        self.assertEqual(status, 202, receipt)
        self.assertTrue(receipt["recovered"])
        self.idle(sid)
        self.assertIsNot(runtime, self.bridge.runtimes[sid])
        self.assertIsNotNone(runtime.process.poll())
        self.assertEqual(self.bridge.agy.conversation(sid), native)
        self.assertTrue(self.prompt(sid, "next", "next-turn")[1]["duplicate"])
        rows = self.wait_rows("agy-prompts.jsonl", count=2)
        self.assertEqual([row["conversation_id"] for row in rows], [native, native])
        events = helpers.wait_frames(channel, lambda frames: any(row["type"] == "session.recovered" for row in frames))
        self.assertEqual(sum(row["type"] == "session.recovered" for row in events), 1)

    def test_live_permission_is_preserved_but_dead_busy_runtime_is_cleaned(self):
        sid = self.create()
        self.assertEqual(self.prompt(sid, "permission")[0], 202)
        request = wait_for(self.bridge.permissions)[0]
        runtime = self.bridge.runtimes[sid]
        native = self.bridge.agy.conversation(sid)
        self.assertEqual(self.prompt(sid)[1]["error"]["code"], "session_busy")
        self.assertEqual(self.bridge.permissions(), [request])
        self.assertFalse((self.work / "agy-permission-decisions.jsonl").exists())
        # Hold the bridge lock so the reader cannot clear busy before send sees
        # the same dead-process/stale-busy race observed in production.
        with self.bridge.lock:
            runtime.process.kill()
            runtime.process.wait(timeout=3)
            session = self.bridge.session(sid)
            result = self.bridge._prompt(session, {}, "after-death", "next", None, [])
        self.assertTrue(result["accepted"])
        self.assertTrue(result["recovered"])
        self.idle(sid)
        self.assertEqual(self.bridge.permissions(), [])
        self.assertEqual(self.bridge.agy.conversation(sid), native)
        self.assertEqual(self.wait_rows("agy-prompts.jsonl", count=2)[-1]["conversation_id"], native)

    def test_expired_permission_rotates_only_runtime_and_keeps_conversation(self):
        sid = self.create()
        self.bridge.permission_seconds = 0.1
        self.assertEqual(self.prompt(sid, "permission-expired")[0], 202)
        wait_for(lambda: getattr(self.bridge.runtimes.get(sid), "permission_expired", False)
                 and not self.bridge.permissions(), description="permission to expire without runtime progress")
        runtime = self.bridge.runtimes[sid]
        native = self.bridge.agy.conversation(sid)
        self.assertTrue(runtime.permission_expired)
        self.assertEqual(self.bridge.permissions(), [])
        self.assertTrue(self.prompt(sid, "next", "after-expiry")[1]["recovered"])
        self.idle(sid)
        self.assertIsNot(runtime, self.bridge.runtimes[sid])
        self.assertEqual(self.bridge.agy.conversation(sid), native)
        self.assertTrue(self.prompt(sid, "next", "after-expiry")[1]["duplicate"])

    def test_progress_after_expired_permission_keeps_live_runtime(self):
        sid = self.create()
        self.assertEqual(self.prompt(sid, "wait")[0], 202)
        runtime = self.bridge.runtimes[sid]
        native = self.bridge.agy.conversation(sid)
        with self.bridge.lock:
            runtime.permission_expired = True
            runtime.update({"sessionId": native, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Continuing"}}})
        self.assertFalse(runtime.permission_expired)
        self.assertEqual(self.prompt(sid)[1]["error"]["code"], "session_busy")
        self.assertIs(runtime, self.bridge.runtimes[sid])

    def test_soft_denied_tools_do_not_offer_interactive_permissions(self):
        (self.work / "agy-no-acp").touch()
        self.refresh()
        capabilities = self.request("GET", "/info")[1]["backends"][1]["capabilities"]
        self.assertEqual((capabilities["permissions"], capabilities["permissionMode"]), (False, "configured-rules"))
        self.assertTrue(all(capabilities[key] for key in ("sessions", "history", "prompt", "interrupt")))
        self.assertFalse(capabilities["models"])
        sid = self.create()
        channel = self.bridge.bus.subscribe()
        self.prompt(sid, "permission")
        self.idle(sid)
        self.assertEqual(self.request("GET", "/permissions")[1], [])
        self.assertEqual(self.request("POST", "/permissions/agy/reply", {"decision": "once"})[0], 404)
        events = self.frames(channel, sid)
        self.assertFalse(any(row["type"].startswith("permission.") for row in events))
        tools = [row["data"]["part"] for row in events if row["type"] == "part.updated"
                 and row["data"]["part"]["type"] == "tool"]
        self.assertTrue(tools)
        self.assertEqual(tools[-1]["status"], "error")
        self.assertEqual(self.bridge.runtimes[sid].status, "idle")

    def test_json_fallback_and_no_resume_is_explicit(self):
        (self.work / "agy-no-acp").touch()
        (self.work / "agy-json-only").touch()
        self.refresh()
        self.assertFalse(self.request("GET", "/info")[1]["backends"][1]["capabilities"]["stream"])
        sid = self.create()
        channel = self.bridge.bus.subscribe()
        self.prompt(sid)
        self.idle(sid)
        self.assertEqual([row["data"]["delta"] for row in self.frames(channel, sid) if row["type"] == "part.delta"], ["pong\n"])
        native = self.bridge.agy.conversation(sid)
        self.prompt(sid)
        self.idle(sid)
        argv = self.wait_rows("agy-invocations.jsonl", count=2)[-1]["argv"]
        self.assertIn("-p", argv)
        self.assertEqual(argv[argv.index("--conversation") + 1], native)
        (self.work / "agy-no-resume").touch()
        self.refresh()
        self.bridge.agy.profile()
        status, error = self.prompt(sid)
        self.assertEqual(status, 409)
        self.assertEqual(error["error"]["code"], "agy_resume_unsupported")

    def test_native_list_pagination_history_and_takeover(self):
        native_id = "055a398f-db14-4c5f-abbb-1bf03f8120a7"
        second = str(uuid.uuid4())
        (self.work / "agy-native.json").write_text(json.dumps([
            {"sessionId": native_id, "cwd": str(self.work), "title": "Native", "updatedAt": "2026-12-05T00:00:00Z"},
            {"sessionId": second, "cwd": str(self.work), "title": "Second", "updatedAt": "2026-12-04T00:00:00Z"}]))
        (self.work / "agy-paged").touch()
        (self.work / "agy-replay-permission").touch()
        # Native discovery is cached for 30 s and refreshed in the background: let any
        # refresh that started before the fixture existed finish, then load a fresh listing.
        wait_for(lambda: not self.bridge.agy.refresh_lock.locked(), description="background agy refresh")
        self.bridge.agy.profile()
        wait_for(lambda: self.bridge.agy.acp, description="agy ACP profile")
        self.bridge.agy.native_at = None
        self.bridge.agy.list_native()
        sessions = self.request("GET", "/sessions?backend=antigravity")[1]
        self.assertEqual([row["title"] for row in sessions], ["Native", "Second"])
        sid = "agy:" + native_id
        messages = self.request("GET", "/sessions/" + sid + "/messages")[1]
        self.assertEqual(len(messages), 2)
        self.assertEqual(messages[1]["parts"][0]["text"], "Reading the file.")
        self.assertEqual(messages[1]["parts"][1]["output"], "fixture-pong")
        self.assertEqual(messages[1]["parts"][1]["status"], "completed")
        page = self.request("GET", "/sessions/" + sid + "/messages?limit=1&before=" + messages[-1]["id"])[1]
        self.assertEqual(page, messages[:1])
        decision = helpers.wait_json(self.work / "agy-replay-decision.json", lambda row:
                                     row.get("result", {}).get("outcome", {}).get("outcome") == "cancelled",
                                     description="history replay permission to be cancelled")
        self.assertEqual(decision["result"]["outcome"]["outcome"], "cancelled")
        attach = "/sessions/" + sid + "/attach"
        self.assertEqual(self.request("POST", attach), (200, {"attached": True, "status": "started"}))
        self.assertEqual(self.request("POST", attach), (200, {"attached": True, "status": "already"}))
        attached_runtime = self.bridge.runtimes[sid]
        self.assertEqual(attached_runtime.native, native_id)
        self.assertIsNone(self.bridge.runtimes.get("agy:" + second))
        self.assertEqual(self.request("DELETE", attach), (200, {"detached": True, "status": "stopped"}))
        self.assertIsNotNone(attached_runtime.process.poll())
        self.prompt(sid)
        self.idle(sid)
        requests = self.wait_rows("agy-acp-requests.jsonl", lambda rows: any(
            row.get("method") == "session/load" for row in rows), description="native session takeover via ACP load")
        load = [row for row in requests if row.get("method") == "session/load"][-1]
        self.assertEqual(load["params"]["sessionId"], native_id)
        self.assertEqual(len(self.request("GET", "/sessions?backend=antigravity")[1]), 2)
        history = self.request("GET", "/sessions/" + sid + "/messages")[1]
        self.assertEqual(len(history), 4)
        self.assertEqual(history[:2], messages)

    def test_result_only_errors_and_malformed_output(self):
        (self.work / "agy-no-acp").touch()
        self.refresh()
        sid = self.create()
        channel = self.bridge.bus.subscribe()
        self.prompt(sid, "result-only")
        self.idle(sid)
        self.assertEqual([row["data"]["delta"] for row in self.frames(channel, sid) if row["type"] == "part.delta"], ["pong\n"])
        for text, code in (("error", "agy_error"), ("crash", "antigravity_exited"), ("malformed", "antigravity_invalid_output")):
            sid = self.create()
            self.prompt(sid, text)
            self.idle(sid)
            self.assertEqual(self.bridge.runtimes[sid].status, "error")
            self.assertTrue(any(row["type"] == "session.error" and row["data"]["code"] == code
                                for row in self.frames(channel, sid, error=True)))
        self.assertNotIn("private-model-diagnostic", (self.state / "bridge.log").read_text())

    def test_durable_history_paging_and_lost_context(self):
        sid = self.create()
        for i in range(5):
            self.prompt(sid, pid="turn-" + str(i))
            self.idle(sid)
        messages = self.request("GET", "/sessions/" + sid + "/messages")[1]
        self.assertEqual(len(messages), 10)
        self.restart()
        page = self.request("GET", "/sessions/" + sid + "/messages?limit=2&before=" + messages[3]["id"])[1]
        self.assertEqual(page, messages[1:3])
        self.assertEqual(self.request("GET", "/sessions/" + sid + "/messages?before=missing")[1], [])
        with self.bridge.lock:
            self.bridge.db.execute("DELETE FROM agy_sessions WHERE session=?", (sid,))
            self.bridge.db.commit()
        status, error = self.prompt(sid)
        self.assertEqual(status, 409)
        self.assertEqual(error["error"]["code"], "agy_context_unavailable")

    def test_missing_cli(self):
        self.bridge.agy.disabled = True
        self.bridge.agy.binary = None
        sid = self.create()
        status, error = self.prompt(sid)
        self.assertEqual((status, error["error"]["code"]), (503, "agy_missing"))
        with mock.patch.object(rc.shutil, "which", return_value=None), mock.patch.object(rc.os.path, "isfile", return_value=False), mock.patch.object(rc.subprocess, "run") as probe:
            probe.return_value.stdout = ""
            self.assertIsNone(rc.find_agy())

    def test_acp_timeout_releases_process_and_reader(self):
        (self.work / "agy-acp-hang").touch()
        started = time.monotonic()
        client = rc.AgyACP(self.bridge.agy, str(self.work), timeout=0.1)
        try:
            with self.assertRaises(rc.ApiError) as failure:
                client.initialize()
            self.assertEqual(failure.exception.code, "agy_timeout")
        finally:
            client.close()
        self.assertIsNotNone(client.process.poll())
        self.assertFalse(client.reader.is_alive())
        elapsed = time.monotonic() - started
        self.assertLess(elapsed, 15)  # Hang guard; exit and reader assertions carry the contract.
        print("ACP timeout cleanup: %.3fs" % elapsed)

    def test_model_change_and_idle_reaping_keep_native_context(self):
        sid = self.create()
        self.prompt(sid)
        self.idle(sid)
        native = self.bridge.agy.conversation(sid)
        status, receipt = self.request("POST", "/sessions/" + sid + "/prompt", {
            "id": str(uuid.uuid4()), "text": "pong", "model": "pro"})
        self.assertEqual(status, 202, receipt)
        self.idle(sid)
        self.assertEqual(helpers.wait_file(self.work / "agy-model", lambda text: text == "pro",
                                          description="ACP model change to pro"), "pro")
        requests = self.wait_rows("agy-acp-requests.jsonl", lambda rows: any(
            row.get("method") == "session/load" for row in rows), description="model change to load native context")
        load = [row for row in requests if row.get("method") == "session/load"][-1]
        self.assertEqual(load["params"]["sessionId"], native)
        self.bridge.idle_seconds = 0.01
        wait_for(lambda: sid not in self.bridge.runtimes, description="idle ACP runtime to be reaped")
        self.bridge.idle_seconds = 600
        self.prompt(sid)
        self.idle(sid)
        self.assertEqual(self.wait_rows("agy-prompts.jsonl", count=3)[-1]["conversation_id"], native)

    def test_no_settings_never_launches_turn_for_acp_or_headless(self):
        (self.work / "agy-no-settings").touch()
        for acp in (True, False):
            if not acp:
                (self.work / "agy-no-acp").touch()
            self.refresh()
            sid = self.create()
            status, error = self.prompt(sid)
            self.assertEqual((status, error["error"]["code"]), (503, "agy_unsafe_permissions"))
            self.assertEqual(error["error"]["message"],
                             "Phiên bản Antigravity này không cho bridge kiểm soát quyền; hãy cập nhật agy")
            self.assertNotIn(sid, self.bridge.runtimes)
            self.assertEqual(self.request("GET", "/sessions/" + sid + "/messages")[1], [])
        self.assertFalse((self.work / "agy-invocations.jsonl").exists())
        self.assertFalse((self.work / "agy-prompts.jsonl").exists())

    def test_acp_permission_once_always_reject_use_agent_option_ids(self):
        sid = self.create()
        channel = self.bridge.bus.subscribe()
        choices = [("once", "approve-single-invocation"), ("always", "remember-this-rule"),
                   ("reject", "deny-this-operation"), ("once", "approve-single-invocation")]
        for index, (decision, option_id) in enumerate(choices):
            self.assertEqual(self.prompt(sid, "permission")[0], 202)
            request = wait_for(lambda: self.request("GET", "/permissions")[1])[0]
            self.assertEqual(request["backend"], "antigravity")
            self.assertEqual(request["sessionId"], sid)
            self.assertEqual(request["toolUseId"], "tool-1")
            self.assertEqual(request["tool"], "run_command")
            self.assertEqual(request["input"], {"CommandLine": "echo hello_headless_demo"})
            path = "/permissions/" + request["id"] + "/reply"
            self.assertEqual(self.request("POST", path, {"decision": decision})[0], 200)
            self.idle(sid)
            reply = self.wait_rows("agy-permission-decisions.jsonl", count=index + 1)[index]
            self.assertEqual(reply["id"], "agy-permission-1")
            self.assertEqual(reply["result"], {"outcome": {"outcome": "selected", "optionId": option_id}})
            self.assertEqual(self.request("GET", "/permissions")[1], [])
        self.assertEqual(self.bridge.always, set())
        events = [row for row in self.frames(channel, sid) if row["type"].startswith("permission.")]
        self.assertEqual([row["type"] for row in events], ["permission.requested", "permission.resolved"] * 4)
        self.assertTrue(all(row["backend"] == "antigravity" for row in events))

    def test_acp_permission_timeout_rejects_and_missing_options_fail_closed(self):
        sid = self.create()
        self.bridge.permission_seconds = 0.1
        self.prompt(sid, "permission")
        self.idle(sid)
        self.assertEqual(self.wait_rows("agy-permission-decisions.jsonl", count=1)[-1]["result"], {
            "outcome": {"outcome": "selected", "optionId": "deny-this-operation"}})
        self.assertEqual(self.request("GET", "/permissions")[1], [])
        self.bridge.permission_seconds = 10
        self.prompt(sid, "permission-missing-options")
        request = wait_for(self.bridge.permissions)[0]
        path = "/permissions/" + request["id"] + "/reply"
        for decision in ("once", "always"):
            status, error = self.request("POST", path, {"decision": decision})
            self.assertEqual((status, error["error"]["code"]), (400, "agy_permission_option_unavailable"))
            self.assertEqual(len(self.bridge.permissions()), 1)
        self.assertEqual(self.request("POST", path, {"decision": "reject"})[0], 200)
        self.idle(sid)
        self.assertEqual(self.wait_rows("agy-permission-decisions.jsonl", count=2)[-1]["result"]["outcome"]["optionId"], "deny-this-operation")
        self.bridge.permission_seconds = 0.1
        self.prompt(sid, "permission-no-reject")
        self.idle(sid)
        self.assertEqual(self.wait_rows("agy-permission-decisions.jsonl", count=3)[-1]["result"], {"outcome": {"outcome": "cancelled"}})

    def test_acp_cancel_resolves_pending_permission_and_marks_tool_interrupted(self):
        sid = self.create()
        channel = self.bridge.bus.subscribe()
        self.prompt(sid, "permission")
        request = wait_for(self.bridge.permissions)[0]
        native = self.bridge.agy.conversation(sid)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/interrupt")[0], 200)
        self.assertEqual(self.bridge.permissions(), [])
        self.assertEqual(self.wait_rows("agy-permission-decisions.jsonl", count=1)[-1]["result"], {"outcome": {"outcome": "cancelled"}})
        self.assertEqual(helpers.wait_file(self.work / "agy-cancelled", lambda text: text == native,
                                          description="pending permission session to receive cancel"), native)
        self.assertEqual(self.request("POST", "/permissions/" + request["id"] + "/reply", {"decision": "once"})[0], 404)
        frames = self.frames(channel, sid)
        completions = [row["data"] for row in frames if row["type"] == "message.completed"]
        self.assertEqual(len(completions), 1)
        self.assertTrue(completions[0]["interrupted"])
        tools = [row["data"]["part"] for row in frames if row["type"] == "part.updated"]
        self.assertEqual(tools[-1]["status"], "error")

    def test_acp_errors_exit_and_reasoning_are_normalized(self):
        channel = self.bridge.bus.subscribe()
        sid = self.create()
        self.prompt(sid, "reasoning")
        self.idle(sid)
        self.assertEqual([row["data"]["delta"] for row in self.frames(channel, sid) if row["type"] == "part.delta"], ["Think", "pong", "\n"])
        for text, code in (("error", "agy_acp_error"), ("crash", "agy_acp_exited"),
                           ("malformed", "antigravity_invalid_output"), ("permission-crash", "agy_acp_exited")):
            sid = self.create()
            self.assertEqual(self.prompt(sid, text)[0], 202)
            self.idle(sid)
            self.assertEqual(self.bridge.runtimes[sid].status, "error")
            self.assertEqual(self.bridge.permissions(), [])
            self.assertTrue(any(row["type"] == "session.error" and row["data"]["code"] == code
                                for row in self.frames(channel, sid, error=True)))
        self.assertNotIn("private-model-diagnostic", (self.state / "bridge.log").read_text())

    def test_acp_shutdown_cancels_pending_permission_before_closing_pipes(self):
        sid = self.create()
        self.prompt(sid, "permission")
        wait_for(self.bridge.permissions)
        runtime = self.bridge.runtimes[sid]
        self.bridge.close()
        self.assertEqual(self.bridge.permissions(), [])
        self.assertEqual(self.wait_rows("agy-permission-decisions.jsonl", count=1)[-1]["result"], {"outcome": {"outcome": "cancelled"}})
        self.assertIsNotNone(runtime.process.poll())
        self.assertFalse(runtime.worker.is_alive())
        self.assertFalse(runtime.reader.is_alive())

    def test_acp_immediate_interrupt_is_sent_after_prompt(self):
        sid = self.create()
        self.assertEqual(self.prompt(sid, "wait")[0], 202)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/interrupt")[0], 200)
        requests = self.wait_rows("agy-acp-requests.jsonl", lambda rows: any(
            row.get("method") == "session/cancel" for row in rows), description="immediate ACP cancel to reach agy")
        methods = [row["method"] for row in requests]
        self.assertLess(methods.index("session/prompt"), methods.index("session/cancel"))
        self.assertFalse((self.work / "agy-interrupted").exists())

    def test_acp_setup_failure_never_retries_headless_or_accepts_prompt(self):
        (self.work / "agy-acp-refuse-start").touch()
        sid = self.create()
        status, error = self.prompt(sid)
        self.assertEqual((status, error["error"]["code"]), (503, "agy_acp_error"))
        self.assertTrue(all("acp" in row["argv"] for row in self.wait_rows("agy-invocations.jsonl", count=1)))
        self.assertFalse((self.work / "agy-prompts.jsonl").exists())
        self.assertEqual(self.request("GET", "/sessions/" + sid + "/messages")[1], [])

    def test_acp_explicit_auth_required_during_setup_is_http_401_and_retryable(self):
        sid = self.create()
        (self.work / "agy-auth").write_text("false")
        self.refresh()
        with mock.patch.object(rc, "agy_login_status", return_value=None):
            status, error = self.prompt(sid, "pong", "auth-setup")
        self.assertEqual((status, error["error"]["code"]), (401, "auth_required"))
        self.assertFalse((self.work / "agy-prompts.jsonl").exists())
        (self.work / "agy-auth").write_text("true")
        self.refresh()
        self.assertFalse(self.prompt(sid, "pong", "auth-setup")[1]["duplicate"])
        self.idle(sid)

    def test_auth_required_during_acp_and_headless_prompt_or_oauth_output(self):
        for acp in (True, False):
            if not acp:
                (self.work / "agy-no-acp").touch()
                self.refresh()
            for text in ("auth-required", "auth-oauth"):
                sid = self.create()
                channel = self.bridge.bus.subscribe()
                self.assertEqual(self.prompt(sid, text, "auth-prompt")[0], 202)
                self.idle(sid)
                errors = [row for row in self.frames(channel, sid, error=True) if row["type"] == "session.error"]
                self.assertEqual(errors[-1]["data"]["code"], "auth_required")
                self.assertEqual(errors[-1]["data"]["promptId"], "auth-prompt")
                self.assertEqual(self.request("GET", "/sessions/" + sid + "/messages")[1], [])
                (self.work / "auth-enabled").touch()
                self.assertFalse(self.prompt(sid, text, "auth-prompt")[1]["duplicate"])
                self.idle(sid)
                (self.work / "auth-enabled").unlink()
        self.assertNotIn("accounts.google.com", (self.state / "bridge.log").read_text())


if __name__ == "__main__":
    unittest.main()
