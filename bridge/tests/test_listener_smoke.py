"""Isolated macOS listener upgrade; opt in after the regular verification suite."""

import base64
import http.client
import json
import os
from pathlib import Path
import secrets
import shlex
import shutil
import socket
import subprocess
import sys
import threading
import time
import unittest

import isolate_env  # noqa: F401  (must run before the bridge is used)


ROOT = Path(__file__).resolve().parents[2]


@unittest.skipUnless(sys.platform == "darwin" and os.environ.get("RC_BRIDGE_LISTENER_SMOKE") == "1",
                     "Set RC_BRIDGE_LISTENER_SMOKE=1 on macOS to test /usr/bin/python3 listeners")
class ListenerSmokeTest(unittest.TestCase):
    def test_reexec_listener_can_be_replaced_and_restarted_without_a_version_change(self):
        # Keep HOME short: macOS Unix-domain socket paths are limited to 104 bytes.
        home = ROOT / "bridge" / ("l" + secrets.token_hex(2))
        home.mkdir(mode=0o700)
        processes = []
        reapers = []
        environment = {"HOME": str(home), "TMPDIR": str(home), "SHELL": "/bin/sh",
                       "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
        script = home / ".local/share/remote-cli/bridge/rc_bridge.py"
        source = (ROOT / "bridge/rc_bridge.py").read_text()
        old_source = source.replace(r'python(?:3(?:\.\d+)?)?|Python', r'python3(?:\.\d+)?')
        self.assertNotEqual(source, old_source)
        password = secrets.token_urlsafe(32)
        auth = "Basic " + base64.b64encode(("rc:" + password).encode()).decode()

        def launch(port):
            process = subprocess.Popen(["/usr/bin/python3", str(script), "--port", str(port)],
                                       stdin=subprocess.PIPE, stdout=subprocess.DEVNULL,
                                       stderr=subprocess.DEVNULL, cwd=str(home), env=environment)
            processes.append(process)
            process.stdin.write((password + "\n").encode())
            process.stdin.close()
            # Reap concurrently so the stop helper never waits on our own zombie.
            reaper = threading.Thread(target=process.wait, daemon=True)
            reaper.start()
            reapers.append(reaper)
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                self.assertIsNone(process.poll(), "Isolated bridge exited before health check")
                connection = http.client.HTTPConnection("127.0.0.1", port, timeout=1)
                try:
                    connection.request("GET", "/info?auth=false", headers={"Authorization": auth})
                    response = connection.getresponse()
                    info = json.loads(response.read())
                    self.assertEqual(response.status, 200)
                    self.assertEqual(info["pid"], process.pid)
                    return process, info
                except OSError:
                    time.sleep(0.05)
                finally:
                    connection.close()
            self.fail("Isolated bridge health check timed out")

        def helper(action, port):
            return subprocess.run(["/usr/bin/python3", str(script), action, "--port", str(port)],
                                  capture_output=True, text=True, timeout=15,
                                  cwd=str(home), env=environment).returncode

        try:
            with socket.socket() as reservation:
                reservation.bind(("127.0.0.1", 0))
                port = reservation.getsockname()[1]
            self.assertNotEqual(port, 4097)
            script.parent.mkdir(parents=True, mode=0o700)
            script.write_text(old_source)
            old, old_info = launch(port)
            command = subprocess.run(["ps", "-p", str(old.pid), "-ww", "-o", "command="],
                                     capture_output=True, text=True, check=True, timeout=3).stdout.strip()
            self.assertTrue(shlex.split(command)[0].endswith("/Python.app/Contents/MacOS/Python"))
            self.assertEqual(helper("--check-listener", port), 73)

            # Upload atomically to the same absolute script path while the old
            # process still runs its original code, matching the app's deployment.
            uploaded = script.with_suffix(".new")
            uploaded.write_text(source)
            uploaded.chmod(0o600)
            uploaded.replace(script)
            self.assertEqual(helper("--check-listener", port), 0)
            self.assertEqual(helper("--stop-listener", port), 0)
            self.assertEqual(old.wait(timeout=10), 0)

            new, new_info = launch(port)
            self.assertNotEqual(new.pid, old.pid)
            self.assertEqual(new_info["version"], old_info["version"])
            self.assertEqual(helper("--check-listener", port), 0)
            self.assertEqual(helper("--stop-listener", port), 0)
            self.assertEqual(new.wait(timeout=10), 0)
            print("macOS /usr/bin/python3 -> Python.app: old check=73; uploaded check=0; "
                  "stop=0; restart health=200; final check=0, stop=0 (isolated port " + str(port) + ")")
        finally:
            for process in processes:
                if process.poll() is None:
                    process.terminate()
                    try:
                        process.wait(timeout=10)
                    except subprocess.TimeoutExpired:
                        process.kill()
                        process.wait(timeout=3)
                if process.stdin and not process.stdin.closed:
                    process.stdin.close()
            for reaper in reapers:
                reaper.join(timeout=3)
            shutil.rmtree(home)


if __name__ == "__main__":
    unittest.main()
