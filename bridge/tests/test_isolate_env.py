import json
import os
from pathlib import Path
import subprocess
import sys
import unittest

import isolate_env  # noqa: F401

TESTS = Path(__file__).resolve().parent


class IsolateEnvTest(unittest.TestCase):
    def test_importing_the_shared_helpers_drops_the_runners_session_and_accounts(self):
        inherited = ("ANTHROPIC_API_KEY", "CLAUDE_CONFIG_DIR", "CLAUDE_CODE_SESSION_ID", "CODEX_HOME",
                     "RC_OPENER", "RC_LINK_STATE", "RC_CLAUDE_ACCOUNT", "GEMINI_API_KEY",
                     "GOOGLE_APPLICATION_CREDENTIALS", "CLOUDSDK_CONFIG", "OPENCODE_SERVER_PASSWORD",
                     "RCC_AGY_ACCOUNT")
        wrappers = os.path.join(os.sep, "inherited", "link-bin")
        environment = dict(os.environ, PYTHONDONTWRITEBYTECODE="1", RC_BRIDGE_SMOKE="0",
                           PATH=wrappers + os.pathsep + os.environ["PATH"],
                           **{name: "/inherited" for name in inherited})
        program = (
            "import json, os, sys; sys.path.insert(0, sys.argv[1]); import test_bridge; "
            "print(json.dumps(dict(os.environ)))"
        )

        result = subprocess.run([sys.executable, "-c", program, str(TESTS)], env=environment,
                                capture_output=True, text=True, timeout=30)

        self.assertEqual(result.returncode, 0, result.stderr)
        seen = json.loads(result.stdout)
        self.assertEqual([name for name in inherited if name in seen], [])
        self.assertNotIn(wrappers, seen["PATH"].split(os.pathsep))
        self.assertEqual(seen["RC_BRIDGE_SMOKE"], "0")
        home = Path(seen["HOME"])
        self.assertTrue(home.is_relative_to(TESTS.parent))
        self.assertNotEqual(home, Path(os.environ["HOME"]))
        for name in ("XDG_DATA_HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME"):
            self.assertTrue(Path(seen[name]).is_relative_to(home), name)
        self.assertEqual(Path(seen["TMPDIR"]), TESTS.parent)
        self.assertEqual(seen["RC_OPENCODE_URL"], "http://127.0.0.1:0")
        self.assertTrue(Path(seen["SHELL"]).is_relative_to(home))

    def test_login_shell_cannot_restore_the_hosts_cli_search_path(self):
        result = subprocess.run([os.environ["SHELL"], "-lc", 'printf "%s" "$PATH"'],
                                capture_output=True, text=True, check=True, timeout=5)
        self.assertEqual(result.stdout, os.environ["PATH"])

    def test_isolate_removes_ambient_auth_but_keeps_explicit_smoke_opt_ins(self):
        environment = {
            "HOME": "unchanged",
            "GEMINI_API_KEY": "fixture",
            "GOOGLE_API_KEY": "fixture",
            "XDG_DATA_HOME": "inherited-data",
            "RC_BRIDGE_SMOKE": "0",
        }
        isolate_env.isolate(environment)
        self.assertEqual(environment, {"HOME": "unchanged", "RC_BRIDGE_SMOKE": "0"})


if __name__ == "__main__":
    unittest.main()
