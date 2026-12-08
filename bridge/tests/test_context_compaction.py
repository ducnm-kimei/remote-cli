"""Native compaction contracts. All CLI processes and conversations are synthetic."""
import json
import unittest
from unittest import mock

import test_bridge as shared
import test_codex_sessions as codex_shared

rc = shared.rc


class ClaudeCompactionTest(unittest.TestCase):
    setUp = shared.BridgeTest.setUp
    tearDown = shared.BridgeTest.tearDown
    request = shared.BridgeTest.request
    create = shared.BridgeTest.create
    prompt = shared.BridgeTest.prompt

    def frames(self, channel):
        return shared.wait_frames(channel, lambda rows: any(row["type"] in ("session.compacted", "session.error")
            for row in rows), description="native compaction result")

    def test_probe_never_sends_a_prompt_and_disables_when_command_is_missing(self):
        self.assertTrue(self.bridge.claude_compaction_profile()["compact"])
        self.assertFalse((self.work / "prompts.count").exists())
        (self.state / "compact-disabled").touch()
        self.assertFalse(self.bridge.claude_compaction_profile()["compact"])
        sid = self.create()
        code, value = self.request("POST", "/sessions/" + sid + "/compact", {})
        self.assertEqual(code, 501)
        self.assertEqual(value["error"]["code"], "compaction_unsupported")
        self.assertFalse((self.work / "prompts.count").exists())

    def test_explicit_action_compacts_exact_native_session_and_reports_boundary(self):
        sid = self.create()
        channel = self.bridge.bus.subscribe()
        self.assertFalse((self.work / "compact-request.json").exists())
        code, value = self.request("POST", "/sessions/" + sid + "/compact", {})
        self.assertEqual((code, value), (202, {"accepted": True}))
        frames = self.frames(channel)
        self.assertTrue(any(row["type"] == "session.compacted" for row in frames))
        message = json.loads((self.work / "compact-request.json").read_text())
        self.assertEqual(message["message"]["content"], "/compact")
        self.assertEqual(message["session_id"], self.bridge.session(sid)["nativeId"])
        self.assertEqual([value["id"] for value in self.bridge.sessions("claude")], [sid])
        self.assertFalse(any(row["type"] == "message.completed" and row["data"].get("turnComplete") for row in frames))

    def test_success_without_native_boundary_is_not_reported_as_compaction(self):
        (self.work / "compact-no-boundary").touch()
        sid = self.create()
        channel = self.bridge.bus.subscribe()
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/compact", {})[0], 202)
        frames = self.frames(channel)
        self.assertFalse(any(row["type"] == "session.compacted" for row in frames))
        self.assertTrue(any(row["data"].get("code") == "compaction_unconfirmed" for row in frames))

    def test_running_sessions_cannot_be_compacted(self):
        sid = self.create()
        self.assertEqual(self.prompt(sid, "wait")[0], 202)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/compact", {})[0], 409)
        self.assertFalse((self.work / "compact-request.json").exists())

    def test_waiting_and_terminal_sessions_cannot_be_compacted(self):
        sid = self.create()
        for flags in ({"state": "waiting"}, {"liveOnTerminal": True}, {"liveKind": "headless"},
                      {"recoveryContext": "Synthetic recovery context"}):
            session = {"id": sid, "backend": "claude", "status": "idle", "state": "idle", **flags}
            with self.subTest(flags=flags), mock.patch.object(self.bridge, "inspect_session"), \
                    mock.patch.object(self.bridge, "session", return_value=session), \
                    mock.patch.object(self.bridge, "_prompt", side_effect=AssertionError("must stay idle")):
                self.assertEqual(self.request("POST", "/sessions/" + sid + "/compact", {})[0], 409)

    def test_antigravity_is_explicitly_disabled_without_sending_a_command(self):
        self.assertFalse(self.bridge.agy.capabilities["compact"])
        self.assertIn("ACP", self.bridge.agy.capabilities["compactReason"])
        with mock.patch.object(self.bridge, "inspect_session"), mock.patch.object(self.bridge, "session",
                return_value={"id": "agy:fixture", "backend": "antigravity"}), \
                mock.patch.object(self.bridge, "_prompt", side_effect=AssertionError("must not emulate compaction")):
            self.assertEqual(self.request("POST", "/sessions/agy:fixture/compact", {})[0], 501)


class CodexCompactionTest(unittest.TestCase):
    setUp = codex_shared.CodexSessionsTest.setUp
    tearDown = codex_shared.CodexSessionsTest.tearDown
    request = codex_shared.CodexSessionsTest.request
    create = codex_shared.CodexSessionsTest.create
    prompt = codex_shared.CodexSessionsTest.prompt
    done = codex_shared.CodexSessionsTest.done
    audit = codex_shared.CodexSessionsTest.audit

    def test_native_compaction_requires_explicit_action_and_keeps_thread(self):
        sid = self.create()
        self.assertTrue(self.bridge.codex.info(False)["capabilities"]["compact"])
        self.assertFalse(any(row.get("method") == "thread/compact/start" for row in self.audit()))
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/compact", {})[0], 202)
        self.done(sid)
        frames = shared.wait_frames(self.channel, lambda rows: any(row["type"] == "session.compacted" for row in rows))
        calls = [row for row in self.audit() if row.get("method") == "thread/compact/start"]
        self.assertEqual(len(calls), 1)
        self.assertEqual(calls[0]["params"], {"threadId": sid[4:]})
        self.assertFalse(any(row.get("method") == "turn/start" for row in self.audit()))
        self.assertFalse(any(row["type"] == "message.completed" and row["data"].get("turnComplete") for row in frames))
        self.assertNotIn(sid, self.bridge.codex.loaded)

    def test_busy_compaction_blocks_prompts_and_second_compaction(self):
        (self.state / "codex-mode.txt").write_text("compact-hold")
        sid = self.create()
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/compact", {})[0], 202)
        shared.wait_for(lambda: self.bridge.runtimes[sid].turn_id is not None)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/compact", {})[0], 409)
        self.assertEqual(self.prompt(sid)[0], 409)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/interrupt", {})[0], 200)
        self.done(sid)

    def failure(self, mode):
        (self.state / "codex-mode.txt").write_text(mode)
        sid = self.create()
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/compact", {})[0], 202)
        self.done(sid)
        frames = shared.wait_frames(self.channel, lambda rows: any(row["data"].get("code") == "compaction_unconfirmed" for row in rows))
        self.assertFalse(any(row["type"] == "session.compacted" for row in frames))

    def test_missing_native_boundary_does_not_claim_success(self):
        self.failure("compact-no-boundary")

    def test_failed_native_turn_does_not_claim_success(self):
        self.failure("compact-error")

    def test_unknown_schema_disables_compaction(self):
        with mock.patch.object(rc, "CODEX_PROTOCOLS", {"unrecognized": "app-server-v2-unknown"}):
            value = self.bridge.codex.info(False)
            self.assertFalse(value["capabilities"]["compact"])


if __name__ == "__main__":
    unittest.main()
