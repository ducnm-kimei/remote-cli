"""111: a failed Codex handshake must not block the adapter forever.

Uses a fake codex binary: it answers schema generation and initialize like Codex 0.161, and
exits with a diagnostic on stderr while a marker file exists (a transient launch failure)."""
import hashlib
import os
from pathlib import Path
import stat
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest import mock

import test_bridge as shared

rc = shared.rc

SCHEMA = b'{"fake": "schema"}'

FAKE_CODEX = r'''#!{python}
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
if args[:3] == ["app-server", "generate-json-schema", "--out"]:
    Path(args[3], "codex_app_server_protocol.v2.schemas.json").write_bytes({schema!r})
    sys.exit(0)
if os.path.exists({marker!r}):
    sys.stderr.write("Error: token sk-test-SECRET-VALUE-1234567890 rejected\n")
    sys.exit(1)
for line in sys.stdin:
    row = json.loads(line)
    if row.get("method") == "initialize":
        result = {{"userAgent": "fake/0.161.0", "codexHome": "/tmp/codex-home",
                   "platformFamily": "unix", "platformOs": "linux"}}
        sys.stdout.write(json.dumps({{"id": row["id"], "result": result}}) + "\n")
        sys.stdout.flush()
'''


class _Bridge(SimpleNamespace):
    def __init__(self, **kwargs):
        super().__init__(**kwargs)
        self.lines = []
        self.log = SimpleNamespace(info=lambda fmt, *args: self.lines.append(fmt % args))


class CodexUnsupportedRetryTest(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="codex-retry-"))
        self.marker = self.tmp / "broken"
        self.binary = self.tmp / "codex"
        self.binary.write_text(FAKE_CODEX.format(python=sys.executable, schema=SCHEMA, marker=str(self.marker)))
        self.binary.chmod(self.binary.stat().st_mode | stat.S_IEXEC)
        self.bridge = _Bridge(codex_binary=str(self.binary), state=self.tmp, closed=threading.Event(),
                              lock=threading.RLock(), emit=lambda *a, **k: None,
                              credentials=SimpleNamespace(environment=lambda name: dict(os.environ)))
        self.adapter = rc.CodexAdapter(self.bridge)
        # Notifications are not under test here; the real handlers need a full bridge.
        self.adapter.notification = lambda method, params: None
        self.adapter.request = lambda row: None
        self.adapter.failed = lambda rpc: None
        profile = {"installed": True, "version": rc.CODEX_MIN_VERSION, "binary": str(self.binary)}
        self.patches = [
            mock.patch.object(rc, "codex_profile", lambda *a, **k: dict(profile)),
            mock.patch.object(rc, "CODEX_PROTOCOLS", {hashlib.sha256(SCHEMA).hexdigest(): rc.CODEX_PROTOCOL}),
        ]
        for patch in self.patches:
            patch.start()

    def tearDown(self):
        for patch in self.patches:
            patch.stop()
        if self.adapter.rpc is not None:
            self.adapter.rpc.close()

    def test_transient_failure_does_not_block_forever(self):
        self.marker.write_text("broken")
        with mock.patch.object(rc, "CODEX_UNSUPPORTED_COOLDOWN", 0.3):
            with self.assertRaises(rc.ApiError) as first:
                self.adapter.connect()
            self.assertEqual(first.exception.code, "codex_protocol_unsupported")
            self.assertTrue(self.adapter.unsupported)
            # The reason is kept for diagnosis, with the secret-looking token redacted.
            logged = " ".join(self.bridge.lines)
            self.assertIn("codex.connect_failed", logged)
            self.assertIn("rejected", logged)
            self.assertNotIn("SECRET-VALUE", logged)

            self.marker.unlink()
            with self.assertRaises(rc.ApiError):
                self.adapter.connect()  # still inside the cooldown
            time.sleep(0.4)
            self.assertFalse(self.adapter.unsupported)
            rpc = self.adapter.connect()  # cooldown over: probe again and succeed
            self.assertFalse(rpc.closed.is_set())

    def test_cooldown_is_time_limited_not_a_permanent_latch(self):
        self.adapter.unsupported = True
        self.assertTrue(self.adapter.unsupported)
        self.adapter.unsupported = False
        with mock.patch.object(rc, "CODEX_UNSUPPORTED_COOLDOWN", 0):
            self.adapter.unsupported = True
            self.assertFalse(self.adapter.unsupported)

    def test_requests_during_cooldown_do_not_extend_it(self):
        self.adapter.unsupported = True
        deadline = self.adapter._unsupported_until
        self.adapter.unsupported = True
        self.assertEqual(self.adapter._unsupported_until, deadline)

    def test_closed_rpc_is_replaced_instead_of_failing_forever(self):
        rpc = self.adapter.connect()
        rpc.close()
        replacement = self.adapter.connect()
        self.assertIsNot(replacement, rpc)
        self.assertFalse(replacement.closed.is_set())


if __name__ == "__main__":
    unittest.main()
