"""087: install, update, aliases and removal of rcc in a temporary HOME."""

import contextlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

from test_rcc import RCC, rcc

ROOT = RCC.parents[1]


class SetupTest(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.home = Path(temporary.name).resolve() / "home"
        self.home.mkdir()
        self.launcher = self.home / ".local/bin/rcc"

    def setup_action(self, action, platform="linux", shell="/bin/bash", path="/usr/bin"):
        output = io.StringIO()
        with mock.patch.dict(os.environ, {"HOME": str(self.home), "SHELL": shell, "PATH": path}), \
                mock.patch.object(rcc.sys, "platform", platform), contextlib.redirect_stdout(output):
            self.assertEqual(rcc.setup(action), 0)
        return json.loads(output.getvalue())

    def read(self, name):
        return (self.home / name).read_text()

    def test_first_install_second_install_and_update(self):
        value = self.setup_action("install")
        self.assertEqual((value["installed"], value["conflict"], value["inPath"]), (True, False, False))
        self.assertTrue(os.access(str(self.launcher), os.X_OK))
        before = self.launcher.stat().st_mtime_ns
        self.setup_action("install")
        self.assertEqual(self.launcher.stat().st_mtime_ns, before)
        self.launcher.write_text("#!/bin/sh\n%s\n# old\n" % rcc.LAUNCHER_MARK)
        self.setup_action("install")
        self.assertEqual(self.launcher.read_text(), rcc.LAUNCHER)
        self.assertTrue(self.setup_action("status", path=str(self.launcher.parent))["inPath"])

    def test_a_foreign_file_with_the_same_name_is_kept(self):
        self.launcher.parent.mkdir(parents=True)
        self.launcher.write_text("mine\n")
        value = self.setup_action("install")
        self.assertEqual((value["installed"], value["conflict"]), (False, True))
        self.assertEqual(self.launcher.read_text(), "mine\n")
        self.assertEqual(self.setup_action("alias-on")["error"], "not_installed")
        self.assertFalse((self.home / ".bashrc").exists())

    def test_launcher_runs_the_cli_directly_when_rcc_is_gone(self):
        self.setup_action("install")
        done = subprocess.run([str(self.launcher), "echo", "direct"], stdout=subprocess.PIPE, timeout=10,
                              env=dict(os.environ, HOME=str(self.home)))
        self.assertEqual((done.returncode, done.stdout), (0, b"direct\n"))

    def test_linux_aliases_share_the_block_without_duplicates(self):
        (self.home / ".bashrc").write_text(
            "export A=1\n# >>> remote-cli >>>\nalias oc='opencode attach x'\n# <<< remote-cli <<<\nexport B=2\n")
        (self.home / ".zshrc").write_text("alias claude='claude --mine'\n")
        self.setup_action("install")
        self.setup_action("alias-on")
        value = self.setup_action("alias-on")
        self.assertEqual(value["aliases"], {"claude": "user", "agy": "on", "opencode": "on"})
        bashrc = self.read(".bashrc")
        self.assertEqual((bashrc.count("# >>> remote-cli >>>"), bashrc.count("alias agy=")), (1, 1))
        self.assertNotIn("alias claude=", bashrc)
        self.assertIn("alias oc=", bashrc)
        self.assertTrue(self.read(".zshrc").startswith("alias claude='claude --mine'\n"))
        self.setup_action("alias-off")
        self.assertEqual(self.read(".bashrc"), "export A=1\n# >>> remote-cli >>>\nalias oc='opencode attach x'\n"
                                               "# <<< remote-cli <<<\nexport B=2\n")
        self.assertNotIn("remote-cli", self.read(".zshrc"))

    def test_alias_really_runs_through_the_launcher(self):
        self.setup_action("install")
        self.setup_action("alias-on")
        script = "shopt -s expand_aliases\nsource ~/.bashrc 2>/dev/null || source ~/.bash_profile\nalias claude\n"
        done = subprocess.run(["bash", "-c", script], stdout=subprocess.PIPE, timeout=10,
                              env=dict(os.environ, HOME=str(self.home)))
        self.assertIn(b'"$HOME/.local/bin/rcc" claude', done.stdout)

    def test_macos_files_symlinks_and_existing_profile(self):
        real = self.home / "dotfiles-zshrc"
        real.write_text("export A=1")
        real.chmod(0o600)
        (self.home / ".zshrc").symlink_to(real)
        (self.home / ".profile").write_text("export P=1\n")
        (self.home / ".bashrc").write_text("untouched\n")
        self.setup_action("install", "darwin")
        self.setup_action("alias-on", "darwin")
        self.assertTrue((self.home / ".zshrc").is_symlink())
        self.assertEqual(real.stat().st_mode & 0o777, 0o600)
        self.assertIn("alias claude=", real.read_text())
        self.assertFalse((self.home / ".bash_profile").exists())
        self.assertEqual(self.read(".bashrc"), "untouched\n")

    def test_macos_creates_the_file_of_the_login_shell(self):
        self.setup_action("install", "darwin", "/bin/zsh")
        self.setup_action("alias-on", "darwin", "/bin/zsh")
        self.assertIn("alias claude=", self.read(".zshrc"))

    def test_broken_markers_change_nothing(self):
        (self.home / ".bashrc").write_text("# >>> remote-cli >>>\nkeep\n")
        (self.home / ".zshrc").write_text("fine\n")
        value = self.setup_action("install")
        self.assertEqual((value["installed"], value.get("error")), (True, "broken_markers"))
        self.assertEqual(self.setup_action("alias-on")["error"], "broken_markers")
        self.assertEqual((self.read(".bashrc"), self.read(".zshrc")),
                         ("# >>> remote-cli >>>\nkeep\n", "fine\n"))

    def test_install_enables_aliases_and_alias_off_survives_reinstall(self):
        (self.home / ".bashrc").write_text("export A=1\n")
        self.assertEqual(self.setup_action("install")["aliases"],
                         {"claude": "on", "agy": "on", "opencode": "on"})
        self.setup_action("alias-off")
        marker = self.home / ".local/state/remote-cli/aliases-off"
        self.assertTrue(marker.exists())
        self.assertEqual(self.setup_action("install")["aliases"],
                         {"claude": "off", "agy": "off", "opencode": "off"})
        self.setup_action("alias-on")
        self.assertFalse(marker.exists())
        self.assertEqual(self.setup_action("install")["aliases"],
                         {"claude": "on", "agy": "on", "opencode": "on"})

    def test_a_write_failure_still_installs_the_launcher(self):
        with mock.patch.object(rcc, "set_aliases", side_effect=OSError("denied")):
            value = self.setup_action("install")
        self.assertEqual((value["installed"], value.get("error")), (True, "write_failed"))
        self.assertTrue(os.access(str(self.launcher), os.X_OK))


class ServerScriptTest(unittest.TestCase):
    """install.sh and uninstall.sh with service tools replaced by stubs."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        work = Path(temporary.name).resolve()
        self.home, self.stubs = work / "home", work / "stubs"
        self.home.mkdir()
        self.stubs.mkdir()
        self.stub("launchctl", "exit 1")
        self.stub("systemctl", "exit 1")
        self.stub("curl", "exit 1")
        self.stub("opencode", "echo 1.0.0")

    def stub(self, name, body):
        path = self.stubs / name
        path.write_text("#!/bin/sh\n%s\n" % body)
        path.chmod(0o755)

    def script(self, name, platform, *arguments):
        self.stub("uname", "echo %s" % platform)
        environment = dict(os.environ, HOME=str(self.home), PATH="%s:/usr/bin:/bin" % self.stubs)
        return subprocess.run(["bash", str(ROOT / "server" / name)] + list(arguments), env=environment,
                              stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=30, text=True)

    def test_uninstall_removes_only_what_this_project_wrote(self):
        for platform in ("Linux", "Darwin"):
            with self.subTest(platform=platform):
                launcher = self.home / ".local/bin/rcc"
                app = self.home / ".local/share/remote-cli/rcc/rcc.py"
                sockets = self.home / ".remotecli/pty"
                for path in (launcher, app, sockets / "1.sock", sockets / "1.json"):
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text(rcc.LAUNCHER)
                block = ("before\n# >>> remote-cli >>>\nalias claude='x'  # rcc\n# <<< remote-cli <<<\n")
                (self.home / ".bash_profile").write_text(block)
                marker = self.home / ".local/state/remote-cli/aliases-off"
                marker.parent.mkdir(parents=True, exist_ok=True)
                marker.write_text("off\n")
                done = self.script("uninstall.sh", platform)
                self.assertEqual(done.returncode, 0, done.stdout)
                self.assertEqual([path.exists() for path in (launcher, app, sockets, marker)],
                                 [False] * 4)
                self.assertEqual((self.home / ".bash_profile").read_text(), "before\n")
        launcher.write_text("mine\n")
        self.script("uninstall.sh", "Linux")
        self.assertEqual(launcher.read_text(), "mine\n")

    def test_installer_keeps_rcc_aliases(self):
        (self.home / ".zshrc").write_text(
            "# >>> remote-cli >>>\nalias oc='old'\nalias claude='x'  # rcc\n# <<< remote-cli <<<\n")
        done = self.script("install.sh", "Darwin", "--dry-run")
        self.assertEqual(done.returncode, 0, done.stdout)
        written = done.stdout.split(".zshrc ---")[-1]
        self.assertIn("alias claude='x'  # rcc", done.stdout)
        self.assertNotIn("alias oc='old'", written)

    def test_installer_never_adds_rcc_aliases_itself(self):
        (self.home / ".zshrc").write_text("export A=1\n")
        done = self.script("install.sh", "Darwin", "--dry-run")
        self.assertEqual(done.returncode, 0, done.stdout)
        for name in ("claude", "agy", "opencode"):
            self.assertNotIn("alias %s=" % name, done.stdout)

    def test_installer_drops_rcc_aliases_after_refusal(self):
        (self.home / ".zshrc").write_text(
            "# >>> remote-cli >>>\nalias claude='x'  # rcc\n# <<< remote-cli <<<\n")
        marker = self.home / ".local/state/remote-cli/aliases-off"
        marker.parent.mkdir(parents=True, exist_ok=True)
        marker.write_text("off\n")
        done = self.script("install.sh", "Darwin", "--dry-run")
        self.assertEqual(done.returncode, 0, done.stdout)
        self.assertNotIn("alias claude=", done.stdout)


if __name__ == "__main__":
    unittest.main()
