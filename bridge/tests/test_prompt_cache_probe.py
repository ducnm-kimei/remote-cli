"""Ensure cache evidence cannot claim measurements or leak CLI auth output."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest import mock

import prompt_cache_probe as probe


class PromptCacheProbeTest(unittest.TestCase):
    def test_cli_output_is_reduced_to_version_flags_and_auth_state(self):
        private = "private-account-marker"
        responses = [(0, "2.1.337 (Claude Code)", ""),
                     (0, "--print --strict-mcp-config --mcp-config", private),
                     (1, json.dumps({"loggedIn": False, "email": private}), private)]
        with mock.patch.object(probe, "invoke", side_effect=responses):
            report = probe.survey("claude", "claude", probe.ROOT, {})
        self.assertEqual(report["version"], "2.1.337")
        self.assertEqual(report["scopedAuth"], "logged_out")
        self.assertFalse(report["helpAdvertises"]["--permission-prompt-tool"])
        self.assertNotIn(private, json.dumps(report))

    def test_scoped_paths_override_inherited_config(self):
        with tempfile.TemporaryDirectory(dir=probe.ROOT / "bridge") as temporary:
            work = Path(temporary)
            with mock.patch.dict(os.environ, {"OPENCODE_CONFIG": "inherited-config",
                                              "CLAUDE_CODE_SETTINGS_PATH": "inherited-settings"}):
                env = probe.environment(work)
            for key in ("HOME", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "OPENCODE_CONFIG_DIR",
                        "XDG_CONFIG_HOME", "XDG_CACHE_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME",
                        "TMPDIR", "CLAUDE_CODE_TMPDIR"):
                self.assertIn(work, Path(env[key]).parents)
            self.assertNotIn("OPENCODE_CONFIG", env)
            self.assertNotIn("CLAUDE_CODE_SETTINGS_PATH", env)

    def test_help_on_stderr_is_included(self):
        for name, flags in (("agy", ("acp", "--conversation", "--settings")),
                            ("opencode", ("--session", "--continue", "--model"))):
            with self.subTest(name=name), mock.patch.object(probe, "invoke", side_effect=[
                    (0, "1.5.25", ""), (0, "", " ".join(flags))]):
                report = probe.survey(name, name, probe.ROOT, {})
            self.assertTrue(all(report["helpAdvertises"].values()))

    def test_missing_or_unauthenticated_cli_never_starts_a_model(self):
        for installed in (False, True):
            with self.subTest(installed=installed), mock.patch.object(probe, "discover", return_value="cli"), \
                    mock.patch.object(probe, "survey", return_value={"installed": installed, "scopedAuth": "logged_out"}), \
                    mock.patch.object(probe, "invoke", side_effect=AssertionError("Unexpected model request")):
                report = probe.preflight()
            self.assertEqual(report["modelRequests"], 0)
            self.assertEqual(report["experiment"]["status"], "not_measured")
            self.assertIsNone(report["experiment"]["cache_creation_input_tokens"])
            self.assertIsNone(report["experiment"]["cache_read_input_tokens"])

    def test_preflight_command_list_cannot_send_prompts(self):
        allowed = {("--version",), ("--help",), ("auth", "status", "--json"),
                   ("exec", "resume", "--help"), ("login", "status"), ("run", "--help")}
        def invoke(binary, args, work, env):
            self.assertIn(tuple(args), allowed)
            return 0, "{}", ""
        with mock.patch.object(probe, "invoke", side_effect=invoke):
            for name in ("claude", "agy", "codex", "opencode"):
                probe.survey(name, name, probe.ROOT, {})

    def test_timeout_does_not_return_raw_output(self):
        error = subprocess.TimeoutExpired("cli", probe.TIMEOUT, output="private", stderr="private")
        with mock.patch.object(probe.subprocess, "run", side_effect=error):
            self.assertEqual(probe.invoke("cli", ["--help"], probe.ROOT, {}), (None, "", ""))


if __name__ == "__main__":
    unittest.main()
