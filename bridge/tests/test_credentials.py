import importlib.util
import json
import os
from pathlib import Path
import secrets
import stat
import tempfile
import unittest
from unittest import mock

import isolate_env  # noqa: F401  (must run before the bridge is used)

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("credential_bridge", str(ROOT / "bridge/rc_bridge.py"))
rc = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(rc)


class CredentialTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="t-auth-", dir=str(ROOT / "bridge"))
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.credentials = rc.BackendCredentials(self.work / "credentials")
        self.key = secrets.token_urlsafe(32)

    def test_atomic_private_key_file_and_environment(self):
        self.credentials.save("claude", self.key)
        path = self.credentials.path("claude")
        self.assertEqual(stat.S_IMODE(path.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(path.parent.stat().st_mode), 0o700)
        self.assertTrue(self.credentials.environment("claude")["ANTHROPIC_API_KEY"] == self.key)
        self.assertEqual(self.credentials.status("claude", "unused"), {"loggedIn": True, "method": "apiKey"})
        self.assertEqual(list(path.parent.iterdir()), [path])
        self.credentials.save("claude")
        with mock.patch.dict(os.environ, {"ANTHROPIC_API_KEY": self.key, "CLAUDE_CODE_OAUTH_TOKEN": self.key}):
            environment = self.credentials.environment("claude")
        self.assertNotIn("ANTHROPIC_API_KEY", environment)
        self.assertNotIn("CLAUDE_CODE_OAUTH_TOKEN", environment)

    def test_agy_key_sets_provider_and_preserves_existing_settings(self):
        self.credentials.agy_settings.write_text(json.dumps({"colorScheme": "dark", "model": "existing"}))
        self.credentials.save("antigravity", self.key)
        value = json.loads(self.credentials.agy_settings.read_text())
        self.assertEqual(value, {"colorScheme": "dark", "model": "existing", "modelProvider": "gemini"})
        self.assertTrue(self.credentials.environment("antigravity")["GEMINI_API_KEY"] == self.key)
        self.assertEqual(self.credentials.command("antigravity", "agy"), ["agy", "login", "--status"])
        self.credentials.save("antigravity")
        self.assertEqual(json.loads(self.credentials.agy_settings.read_text())["modelProvider"], "")

    def test_unsafe_key_files_and_backend_traversal_fail_closed(self):
        for key in ("", "line\nbreak", "white space", "a" * 8193):
            with self.assertRaises(ValueError):
                self.credentials.save("claude", key)
        with self.assertRaises(ValueError):
            self.credentials.save("../unexpected", self.key)
        self.credentials.save("claude", self.key)
        path = self.credentials.path("claude")
        path.chmod(0o644)
        with self.assertRaises(ValueError):
            self.credentials.read("claude")
        path.unlink()
        target = self.work / "unrelated"
        target.write_text("unchanged")
        path.symlink_to(target)
        with self.assertRaises(OSError):
            self.credentials.read("claude")
        self.credentials.save("claude", self.key)
        self.assertFalse(path.is_symlink())
        self.assertEqual(target.read_text(), "unchanged")

    def test_bridge_hot_reloads_key_without_logging_it(self):
        bridge = rc.Bridge(secrets.token_urlsafe(32), state=self.work / "state", projects=self.work / "projects", binary="unused", agy_binary=False)
        self.addCleanup(bridge.close)
        with mock.patch.object(rc.subprocess, "run") as run:
            run.return_value.stdout = '{"loggedIn":false}'
            self.assertFalse(bridge.info()["backends"][0]["loggedIn"])
            bridge.credentials.save("claude", self.key)
            self.assertTrue(bridge.info()["backends"][0]["loggedIn"])
            self.assertTrue(bridge.credentials.environment("claude")["ANTHROPIC_API_KEY"] == self.key)
        for handler in bridge.log.handlers:
            handler.flush()
        self.assertNotIn(self.key, (bridge.state / "bridge.log").read_text())

    def test_account_commands_and_agy_status_never_treat_unknown_as_success(self):
        self.assertEqual(self.credentials.command("claude", "claude", login=True), ["claude", "auth", "login"])
        self.assertEqual(self.credentials.command("antigravity", "agy", login=True), ["agy", "login", "--no-browser"])
        with mock.patch.object(rc, "agy_login_status_detail", return_value={"loggedIn": None}):
            self.assertIsNone(self.credentials.status("antigravity", "agy")["loggedIn"])
        with mock.patch.object(rc, "agy_login_status_detail", return_value={"loggedIn": True}):
            self.assertTrue(self.credentials.status("antigravity", "agy")["loggedIn"])
