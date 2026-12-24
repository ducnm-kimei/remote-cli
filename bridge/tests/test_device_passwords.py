"""Bridge accepts one password per device without restarts (task 156)."""

import base64
import http.client
import json
import os
from pathlib import Path
import shutil
import socket
import stat
import subprocess
import sys
import tempfile
import time
import unittest

import isolate_env  # noqa: F401

SCRIPT = Path(__file__).resolve().parents[1] / "rc_bridge.py"


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


class DevicePasswordsTest(unittest.TestCase):
    def setUp(self):
        self.home = Path(tempfile.mkdtemp(prefix="dp"))
        # Relative HOME keeps Unix sockets below Darwin's path limit when the
        # entire fixture lives inside a deeply nested worktree.
        self.env = {"HOME": ".", "TMPDIR": str(self.home), "SHELL": "/bin/sh",
                    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
        self.processes = []
        self.addCleanup(shutil.rmtree, str(self.home), True)
        self.addCleanup(self.stop_all)

    def stop_all(self):
        for process in self.processes:
            if process.poll() is None:
                process.terminate()
                try:
                    process.wait(timeout=15)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()

    def start(self, password, port):
        process = subprocess.Popen([sys.executable, str(SCRIPT), "--port", str(port)],
                                   stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL, cwd=str(self.home), env=self.env)
        self.processes.append(process)
        process.stdin.write((password + "\n").encode())
        process.stdin.close()
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline:
            self.assertIsNone(process.poll(), "bridge exited")
            if self.status(port, password) == 200:
                return process
            time.sleep(0.1)
        self.fail("bridge did not start")

    def status(self, port, password):
        auth = "Basic " + base64.b64encode(("rc:" + password).encode()).decode()
        try:
            connection = http.client.HTTPConnection("127.0.0.1", port, timeout=5)
            connection.request("GET", "/info?auth=false", headers={"Authorization": auth})
            response = connection.getresponse()
            response.read()
            return response.status
        except OSError:
            return None

    def register(self, password):
        return subprocess.run([sys.executable, str(SCRIPT), "--register-password"],
                              input=(password + "\n").encode(), env=self.env, cwd=str(self.home),
                              capture_output=True, timeout=60)

    @property
    def store(self):
        return self.home / ".local/state/remote-cli/passwords.json"

    def test_two_passwords_and_file_hygiene(self):
        port = free_port()
        self.start("A" * 40, port)
        result = self.register("B" * 40)
        self.assertEqual(result.returncode, 0)
        self.assertNotIn(b"B" * 40, result.stdout + result.stderr)
        self.assertEqual(self.status(port, "A" * 40), 200)
        self.assertEqual(self.status(port, "B" * 40), 200)
        self.assertEqual(self.status(port, "C" * 40), 401)
        raw = self.store.read_text()
        self.assertNotIn("A" * 40, raw)
        self.assertNotIn("B" * 40, raw)
        self.assertEqual(stat.S_IMODE(self.store.stat().st_mode), 0o600)
        log = (self.home / ".local/state/remote-cli/bridge.log").read_text()
        self.assertNotIn("A" * 40, log)
        self.assertNotIn("B" * 40, log)
        self.assertNotIn("Authorization", log)
        self.assertIn("auth.failed", log)

    def test_concurrent_registration_keeps_both(self):
        processes = [subprocess.Popen([sys.executable, str(SCRIPT), "--register-password"],
                                      stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                      env=self.env, cwd=str(self.home)) for _ in range(2)]
        for process, password in zip(processes, ("X" * 40, "Y" * 40)):
            process.stdin.write((password + "\n").encode())
            process.stdin.close()
        for process in processes:
            self.assertEqual(process.wait(timeout=60), 0)
        port = free_port()
        self.start("Z" * 40, port)
        self.assertEqual(self.status(port, "X" * 40), 200)
        self.assertEqual(self.status(port, "Y" * 40), 200)

    def test_more_than_sixteen_drops_oldest(self):
        passwords = ["p%02d" % i + "q" * 36 for i in range(18)]
        for password in passwords:
            self.assertEqual(self.register(password).returncode, 0)
        port = free_port()
        self.start("Z" * 40, port)
        self.assertEqual(self.status(port, passwords[-1]), 200)
        self.assertEqual(self.status(port, passwords[0]), 401)

    def test_restart_keeps_registered_passwords(self):
        port = free_port()
        first = self.start("A" * 40, port)
        self.register("B" * 40)
        first.terminate()
        first.wait(timeout=30)
        self.start("C" * 40, port)
        for password in ("A" * 40, "B" * 40, "C" * 40):
            self.assertEqual(self.status(port, password), 200)

    def test_alternating_devices_never_401(self):
        port = free_port()
        process = self.start("A" * 40, port)
        self.register("B" * 40)
        for index in range(10):
            self.assertEqual(self.status(port, ("A", "B")[index % 2] * 40), 200)
        self.assertIsNone(process.poll())


if __name__ == "__main__":
    unittest.main()
