"""Unit tests for opening OpenCode sessions in PC terminal via bridge."""
import os
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

from test_bridge import rc


class OpenCodeOpenTerminalTest(unittest.TestCase):
    def test_open_in_terminal_launches_opencode_session(self):
        with tempfile.TemporaryDirectory() as tmp:
            project_dir = Path(tmp) / "my-proj"
            project_dir.mkdir()
            fake_bin = Path(tmp) / ".opencode" / "bin" / "opencode"
            fake_bin.parent.mkdir(parents=True)
            fake_bin.write_text("#!/bin/sh\n", encoding="utf-8")
            fake_bin.chmod(0o755)

            bridge = object.__new__(rc.Bridge)
            bridge.lock = threading.RLock()
            bridge.check_open = lambda: None
            bridge.home = Path(tmp)

            launched = {}

            def fake_popen(cmd, **kwargs):
                launched["cmd"] = cmd
                launched["cwd"] = kwargs.get("cwd")
                return mock.MagicMock()

            with mock.patch.dict(os.environ, {"DISPLAY": ":0"}, clear=False), \
                 mock.patch.object(rc.shutil, "which", side_effect=lambda name: "/usr/bin/gnome-terminal" if name == "gnome-terminal" else None), \
                 mock.patch.object(rc.subprocess, "Popen", side_effect=fake_popen):
                res = bridge.open_in_terminal(
                    "ses_abc123",
                    body={"backend": "opencode", "directory": str(project_dir)},
                )

            self.assertTrue(res["ok"])
            self.assertEqual(res["terminal"], "gnome-terminal")
            self.assertEqual(launched["cwd"], str(project_dir))
            self.assertEqual(
                launched["cmd"],
                [
                    "/usr/bin/gnome-terminal",
                    f"--working-directory={project_dir}",
                    "--",
                    str(fake_bin),
                    "--session",
                    "ses_abc123",
                ],
            )

    def test_open_in_terminal_rejects_invalid_opencode_id(self):
        bridge = object.__new__(rc.Bridge)
        bridge.lock = threading.RLock()
        bridge.check_open = lambda: None
        bridge.home = Path("/tmp")

        with self.assertRaises(rc.ApiError) as ctx:
            bridge.open_in_terminal("ses_bad id;rm", body={"backend": "opencode"})
        self.assertEqual(ctx.exception.status, 400)


if __name__ == "__main__":
    unittest.main()
