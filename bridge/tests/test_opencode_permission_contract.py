"""Opt-in, read-only contract probe against an installed OpenCode server.

RC_TEST_OPENCODE_URL=http://127.0.0.1:4096 python3 -m unittest discover \
    -s bridge/tests -p test_opencode_permission_contract.py
"""
import json
import os
import unittest
from urllib.parse import urlsplit
from urllib.request import urlopen


@unittest.skipUnless(os.environ.get("RC_TEST_OPENCODE_URL"), "requires an installed OpenCode server")
class InstalledOpenCodePermissionContractTest(unittest.TestCase):
    def test_installed_v1_permission_and_global_sse_contract(self):
        base = os.environ["RC_TEST_OPENCODE_URL"].rstrip("/")
        self.assertIn(urlsplit(base).hostname, ("127.0.0.1", "localhost", "::1"))
        with urlopen(base + "/global/health", timeout=3) as response:
            health = json.load(response)
        self.assertEqual(health.get("version"), "1.19.6")
        with urlopen(base + "/doc", timeout=3) as response:
            doc = json.load(response)
        paths = doc["paths"]
        self.assertIn("get", paths["/global/event"])
        self.assertIn("get", paths["/permission"])
        reply = paths["/permission/{requestID}/reply"]["post"]
        self.assertIn('"once"', json.dumps(reply))
        self.assertIn('"directory"', json.dumps(paths["/permission"]))
        self.assertIn('"directory"', json.dumps(reply))
        self.assertIn('"permission.asked"', json.dumps(doc))
        self.assertIn('"permission.replied"', json.dumps(doc))
        with urlopen(base + "/global/event", timeout=3) as stream:
            for line in stream:
                if line.startswith(b"data:"):
                    event = json.loads(line[5:])
                    self.assertIn("payload", event)
                    self.assertEqual(event["payload"]["type"], "server.connected")
                    break
            else:
                self.fail("Global SSE ended before server.connected")


if __name__ == "__main__":
    unittest.main()
