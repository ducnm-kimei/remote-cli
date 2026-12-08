"""097: synthetic process output only; no installed Codex, credentials or rollouts."""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import io
import json
from pathlib import Path
import secrets
import subprocess
import threading
from types import SimpleNamespace
import unittest
from unittest import mock

import test_bridge as shared

rc = shared.rc


def completed(stdout="", stderr="", code=0):
    return subprocess.CompletedProcess([], code, stdout, stderr)


class CodexSetupTest(unittest.TestCase):
    def test_discovery_uses_codex_and_missing_is_setup_only(self):
        with mock.patch.object(Path, "home", return_value=Path(__file__).resolve().parent), \
                mock.patch.object(rc, "find_cli", return_value="fixture-codex") as lookup:
            self.assertEqual(rc.find_codex(), "fixture-codex")
            self.assertEqual(lookup.call_args.args[0], "codex")
            self.assertEqual(lookup.call_args.args[1][0].name, "codex")
        with mock.patch.object(rc.subprocess, "run") as run:
            value = rc.codex_profile(False)
            run.assert_not_called()
        self.assertFalse(value["installed"])
        self.assertTrue(value["setupOnly"])
        self.assertTrue(all(flag is False for flag in value["capabilities"].values()))

    def test_version_and_status_keep_auth_output_private(self):
        with mock.patch.object(rc.subprocess, "run", side_effect=[
                completed("codex-cli 0.161.0\n"), completed(stderr="Logged in using ChatGPT\n")]) as run:
            value = rc.codex_profile("fixture-codex", environment={})
        self.assertEqual(value["version"], "0.161.0")
        self.assertTrue(value["loggedIn"])
        self.assertEqual(value["method"], "chatgpt")
        self.assertEqual([call.args[0] for call in run.call_args_list], [
            ["fixture-codex", "--version"], ["fixture-codex", "login", "status"]])
        self.assertTrue(all(flag is False for flag in value["capabilities"].values()))
        self.assertNotIn("stderr", value)

    def test_old_unknown_prerelease_and_failed_versions_do_not_probe_login(self):
        for output, code, compatibility in [
                ("codex-cli 0.160.0", 0, "too_old"),
                ("codex-cli 0.161.0-alpha.1", 0, "unknown_version"),
                ("different-cli 0.161.0", 0, "unknown_version"),
                ("codex-cli 0.161.0", 1, "unknown_version")]:
            with self.subTest(output=output, code=code), mock.patch.object(
                    rc.subprocess, "run", return_value=completed(output, code=code)) as run:
                value = rc.codex_profile("fixture-codex", environment={})
                self.assertEqual(value["compatibility"], compatibility)
                self.assertIn("Codex", value["controlReason"])
                self.assertNotIn("loggedIn", value)
                self.assertEqual(run.call_count, 1)
                self.assertTrue(all(flag is False for flag in value["capabilities"].values()))

    def test_status_verdicts_require_exact_chatgpt_success(self):
        for result, expected in [
                (completed(stderr="Logged in using ChatGPT"), True),
                (completed("Logged in using ChatGPT"), True),
                (completed(stderr="Not logged in", code=1), False),
                (completed("Logged in using an API key"), False),
                (completed("Logged in using workload identity"), False),
                (completed("Logged in using ChatGPT", code=1), None),
                (completed("Unfamiliar protocol"), None)]:
            with mock.patch.object(rc.subprocess, "run", return_value=result):
                self.assertIs(rc.codex_login_status("fixture-codex", {})["loggedIn"], expected)
        for error in (OSError("Fixture failure"), subprocess.TimeoutExpired("fixture-codex", 20)):
            with mock.patch.object(rc.subprocess, "run", side_effect=error):
                value = rc.codex_login_status("fixture-codex", {})
                self.assertEqual(value, {"loggedIn": None, "authReason": "probe_failed"})

    def test_commands_environment_and_no_codex_key_storage(self):
        credentials = rc.BackendCredentials(Path(__file__).parent / "unused-credentials")
        self.assertEqual(credentials.command("codex", "fixture-codex", login=True),
                         ["fixture-codex", "login", "--device-auth"])
        self.assertEqual(credentials.command("codex", "fixture-codex"), ["fixture-codex", "login", "status"])
        value = secrets.token_urlsafe(24)
        environment = credentials.environment("codex", {"OPENAI_API_KEY": value, "CODEX_API_KEY": value,
            "CODEX_ACCESS_TOKEN": value, "KEEP_FIXTURE": "yes"})
        self.assertEqual(environment, {"KEEP_FIXTURE": "yes"})
        with self.assertRaises(ValueError):
            credentials.save("codex", value)
        with self.assertRaises(ValueError):
            credentials.command("future-cli", "unused")

    def test_ssh_helper_has_device_login_only_and_status_is_sanitized(self):
        args = SimpleNamespace(auth_backend="codex", auth_action="login", auth_binary="fixture-codex",
                               auth_config_dir=None)
        with mock.patch.object(rc.BackendCredentials, "save", side_effect=AssertionError("Unexpected credential write")), \
                mock.patch.object(rc.os, "execvpe") as execute:
            rc.auth_cli(args)
            self.assertEqual(execute.call_args.args[1], ["fixture-codex", "login", "--device-auth"])
            self.assertEqual(execute.call_args.args[2]["BROWSER"], "false")
        for action in ("save", "accounts"):
            args.auth_action = action
            output = io.StringIO()
            with contextlib.redirect_stdout(output), mock.patch.object(rc.subprocess, "run") as run:
                self.assertEqual(rc.auth_cli(args), 1)
                run.assert_not_called()
            self.assertIn('"error"', output.getvalue())
        args.auth_action = "status"
        output = io.StringIO()
        with contextlib.redirect_stdout(output), mock.patch.object(rc.subprocess, "run",
                return_value=completed(stderr="Logged in using ChatGPT")):
            self.assertEqual(rc.auth_cli(args), 0)
        self.assertEqual(json.loads(output.getvalue()), {"loggedIn": True, "method": "chatgpt"})


class CodexBridgeCompatibilityTest(unittest.TestCase):
    setUp = shared.BridgeTest.setUp
    tearDown = shared.BridgeTest.tearDown
    request = shared.BridgeTest.request
    create = shared.BridgeTest.create
    prompt = shared.BridgeTest.prompt
    idle = shared.BridgeTest.idle

    def test_old_app_discovery_does_not_probe_codex_and_new_discovery_stays_additive(self):
        profile = {"id": "codex", "installed": True, "version": "0.161.0", "loggedIn": True,
                   "capabilities": dict(rc.CODEX_CAPABILITIES), "setupOnly": True}
        with mock.patch.object(rc, "codex_profile", return_value=profile) as probe:
            code, old = self.request("GET", "/info")
            self.assertEqual(code, 200)
            self.assertEqual([row["id"] for row in old["backends"]], ["claude", "antigravity"])
            probe.assert_not_called()
            code, new = self.request("GET", "/info?includeCodex=1")
            self.assertEqual(code, 200)
            self.assertEqual([row["id"] for row in new["backends"]], ["claude", "antigravity", "codex"])
            self.assertTrue(new["backends"][0]["loggedIn"])
            self.assertTrue(all(flag is False for flag in new["backends"][-1]["capabilities"].values()))
            self.assertEqual(self.request("GET", "/sessions?backend=codex")[0], 502)
            self.assertEqual(self.request("POST", "/sessions", {"backend": "codex", "directory": str(self.work)})[0], 502)
        sid = self.create()
        self.assertEqual(self.prompt(sid)[0], 202)
        self.idle(sid)

    def test_slow_failing_codex_discovery_cannot_block_other_backend_requests(self):
        entered, release = threading.Event(), threading.Event()

        def held(*args):
            entered.set()
            if not release.wait(5):
                raise AssertionError("Fixture probe was not released")
            raise OSError("Private fixture discovery failure")

        with mock.patch.object(rc, "codex_profile", side_effect=held), ThreadPoolExecutor(max_workers=1) as pool:
            try:
                code, info = self.request("GET", "/info?auth=false&includeCodex=1")
                self.assertTrue(entered.wait(1))
                self.assertEqual(code, 200)
                self.assertTrue(info["backends"][-1]["discoveryPending"])
                for path in ("/info?auth=false", "/sessions?backend=claude", "/permissions"):
                    self.assertEqual(pool.submit(self.request, "GET", path).result(timeout=1)[0], 200)
            finally:
                release.set()
        for handler in self.bridge.log.handlers:
            handler.flush()
        self.assertNotIn("Private fixture discovery failure", (self.state / "bridge.log").read_text())


if __name__ == "__main__":
    unittest.main()
