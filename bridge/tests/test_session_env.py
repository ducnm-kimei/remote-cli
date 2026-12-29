"""143: parent links from the allowlisted environment of direct child CLIs."""
import os
from pathlib import Path
import tempfile
import unittest
import uuid
from unittest import mock

from test_bridge import ROOT, rc
import test_auto_archive as archive_tests


class EnvironmentRuleTest(unittest.TestCase):
    def processes(self, rows):
        return {pid: dict(row) for pid, row in rows.items()}

    def test_each_cli_as_parent_and_each_cli_as_child(self):
        parent_values = {
            "claude": {"CLAUDE_CODE_SESSION_ID": "11111111-1111-1111-1111-111111111111"},
            "codex": {"CODEX_THREAD_ID": "22222222-2222-2222-2222-222222222222"},
            "antigravity": {"ANTIGRAVITY_CONVERSATION_ID": "33333333-3333-3333-3333-333333333333"},
            "opencode": {"RC_OPENER": "opencode:ses_parent"},
        }
        for parent_backend, environment in parent_values.items():
            for child_backend in ("claude", "codex", "opencode", "antigravity"):
                with self.subTest(parent=parent_backend, child=child_backend):
                    processes = self.processes({
                        100: {"ppid": 1, "started": 1, "backend": parent_backend},
                        200: {"ppid": 100, "started": 2, "backend": child_backend},
                    })
                    expected = (parent_backend, list(environment.values())[0].split(":", 1)[-1])
                    self.assertEqual(rc.environment_opener(processes, 200, environment), expected)

    def test_opencode_pid_variable_is_a_parent_pid(self):
        processes = self.processes({
            100: {"ppid": 1, "started": 1, "backend": "opencode"},
            200: {"ppid": 100, "started": 2, "backend": "claude"},
        })
        self.assertEqual(rc.environment_opener(processes, 200, {"OPENCODE_PID": "100"}),
                         ("opencode_pid", "100"))

    def test_inherited_variable_never_beats_the_nearest_cli(self):
        processes = self.processes({
            1: {"ppid": 0, "started": 1, "backend": "claude"},
            100: {"ppid": 1, "started": 2, "backend": "opencode"},
            200: {"ppid": 100, "started": 3, "backend": "codex"},
        })
        inherited = {"CLAUDE_CODE_SESSION_ID": "11111111-1111-1111-1111-111111111111"}
        # The nearest CLI is OpenCode, which has no usable variable here.
        self.assertIsNone(rc.environment_opener(processes, 200, inherited))
        # The outer variable is ignored even when the nearest CLI's is present.
        both = dict(inherited, CODEX_THREAD_ID="22222222-2222-2222-2222-222222222222")
        processes[100]["backend"] = "codex"
        self.assertEqual(rc.environment_opener(processes, 200, both),
                         ("codex", both["CODEX_THREAD_ID"]))

    def test_broken_tree_with_several_variables_is_unknown(self):
        processes = self.processes({200: {"ppid": 999, "started": 2, "backend": "claude"}})
        two = {"CLAUDE_CODE_SESSION_ID": "a", "CODEX_THREAD_ID": "b"}
        self.assertIsNone(rc.environment_opener(processes, 200, two))
        self.assertEqual(rc.environment_opener(processes, 200, {"CLAUDE_CODE_SESSION_ID": "a"}),
                         ("claude", "a"))

    def test_nearest_nested_claude_native_stamp_beats_inherited_wrapper(self):
        processes = {100: {"ppid": 1, "backend": "claude"},
                     200: {"ppid": 100, "backend": "claude"},
                     300: {"ppid": 200, "backend": "codex"}}
        environment = {"RC_OPENER": "claude:acc:A", "CLAUDE_CODE_SESSION_ID": "B"}
        self.assertEqual(rc.environment_opener(processes, 300, environment), ("claude", "B"))

    def test_intact_claude_native_stamp_resolves_bridge_alias(self):
        processes = {100: {"ppid": 1, "backend": "claude"},
                     200: {"ppid": 100, "backend": "codex"}}
        environment = {"RC_OPENER": "claude:acc:bridge-id", "CLAUDE_CODE_SESSION_ID": "native"}
        self.assertEqual(rc.environment_opener(processes, 200, environment), ("claude", "native"))
        # Without the ancestor evidence, different identifiers remain ambiguous.
        self.assertIsNone(rc.environment_opener({200: {"ppid": 1}}, 200, environment))

    def test_stale_opencode_pid_does_not_discard_nearest_claude(self):
        processes = {100: {"ppid": 1, "backend": "claude"},
                     200: {"ppid": 100, "backend": "codex"}}
        environment = {"OPENCODE_PID": "999", "CLAUDE_CODE_SESSION_ID": "B"}
        self.assertEqual(rc.environment_opener(processes, 200, environment), ("claude", "B"))

    def test_projection_keeps_only_allowlisted_variables(self):
        text = ("PATH=/bin FOO=secret CLAUDE_CODE_SESSION_ID=abc SESSION_SECRET=zzz "
                "OPENCODE_PID=7 RC_OPENER=opencode:ses_x")
        self.assertEqual(rc._selected_environment(text), {
            "CLAUDE_CODE_SESSION_ID": "abc", "OPENCODE_PID": "7", "RC_OPENER": "opencode:ses_x"})

    def test_open_file_native_requires_exactly_one_candidate(self):
        one = ["/home/u/.codex/sessions/2026/rollout-1-"
               "11111111-1111-1111-1111-111111111111.jsonl"]
        two = one + ["/home/u/.codex/sessions/2026/rollout-2-"
                     "22222222-2222-2222-2222-222222222222.jsonl"]
        self.assertEqual(rc.native_from_open_files("codex", one),
                         "11111111-1111-1111-1111-111111111111")
        self.assertIsNone(rc.native_from_open_files("codex", two))


class OpencodePluginTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="env-plugin-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        environment = mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": str(self.home / ".config")})
        environment.start()
        self.addCleanup(environment.stop)
        self.plugin_dir = self.home / ".config/opencode/plugin"

    def test_installs_a_managed_plugin_and_keeps_user_files(self):
        user = self.plugin_dir / "user.js"
        self.plugin_dir.mkdir(parents=True)
        user.write_text("export const User = 1;\n")
        path = rc.install_opencode_plugin(self.home)
        self.assertEqual(path, self.plugin_dir / "remote-cli-links.js")
        self.assertIn("RC_OPENER", path.read_text())
        self.assertEqual(user.read_text(), "export const User = 1;\n")

    def test_plugin_prepends_link_bin_and_state_to_shell_environment(self):
        state = self.home / "custom-state"
        path = rc.install_opencode_plugin(self.home, state)
        source = path.read_text()
        self.assertIn(str(state / "link-bin"), source)
        self.assertIn("output.env.PATH", source)
        self.assertIn("RC_LINK_STATE", source)
        for name in ("claude", "opencode", "agy", "codex"):
            wrapper = state / "link-bin" / name
            self.assertTrue(wrapper.exists(), name)
            self.assertTrue(wrapper.stat().st_mode & 0o111, name)

    def test_never_overwrites_a_same_named_user_file(self):
        self.plugin_dir.mkdir(parents=True)
        path = self.plugin_dir / "remote-cli-links.js"
        path.write_text("// user file\n")
        self.assertIsNone(rc.install_opencode_plugin(self.home))
        self.assertEqual(path.read_text(), "// user file\n")
        rc.remove_opencode_plugin(path)
        self.assertTrue(path.exists())

    def test_removes_only_its_own_plugin(self):
        self.plugin_dir.mkdir(parents=True)
        path = rc.install_opencode_plugin(self.home)
        self.assertTrue(path.exists())
        rc.remove_opencode_plugin(path)
        self.assertFalse(path.exists())


class EnvironmentLinkIntegrationTest(unittest.TestCase):
    setUp = archive_tests.AutoArchiveTest.setUp
    open = archive_tests.AutoArchiveTest.open
    transcript = archive_tests.AutoArchiveTest.transcript
    scan = archive_tests.AutoArchiveTest.scan
    registry = archive_tests.AutoArchiveTest.registry
    value = archive_tests.AutoArchiveTest.value

    def scan_with(self, environments):
        with mock.patch.object(rc, "process_environments", return_value=environments):
            self.scan()

    def test_codex_parent_links_a_claude_child(self):
        child_id, _ = self.transcript(age=0)
        native = child_id.split(":")[-1]
        parent = str(uuid.uuid4())
        self.ps = {
            100: {"ppid": 1, "started": self.clock, "backend": "codex", "nativeId": None,
                  "headless": False},
            200: {"ppid": 100, "started": self.clock, "backend": "claude", "nativeId": native,
                  "headless": False},
        }
        self.scan_with({200: {"CODEX_THREAD_ID": parent}})
        self.assertEqual(self.bridge.session_links.parent(self.bridge.relation_key("claude", child_id)),
                         "codex:" + parent)

    def test_opencode_pid_parent_links_while_the_opener_is_alive(self):
        child_id, _ = self.transcript(age=0)
        native = child_id.split(":")[-1]
        self.ps = {
            100: {"ppid": 1, "started": self.clock, "backend": "opencode",
                  "nativeId": "ses_parent", "headless": False},
            200: {"ppid": 100, "started": self.clock, "backend": "claude", "nativeId": native,
                  "headless": False},
        }
        self.scan_with({200: {"OPENCODE_PID": "100"}})
        self.assertEqual(self.bridge.session_links.parent(self.bridge.relation_key("claude", child_id)),
                         "opencode:ses_parent")

    def test_background_session_environment_is_never_read(self):
        child_id, _ = self.transcript(age=0)
        native = child_id.split(":")[-1]
        self.registry(200, native, self.clock, kind="bg")
        self.ps = {
            100: {"ppid": 1, "started": self.clock, "backend": "codex", "nativeId": None,
                  "headless": False},
            200: {"ppid": 100, "started": self.clock, "backend": "claude", "nativeId": native,
                  "headless": False},
        }

        def read(pid):
            if pid == 200:
                self.fail("A background session environment was read")
            return {}

        with mock.patch.object(rc, "read_process_environment", side_effect=read):
            self.scan()
        self.assertIsNone(self.bridge.session_links.parent(self.bridge.relation_key("claude", child_id)))

    def test_io_failure_keeps_the_session_list(self):
        child_id, _ = self.transcript(age=0)
        native = child_id.split(":")[-1]
        self.ps = {
            100: {"ppid": 1, "started": self.clock, "backend": "codex", "nativeId": None,
                  "headless": False},
            200: {"ppid": 100, "started": self.clock, "backend": "claude", "nativeId": native,
                  "headless": False},
        }
        with mock.patch.object(rc, "read_process_environment", side_effect=OSError()), \
                mock.patch.object(rc, "process_open_files", side_effect=OSError()):
            self.scan()
        self.assertIn(child_id, {row["id"] for row in self.bridge.sessions(archived=None)})

    def test_only_allowlisted_values_reach_the_ledger_and_logs(self):
        child_id, _ = self.transcript(age=0)
        native = child_id.split(":")[-1]
        parent = str(uuid.uuid4())
        self.ps = {
            100: {"ppid": 1, "started": self.clock, "backend": "codex", "nativeId": None,
                  "headless": False, "environment": {"SECRET_TOKEN": "do-not-store"}},
            200: {"ppid": 100, "started": self.clock, "backend": "claude", "nativeId": native,
                  "headless": False, "environment": {"CODEX_THREAD_ID": parent,
                                                     "SECRET_TOKEN": "do-not-store"}},
        }
        self.scan()
        self.assertEqual(self.bridge.session_links.parent(self.bridge.relation_key("claude", child_id)),
                         "codex:" + parent)
        for path in (self.work / "state").glob("**/*"):
            if path.is_file():
                self.assertNotIn(b"do-not-store", path.read_bytes())


if __name__ == "__main__":
    unittest.main()
