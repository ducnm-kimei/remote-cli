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
                     "RC_OPENER", "RC_LINK_STATE", "RC_CLAUDE_ACCOUNT")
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


if __name__ == "__main__":
    unittest.main()
