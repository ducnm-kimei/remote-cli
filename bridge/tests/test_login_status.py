import json
import os
from pathlib import Path
import secrets
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from test_bridge import rc, ROOT


class LoginStatusTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="login-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.env = {"HOME": str(self.home), "PATH": os.environ["PATH"]}
        self.credentials = rc.BackendCredentials(self.home / "credentials")

    def probe_output(self, output, interactive=True):
        fake = self.home / "agy"
        fake.write_text("#!" + sys.executable + "\nimport signal, sys\n"
                        "if len(sys.argv) > 1:\n"
                        " print('unknown command: login', file=sys.stderr)\n"
                        " sys.exit(2)\n"
                        "print(" + repr(output) + ", flush=True)\n" +
                        ("signal.pause()\n" if interactive else ""))
        fake.chmod(0o700)
        return rc.agy_login_status(str(fake), self.env)

    def test_gemini_and_google_env_keys_are_configured_without_starting_cli(self):
        for name in ("GEMINI_API_KEY", "GOOGLE_API_KEY"):
            with mock.patch.object(rc.subprocess, "Popen") as launch:
                self.assertTrue(rc.agy_login_status("unused", dict(self.env, **{name: secrets.token_urlsafe(24)})))
                launch.assert_not_called()

    def test_gemini_oauth_file_is_configured_but_empty_or_invalid_file_is_unknown(self):
        path = self.home / ".gemini/oauth_creds.json"
        path.parent.mkdir()
        for content in ("{}", "invalid"):
            path.write_text(content)
            self.assertIsNone(self.probe_output("Unfamiliar renderer", interactive=False))
        path.write_text(json.dumps({"refresh_token": secrets.token_urlsafe(24)}))
        with mock.patch.object(rc.subprocess, "run", return_value=subprocess.CompletedProcess(
                [], 2, "", "unknown command: login")), mock.patch.object(rc.subprocess, "Popen") as launch:
            self.assertTrue(rc.agy_login_status("unused", self.env))
            launch.assert_not_called()

    def test_vertex_requires_adc_and_does_not_treat_false_env_as_enabled(self):
        path = self.home / ".config/gcloud/application_default_credentials.json"
        path.parent.mkdir(parents=True)
        path.write_text(json.dumps({"refresh_token": secrets.token_urlsafe(24), "type": "authorized_user"}))
        for value in ("true", "True", "1"):
            self.assertTrue(rc.agy_login_status("unused", dict(self.env, GOOGLE_GENAI_USE_VERTEXAI=value)))
        self.env["GOOGLE_GENAI_USE_VERTEXAI"] = "false"
        self.assertIsNone(self.probe_output("Unfamiliar renderer", interactive=False))
        path.unlink()
        self.env["GOOGLE_GENAI_USE_VERTEXAI"] = "true"
        self.assertIsNone(self.probe_output("Unfamiliar renderer", interactive=False))
        path.write_text(json.dumps({"private_key": secrets.token_urlsafe(24)}))
        self.assertTrue(rc.agy_login_status("unused", dict(self.env, GOOGLE_APPLICATION_CREDENTIALS=str(path))))

    def test_unmatched_output_is_unknown_oauth_or_sign_in_is_logged_out(self):
        self.assertIsNone(self.probe_output("Unfamiliar renderer", interactive=False))
        self.assertFalse(self.probe_output("https://accounts.google.com/o/oauth2/auth?state=fixture"))
        self.assertFalse(self.probe_output("Sign in to continue"))
        self.assertFalse(self.probe_output("Select authentication method"))
        self.assertFalse(self.probe_output("Choose an auth method"))
        self.assertTrue(self.probe_output("Signed in as fixture"))

    def test_account_switch_menu_is_not_evidence_of_logged_out(self):
        self.assertIsNone(self.probe_output("Sign in with another account", interactive=False))
        self.assertIsNone(self.probe_output("Sign-in settings", interactive=False))
        self.assertTrue(self.probe_output("Signed in as fixture\nSign in with another account"))

    def test_agy_multiline_banner_with_email_and_plan_is_logged_in(self):
        self.assertTrue(self.probe_output(
            "Welcome to the Antigravity CLI. You are currently not signed in.\n"
            "Signing in...\n"
            "Antigravity CLI 1.5.25\n"
            "fixture@example.com\n"
            "Gemini 4 Neon (Medium)\n"
            "? for shortcuts  Gemini 4 Neon · medium (Google AI Ultra)\n"))

    def test_claude_status_uses_twenty_seconds_and_accepts_configured_providers(self):
        for value, expected in (
                ({"loggedIn": False, "authMethod": "none", "apiProvider": "firstParty"}, False),
                ({"loggedIn": False, "authMethod": "api_key"}, True),
                ({"loggedIn": False, "authMethod": "none", "apiProvider": "bedrock"}, True),
                ({"loggedIn": False, "apiProvider": "vertex"}, True),
                ({"loggedIn": True}, True), ({}, None)):
            with mock.patch.object(rc.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, json.dumps(value), "")) as run:
                self.assertIs(self.credentials.status("claude", "claude", self.env)["loggedIn"], expected)
                self.assertEqual(run.call_args.kwargs["timeout"], 20)
                self.assertEqual(run.call_args.args[0], ["claude", "auth", "status", "--json"])
