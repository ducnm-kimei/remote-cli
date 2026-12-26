import json
import os
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest import mock

import rc_bridge


FIXTURE_PATH = Path(__file__).parent / "fixtures" / "permission_automation_cases.json"


def _preset_rules(preset_ids):
    rules = []
    for pid in preset_ids:
        spec = rc_bridge.BUILTIN_RULE_PRESETS[pid]
        for idx, item in enumerate(spec["rules"]):
            rules.append({
                "id": f"preset:{pid}:{idx}",
                "kind": item["kind"],
                "target": item["target"],
                "pattern": item["pattern"],
                "scope": "server",
                "enabled": True,
                "preset": pid,
            })
    return rules


class PermissionRulesContractTest(unittest.TestCase):
    def test_shared_rule_fixture_cases(self):
        fixture = json.loads(FIXTURE_PATH.read_text(encoding="utf-8"))
        cases = fixture.get("ruleCases", [])
        self.assertGreaterEqual(len(cases), 12)
        for case in cases:
            with self.subTest(case["name"]):
                rules = _preset_rules(case.get("presets", [])) + list(case.get("rules", []))
                result = rc_bridge.evaluate_permission_rules(
                    rules,
                    session_dir=case.get("sessionDir", "/proj"),
                    tool=case["tool"],
                    tool_input=case["input"],
                    auto_access=case.get("autoAccess", False),
                    auto_merge=case.get("autoMerge", False),
                )
                self.assertEqual(result["decision"], case["decision"], msg=result)

    def test_word_prefix_and_path_scope_boundaries(self):
        rules = [
            {"id": "r1", "kind": "allow", "target": "command", "pattern": "git status", "scope": "server", "enabled": True},
            {"id": "r2", "kind": "allow", "target": "path", "pattern": "<project>/**", "scope": "server", "enabled": True},
            {"id": "r3", "kind": "allow", "target": "tool", "pattern": "mcp__github__*", "scope": "server", "enabled": True},
        ]
        # Prefix matches word boundary, not git statusx
        res_ok = rc_bridge.evaluate_permission_rules(
            rules, session_dir="/proj", tool="Bash", tool_input={"command": "git status -s"},
            auto_access=False, auto_merge=False,
        )
        self.assertEqual(res_ok["decision"], "once")
        res_bad = rc_bridge.evaluate_permission_rules(
            rules, session_dir="/proj", tool="Bash", tool_input={"command": "git statusx"},
            auto_access=False, auto_merge=False,
        )
        self.assertEqual(res_bad["decision"], "ask")

        # <project>/** rejects paths outside project directory (including .. traversal)
        res_outside = rc_bridge.evaluate_permission_rules(
            rules, session_dir="/proj", tool="Edit", tool_input={"file_path": "/proj/../etc/passwd"},
            auto_access=False, auto_merge=False,
        )
        self.assertEqual(res_outside["decision"], "ask")

        # Tool wildcard matches
        res_tool = rc_bridge.evaluate_permission_rules(
            rules, session_dir="/proj", tool="mcp__github__list_issues", tool_input={},
            auto_access=False, auto_merge=False,
        )
        self.assertEqual(res_tool["decision"], "once")
        self.assertEqual(res_tool["matchedRule"]["id"], "r3")

    def test_performance_200_rules_and_10k_command_under_50ms(self):
        rules = []
        for i in range(100):
            rules.append({
                "id": f"ask:{i}",
                "kind": "ask",
                "target": "command",
                "pattern": f"cmd{i} *a*b*c*d*e*f*",
                "scope": "server",
                "enabled": True,
            })
        for i in range(100):
            rules.append({
                "id": f"allow:{i}",
                "kind": "allow",
                "target": "command",
                "pattern": f"safe{i} *x*y*z*",
                "scope": "server",
                "enabled": True,
            })
        long_arg = "a" * 9950
        cmd = f"safe99 {long_arg}"
        start = time.perf_counter()
        result = rc_bridge.evaluate_permission_rules(
            rules,
            session_dir="/proj",
            tool="Bash",
            tool_input={"command": cmd},
            auto_access=False,
            auto_merge=False,
        )
        elapsed_ms = (time.perf_counter() - start) * 1000.0
        self.assertEqual(result["decision"], "ask")
        self.assertLess(elapsed_ms, 50.0, f"Evaluation took {elapsed_ms:.2f} ms (limit 50 ms)")

    def test_literal_fast_path_preserves_shell_boundaries_and_safety_decisions(self):
        commands = [
            "safe99 " + "a" * 9950,
            "git status && git diff",
            "printf '%s' 'literal $() ; | < >' \"quoted $VALUE\"",
            "echo before$(git status)after",
            "echo before`git status`after",
            "echo escaped\\ word \\\nnext",
            "cat <input >output",
            "bash -c 'git status; git merge topic'",
            "sudo rm -rf /fixture",
            "echo $PASSWORD",
            "echo 'unclosed",
        ]
        rules = _preset_rules(["dangerous"])
        for command in commands:
            with self.subTest(command=command[:80]):
                def evaluate():
                    return rc_bridge.evaluate_permission_rules(
                        rules, session_dir="/proj", tool="Bash",
                        tool_input={"command": command}, auto_access=True, auto_merge=False,
                    )

                with mock.patch.object(rc_bridge._ShellParser, "_literal_word") as literal:
                    literal.match.return_value = None
                    expected_entries = rc_bridge.extract_shell_commands(command)
                    expected_decision = evaluate()
                self.assertEqual(rc_bridge.extract_shell_commands(command), expected_entries)
                self.assertEqual(evaluate(), expected_decision)


class PermissionRulesBridgeApiTest(unittest.TestCase):
    def setUp(self):
        import test_bridge as bridge_tests
        self._bridge_tests = bridge_tests
        bridge_tests.BridgeTest.setUp(self)

    def tearDown(self):
        self._bridge_tests.BridgeTest.tearDown(self)

    def test_crud_persistence_project_scope_preview_and_pending_reevaluation(self):
        bridge = self.bridge
        # 1. Default: no rules, presets off
        initial = bridge.list_automation_rules()
        self.assertEqual(initial["rules"], [])
        self.assertTrue(all(not p["enabled"] for p in initial["presets"]))

        # 2. Create project-scoped allow rule
        created = bridge.create_automation_rule({
            "kind": "allow",
            "target": "command",
            "pattern": "pytest",
            "scope": "project",
            "directory": "/workspace/app",
            "enabled": True,
        })
        rid = created["id"]
        self.assertEqual(created["scope"], "project")

        # 3. Preview inside vs outside project directory
        inside = bridge.preview_automation_rules({
            "tool": "Bash",
            "input": {"command": "pytest -q"},
            "directory": "/workspace/app/sub",
        })
        self.assertEqual(inside["decision"], "once")
        self.assertEqual(inside["matchedRule"]["id"], rid)

        outside = bridge.preview_automation_rules({
            "tool": "Bash",
            "input": {"command": "pytest -q"},
            "directory": "/workspace/other",
        })
        self.assertEqual(outside["decision"], "ask")

        # 4. Update & toggle preset
        updated = bridge.update_automation_rule(rid, {"pattern": "pytest -q"})
        self.assertEqual(updated["pattern"], "pytest -q")

        preset_res = bridge.set_automation_preset("dangerous", {"enabled": True})
        self.assertTrue(any(p["id"] == "dangerous" and p["enabled"] for p in preset_res["presets"]))

        # Preview dangerous command even with autoAccess=True
        danger = bridge.preview_automation_rules({
            "tool": "Bash",
            "input": {"command": "git push -f origin main"},
            "autoAccess": True,
        })
        self.assertEqual(danger["decision"], "ask")
        self.assertIn("Luôn hỏi", danger["reason"])

        # 5. Pending request is re-evaluated when a new allow rule is added
        ready = threading.Event()
        sid = "claude-pending-1"
        with bridge.lock:
            bridge.db.execute(
                "INSERT OR REPLACE INTO sessions VALUES (?,?)",
                (sid, json.dumps({"id": sid, "backend": "claude", "directory": "/workspace/app"})),
            )
            bridge.db.commit()
            pending_entry = {
                "request": {
                    "id": "req-1",
                    "sessionId": sid,
                    "backend": "claude",
                    "tool": "Bash",
                    "input": {"command": "cargo test --all"},
                },
                "ready": ready,
                "decision": None,
            }
            bridge.pending["req-1"] = pending_entry
        bridge.create_automation_rule({
            "kind": "allow",
            "target": "command",
            "pattern": "cargo test",
            "scope": "server",
            "enabled": True,
        })
        self.assertTrue(ready.is_set())
        self.assertEqual(pending_entry["decision"]["behavior"], "allow")

        # 6. Delete rule
        deleted = bridge.delete_automation_rule(rid)
        self.assertTrue(deleted["deleted"])

        # 7. Rules persist across bridge restart on same DB
        bridge.close()
        self.bridge = self._bridge_tests.rc.Bridge(
            self.password,
            state=self.state,
            projects=self.work / "projects",
            binary=str(self.work / "claude"),
            agy_binary=False,
        )
        self._bridge_tests.lock_database(self)
        self.server.bridge = self.bridge
        reloaded = self.bridge.list_automation_rules()
        patterns = {r["pattern"] for r in reloaded["rules"]}
        self.assertIn("cargo test", patterns)
        self.assertIn("rm -rf", patterns)
        self.assertNotIn("pytest -q", patterns)


if __name__ == "__main__":
    unittest.main()
