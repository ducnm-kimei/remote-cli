"""125: an interactive child runs through rcc so the app can control it."""

import json
import os
from pathlib import Path
import pty
import select
import subprocess
import sys
import tempfile
import time
import unittest

import isolate_env  # noqa: F401  (must run before the bridge is used)
from test_bridge import ROOT

BASE_PATH = "/usr/bin:/bin:/usr/sbin:/sbin"
UUID = "11111111-1111-1111-1111-111111111111"


class TrackCliRccTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="track-", dir=ROOT / "bridge")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.state = self.root / "state"
        self.linkbin = self.state / "link-bin"
        self.linkbin.mkdir(parents=True)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.rccdir = self.root / "rcc-bin"
        self.rccdir.mkdir()
        self.home = self.root / "home"
        self.home.mkdir()
        self.cli_record = self.root / "cli.txt"
        self.rcc_record = self.root / "rcc.txt"
        self.bridge = ROOT / "bridge/rc_bridge.py"
        body = (
            "#!/bin/sh\n"
            '{ echo "args=$*"; echo "marker=${RC_RCC_INNER:-}"; echo "link=${RC_RCC_LINK:-}"; '
            'echo "opener=${RC_OPENER:-}"; echo "account=${RC_CLAUDE_ACCOUNT:-}"; '
            'echo "cwd=$(pwd)"; } >> "$CLI_RECORD"\n'
            'printf "ran\\n"\n'
            'exit "${CLI_EXIT:-0}"\n'
        )
        for name in ("claude", "opencode", "agy"):
            path = self.bin / name
            path.write_text(body)
            path.chmod(0o755)
            wrapper = self.linkbin / name
            wrapper.write_text(
                "#!/usr/bin/env bash\nset -euo pipefail\nexec %s %s --track-cli %s -- \"$@\"\n"
                % (sys.executable, self.bridge, name))
            wrapper.chmod(0o700)
        rcc = self.rccdir / "rcc"
        rcc.write_text(
            "#!/bin/sh\n"
            "# remote-cli rcc test fake\n"
            'printf "argv=%s link=%s opener=%s\\n" "$*" "${RC_RCC_LINK:-}" "${RC_OPENER:-}" >> "$RCC_RECORD"\n'
            'name="$1"; shift\nexec "$name" "$@"\n')
        rcc.chmod(0o755)

    def environment(self, rcc=True, **extra):
        parts = [str(self.linkbin)]
        if rcc:
            parts.append(str(self.rccdir))
        parts += [str(self.bin), BASE_PATH]
        env = {"PATH": os.pathsep.join(parts), "HOME": str(self.home),
               "RC_LINK_STATE": str(self.state), "RC_OPENER": "opencode:ses_parent",
               "RC_CLAUDE_ACCOUNT": "acct", "CLI_RECORD": str(self.cli_record),
               "RCC_RECORD": str(self.rcc_record), "CLI_EXIT": "7"}
        env.update(extra)
        return env

    def command(self, backend="claude", args=()):
        return [sys.executable, str(self.bridge), "--track-cli", backend, "--"] + list(args)

    def run_tty(self, args=(), backend="claude", env=None, cwd=None):
        master, slave = pty.openpty()
        process = subprocess.Popen(self.command(backend, args), stdin=slave, stdout=slave,
                                   stderr=slave, env=env, cwd=cwd)
        os.close(slave)
        output = b""
        try:
            while process.poll() is None:
                if select.select([master], [], [], 0.1)[0]:
                    try:
                        output += os.read(master, 65536)
                    except OSError:
                        break
            while select.select([master], [], [], 0)[0]:
                try:
                    chunk = os.read(master, 65536)
                except OSError:
                    break
                if not chunk:
                    break
                output += chunk
        finally:
            os.close(master)
        return process.wait(timeout=5), output

    def cli_lines(self):
        return self.cli_record.read_text().splitlines() if self.cli_record.exists() else []

    def test_interactive_tty_goes_through_rcc_and_keeps_argv_env_and_exit(self):
        code, _ = self.run_tty(["--foo", "bar"], env=self.environment(), cwd=self.root)
        self.assertEqual(code, 7)
        self.assertEqual(self.rcc_record.read_text().splitlines(),
                         ["argv=claude --foo bar link=1 opener=opencode:ses_parent"])
        lines = self.cli_lines()
        self.assertEqual(sum(line.startswith("args=") for line in lines), 1)  # no double wrap
        value = dict(line.split("=", 1) for line in lines)
        self.assertEqual(value["args"], "--foo bar")
        self.assertEqual(value["marker"], "")
        self.assertEqual(value["link"], "")
        self.assertEqual(value["opener"], "opencode:ses_parent")
        self.assertEqual(value["account"], "acct")
        self.assertEqual(value["cwd"], str(self.root))

    def test_print_mode_never_goes_through_rcc(self):
        code, _ = self.run_tty(["-p", "hi"], env=self.environment())
        self.assertEqual(code, 7)
        self.assertFalse(self.rcc_record.exists())
        self.assertIn(" -p hi", self.cli_lines()[0])

    def test_no_tty_runs_directly(self):
        done = subprocess.run(self.command(args=["hello"]), stdin=subprocess.DEVNULL,
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=self.environment(), timeout=10)
        self.assertEqual(done.returncode, 7)
        self.assertFalse(self.rcc_record.exists())
        self.assertIn("args=hello", self.cli_lines()[0])

    def test_missing_rcc_falls_back_to_the_cli(self):
        code, _ = self.run_tty(["--foo"], env=self.environment(rcc=False))
        self.assertEqual(code, 7)
        self.assertFalse(self.rcc_record.exists())
        self.assertIn("args=--foo", self.cli_lines()[0])

    def test_plain_resume_does_not_relink_and_fork_links_the_new_child(self):
        self.run_tty(["--resume", UUID], env=self.environment())
        self.assertNotIn("link=1", self.rcc_record.read_text())
        self.rcc_record.unlink()
        self.cli_record.unlink()
        self.run_tty(["--resume", UUID, "--fork-session"], env=self.environment())
        self.assertIn("link=1", self.rcc_record.read_text())

    def test_opencode_run_is_headless(self):
        code, _ = self.run_tty(["run", "hi"], backend="opencode", env=self.environment())
        self.assertEqual(code, 7)
        self.assertFalse(self.rcc_record.exists())


if __name__ == "__main__":
    unittest.main()
