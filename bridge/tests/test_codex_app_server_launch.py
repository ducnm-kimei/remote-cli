"""110: Codex app-server launch arguments. Uses a fake binary that mimics Codex 0.161:
the removed global approval_policy key makes it exit before answering initialize."""
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import threading
from types import SimpleNamespace
import unittest
from unittest import mock

import test_bridge as shared

rc = shared.rc

FAKE_CODEX = r'''#!{python}
import json, sys
args = sys.argv[1:]
if any(arg.startswith("approval_policy=") for arg in args):
    sys.stderr.write('Error: approval_policy = "untrusted" is no longer supported; remove this setting\n')
    sys.exit(1)
for line in sys.stdin:
    row = json.loads(line)
    if row.get("method") == "initialize":
        result = {{"userAgent": "fake/0.161.0", "codexHome": "/tmp/codex-home",
                   "platformFamily": "unix", "platformOs": "linux"}}
        sys.stdout.write(json.dumps({{"id": row["id"], "result": result}}) + "\n")
        sys.stdout.flush()
'''


class _Stub(SimpleNamespace):
    def failed(self, rpc):
        pass

    def request(self, row):
        pass

    def notification(self, method, params):
        pass


class CodexAppServerLaunchTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="codex-launch-"))
        self.binary = self.tmp / "codex"
        self.binary.write_text(FAKE_CODEX.format(python=sys.executable))
        self.binary.chmod(self.binary.stat().st_mode | stat.S_IEXEC)

    def _adapter(self):
        bridge = SimpleNamespace(state=self.tmp, closed=threading.Event(), lock=threading.RLock(),
                                 emit=lambda *a, **k: None)
        return _Stub(bridge=bridge)

    def test_fake_binary_rejects_the_removed_global_policy_key(self):
        # Guards the fake itself: the old argv must fail the way Codex 0.161 does.
        old = subprocess.run([str(self.binary), "-c", 'approval_policy="untrusted"', "app-server", "--listen",
                              "stdio://"], input="", capture_output=True, text=True, timeout=10)
        self.assertNotEqual(old.returncode, 0)
        self.assertIn("no longer supported", old.stderr)

    def test_connect_initializes_with_current_launch_arguments(self):
        adapter = self._adapter()
        rpc = rc.CodexRPC(adapter, str(self.binary), dict(os.environ))
        try:
            reply = rpc.call("initialize", {"clientInfo": {"name": "remote_cli", "version": "test"},
                                            "capabilities": {"experimentalApi": False}})
            self.assertEqual(reply["platformOs"], "linux")
            self.assertFalse(rpc.closed.is_set())
        finally:
            rpc.close()

    def test_launch_argv_has_no_global_approval_policy(self):
        adapter = self._adapter()
        seen = {}
        real_popen = subprocess.Popen

        def spy(argv, *args, **kwargs):
            seen["argv"] = list(argv)
            return real_popen(argv, *args, **kwargs)

        with mock.patch.object(rc.subprocess, "Popen", side_effect=spy):
            rpc = rc.CodexRPC(adapter, str(self.binary), dict(os.environ))
        try:
            self.assertFalse(any("approval_policy" in part for part in seen["argv"]), seen["argv"])
            self.assertIn('approvals_reviewer="user"', seen["argv"])
            self.assertFalse(any("sandbox_mode" in part for part in seen["argv"]))
        finally:
            rpc.close()


if __name__ == "__main__":
    unittest.main()
