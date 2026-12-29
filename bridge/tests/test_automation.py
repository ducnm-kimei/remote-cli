"""152: Auto access/Auto merge live in the bridge, per session and inherited."""
import json
from pathlib import Path
import threading
import time
import types
import unittest
import uuid
from unittest import mock

import test_bridge as bridge_tests

rc = bridge_tests.rc
wait_for = bridge_tests.wait_for
wait_frames = bridge_tests.wait_frames
wait_json = bridge_tests.wait_json
FIXTURE = Path(bridge_tests.ROOT) / "bridge/tests/fixtures/permission_automation_cases.json"


def load_cases():
    return json.loads(FIXTURE.read_text())


class MergeParityTest(unittest.TestCase):
    def test_shared_shell_contract_cases(self):
        cases = load_cases()
        for row in cases["commands"]:
            self.assertEqual(rc.merge_command_label(row["command"]), row["label"], row["command"])
            self.assertEqual(rc.only_merge_command(row["command"]), row["onlyMerge"], row["command"])
        for row in cases["tools"]:
            self.assertEqual(rc.permission_merge_label(row["tool"], {}), row["label"], row["tool"])


class AutomationTest(unittest.TestCase):
    def setUp(self):
        bridge_tests.BridgeTest.setUp(self)
        self.bridge.permission_seconds = 0.05

    tearDown = bridge_tests.BridgeTest.tearDown
    request = bridge_tests.BridgeTest.request
    create = bridge_tests.BridgeTest.create
    prompt = bridge_tests.BridgeTest.prompt
    idle = bridge_tests.BridgeTest.idle

    def runtime(self, sid):
        self.bridge.runtimes[sid] = types.SimpleNamespace(
            sid=sid, status="busy", process=None, stop=lambda: None,
            turn_done=None, stopping=False)
        return self.bridge.runtimes[sid]

    def flags(self, sid, access=None, merge=None):
        body = {}
        if access is not None:
            body["autoAccess"] = access
        if merge is not None:
            body["autoMerge"] = merge
        status, value = self.request("POST", "/sessions/" + sid + "/automation", body)
        self.assertEqual(status, 200, value)
        return value

    def approve(self, sid):
        events = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, events)
        result = self.bridge.approve(sid, {"tool_name": "Bash", "input": {"command": "npm test"}})
        requested = [row for row in self._drain(events) if row["type"] == "permission.requested"]
        return result, requested

    def approve_command(self, sid, command):
        self.bridge.permission_seconds = 0.05
        events = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, events)
        result = self.bridge.approve(sid, {"tool_name": "Bash", "input": {"command": command}})
        frames = self._drain(events)
        return result, [row for row in frames if row["type"] == "permission.requested"]

    @staticmethod
    def _drain(events):
        rows = []
        while True:
            try:
                rows.append(events.get_nowait())
            except Exception:
                return rows

    def test_api_requires_authentication_and_capability_is_advertised(self):
        sid = "claude:" + str(uuid.uuid4())
        self.assertEqual(self.request("GET", "/sessions/" + sid + "/automation", auth=False)[0], 401)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/automation",
                                      {"autoAccess": True}, auth=False)[0], 401)
        info = self.request("GET", "/info?auth=false")[1]
        self.assertTrue(info["backends"][0]["capabilities"]["permissionAutomation"])
        state = self.request("GET", "/sessions/" + sid + "/automation")[1]
        self.assertEqual((state["autoAccess"], state["autoMerge"]), (False, False))
        self.assertEqual((state["autoAccessSource"], state["autoMergeSource"]),
                         ("default", "default"))

    def test_table_rows_approve_without_permission_requested(self):
        sid = "claude:" + str(uuid.uuid4())
        self.runtime(sid)
        matrix = [
            (False, False, False, False, False),
            (True, False, True, False, False),
            (False, True, False, True, False),
            (True, True, True, True, True),
        ]
        for access, merge, access_allowed, merge_allowed, mixed_allowed in matrix:
            self.flags(sid, access, merge)
            result, requested = self.approve(sid)
            self.assertEqual(result["behavior"], "allow" if access_allowed else "deny")
            self.assertEqual(bool(requested), not access_allowed)
            result, requested = self.approve_command(sid, "git merge x")
            self.assertEqual(result["behavior"], "allow" if merge_allowed else "deny")
            self.assertEqual(bool(requested), not merge_allowed)
            result, requested = self.approve_command(sid, "echo $(git merge x)")
            self.assertEqual(result["behavior"], "allow" if mixed_allowed else "deny")
            self.assertEqual(bool(requested), not mixed_allowed)
            self.assertEqual(self.bridge.permissions(), [])

    def test_unparsed_merge_asks_when_auto_merge_is_off(self):
        sid = "claude:" + str(uuid.uuid4())
        self.runtime(sid)
        self.flags(sid, True, False)
        for command in (
            "git merge main && echo $((1+1))",
            "n=$((n+1)); gh pr merge 5 --squash",
            "scripts/ship.sh 150 x.md; echo $((2))",
            "git merge x <<<\"$((1))\"",
            'eval "git merge $B"',
            "$(which git) merge x",
            "timeout 60 git merge x",
            "xargs git merge",
        ):
            result, requested = self.approve_command(sid, command)
            self.assertEqual(result["behavior"], "deny", command)
            self.assertTrue(requested, command)
            self.assertEqual(self.bridge.permissions(), [])

    def test_auto_access_keeps_unsafe_credentials_questions_and_deny_manual(self):
        sid = "claude:" + str(uuid.uuid4())
        self.runtime(sid)
        self.flags(sid, True, True)
        for command in ('eval "$X"', "read -s pw"):
            result, requested = self.approve_command(sid, command)
            self.assertEqual(result["behavior"], "deny", command)
            self.assertTrue(requested, command)
        for tool, value in (("AskUserQuestion", {}),
                            ("Bash", {"command": "npm test", "effect": "deny"})):
            events = self.bridge.bus.subscribe()
            self.addCleanup(self.bridge.bus.unsubscribe, events)
            self.bridge.permission_seconds = 0.05
            result = self.bridge.approve(sid, {"tool_name": tool, "input": value})
            self.assertEqual(result["behavior"], "deny", tool)
            self.assertTrue(any(row["type"] == "permission.requested" for row in self._drain(events)))

    def test_flags_survive_a_bridge_restart_on_the_same_database(self):
        sid = "claude:" + str(uuid.uuid4())
        self.flags(sid, True, False)
        self.bridge.close()
        self.bridge = rc.Bridge(self.password, state=self.state, projects=self.work / "projects",
                                binary=str(self.work / "claude"), agy_binary=False)
        bridge_tests.lock_database(self)
        self.server.bridge = self.bridge
        state = self.request("GET", "/sessions/" + sid + "/automation")[1]
        self.assertTrue(state["autoAccess"])
        self.assertFalse(state["autoMerge"])

    def test_parent_flags_are_inherited_live_and_children_can_opt_out(self):
        parent = "claude:parent"
        child = "claude:child"
        grandchild = "claude:grandchild"
        sibling = "claude:sibling"
        self.bridge.session_links.add(parent, child)
        self.bridge.session_links.add(child, grandchild)
        self.bridge.session_links.add(parent, sibling)
        self.flags(parent, True, True)
        for sid in (child, grandchild):
            state = self.request("GET", "/sessions/" + sid + "/automation")[1]
            self.assertTrue(state["autoAccess"])
            self.assertTrue(state["autoMerge"])
            self.assertEqual(state["autoAccessSource"], "parent")
        self.assertEqual(self.request("GET", "/sessions/" + sibling + "/automation")[1]["autoAccessSource"],
                         "parent")
        self.flags(child, False, None)
        child_state = self.request("GET", "/sessions/" + child + "/automation")[1]
        self.assertFalse(child_state["autoAccess"])
        self.assertEqual(child_state["autoAccessSource"], "session")
        self.assertTrue(child_state["autoMerge"])
        self.assertEqual(child_state["autoMergeSource"], "parent")
        self.assertFalse(self.request("GET", "/sessions/" + grandchild + "/automation")[1]["autoAccess"])
        self.flags(parent, False, None)
        self.assertFalse(self.request("GET", "/sessions/" + child + "/automation")[1]["autoAccess"])
        self.assertFalse(self.request("GET", "/sessions/" + sibling + "/automation")[1]["autoAccess"])

    def test_relation_recorded_after_a_pending_request_rechecks_it(self):
        # Leave enough time for the polling assertion below to observe the
        # pending request before the relation is added and swept.
        self.bridge.permission_seconds = 2
        parent = "claude:late-parent"
        child = "claude:late-child"
        self.runtime(child)
        self.flags(parent, True, None)
        result = {}

        def approve():
            result.update(self.bridge.approve(child, {"tool_name": "Bash", "input": {"command": "npm test"}}))

        thread = threading.Thread(target=approve)
        thread.start()
        wait_for(self.bridge.permissions, description="pending child request")
        self.bridge.session_links.add(parent, child)
        with self.bridge.lock:
            pending = next(iter(self.bridge.pending.values()))

        def native_sweep():
            # Native HTTP discovery can outlast this local request's deadline.
            self.assertTrue(pending["ready"].is_set(), "local request blocked by native discovery")
            return 0

        with mock.patch.object(self.bridge, "sweep_opencode_automation", side_effect=native_sweep):
            self.bridge.sweep_automation()
        thread.join(timeout=5)
        self.assertFalse(thread.is_alive())
        self.assertEqual(result["behavior"], "allow")
        self.assertEqual(self.bridge.permissions(), [])

    def test_codex_and_antigravity_use_their_own_relation_keys(self):
        codex = "cdx:" + str(uuid.uuid4())
        agy = "agy:" + str(uuid.uuid4())
        self.flags(codex, True, False)
        self.flags(agy, True, True)
        self.assertTrue(self.bridge.automation_allows(codex, "codex", "bash", {"command": "git status"}))
        self.assertFalse(self.bridge.automation_allows(codex, "codex", "bash", {"command": "git merge x"}))
        self.assertTrue(self.bridge.automation_allows(
            agy, "antigravity", "run_command", {"CommandLine": "gh pr merge 1"}))
        self.assertFalse(self.bridge.automation_allows(
            agy, "antigravity", "AskUserQuestion", {}))
        self.assertEqual(self.request("GET", "/sessions/" + codex + "/automation")[1]["autoAccessSource"],
                         "session")
        self.assertEqual(self.request("GET", "/sessions/" + agy + "/automation")[1]["autoMergeSource"],
                         "session")

    def test_antigravity_auto_path_returns_allow_once_without_a_card(self):
        sid = "agy:" + str(uuid.uuid4())
        native = sid[4:]
        self.flags(sid, True, True)
        runtime = types.SimpleNamespace(
            native=native, sid=sid, stopping=False, status="busy", tools={})
        arguments = {
            "sessionId": native,
            "toolCall": {"toolCallId": "tool-1", "name": "run_command",
                         "rawInput": {"CommandLine": "git status"}},
            "options": [
                {"optionId": "deny-this-operation", "kind": "reject_once"},
                {"optionId": "approve-single-invocation", "kind": "allow_once"},
                {"optionId": "remember-this-rule", "kind": "allow_always"},
            ],
        }
        events = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, events)
        result = self.bridge.approve_agy(runtime, arguments)
        self.assertEqual(result, {"outcome": {"outcome": "selected",
                                              "optionId": "approve-single-invocation"}})
        self.assertEqual(self.bridge.permissions(), [])
        self.assertFalse(any(row["type"] == "permission.requested" for row in self._drain(events)))

    def test_antigravity_without_once_asks_instead_of_denying(self):
        sid = "agy:" + str(uuid.uuid4())
        native = sid[4:]
        self.flags(sid, True, True)
        runtime = types.SimpleNamespace(
            native=native, sid=sid, stopping=False, status="busy", tools={},
            process=types.SimpleNamespace(poll=lambda: None))
        arguments = {
            "sessionId": native,
            "toolCall": {"toolCallId": "tool-1", "name": "run_command",
                         "rawInput": {"CommandLine": "git status"}},
            "options": [
                {"optionId": "deny-this-operation", "kind": "reject_once"},
                {"optionId": "remember-this-rule", "kind": "allow_always"},
            ],
        }
        events = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, events)
        self.bridge.permission_seconds = 0.05
        result = self.bridge.approve_agy(runtime, arguments)
        self.assertEqual(result, {"outcome": {"outcome": "selected",
                                              "optionId": "deny-this-operation"}})
        self.assertTrue(any(row["type"] == "permission.requested" for row in self._drain(events)))
        self.assertEqual(self.bridge.permissions(), [])

    def test_fake_claude_is_approved_with_no_app_connected(self):
        sid = self.create()
        self.bridge.set_automation(sid, {"autoAccess": True, "autoMerge": False})
        events = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, events)
        self.assertEqual(self.prompt(sid, "permission")[0], 202)
        decision = wait_json(self.work / "permission.decision",
                             lambda row: row.get("behavior") == "allow",
                             description="auto-approved Claude permission")
        self.assertEqual(decision["behavior"], "allow")
        self.idle(sid)
        self.assertEqual(self.bridge.permissions(), [])
        self.assertFalse(any(row["type"] == "permission.requested" for row in self._drain(events)))


if __name__ == "__main__":
    unittest.main()
