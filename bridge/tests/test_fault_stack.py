"""158: `kill -USR1` writes every thread's stack to bridge.log, even when the bridge hangs."""
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest

from test_bridge import ROOT, wait_for


class FaultHandlerTest(unittest.TestCase):
    def test_sigusr1_writes_every_thread_stack_to_the_log(self):
        if not hasattr(signal, "SIGUSR1"):
            self.skipTest("SIGUSR1 is POSIX only")
        with tempfile.TemporaryDirectory(prefix="fault-") as home:
            home = Path(home)
            state = home / ".local/state/remote-cli"
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                port = probe.getsockname()[1]
            environment = dict(os.environ, HOME=".")
            process = subprocess.Popen(
                [sys.executable, str(ROOT / "bridge/rc_bridge.py"), "--port", str(port),
                 "--auto-archive-minutes", "0"],
                stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                env=environment, cwd=home, text=True,
            )
            try:
                process.stdin.write("fixture-password\n")
                process.stdin.flush()
                log = state / "bridge.log"

                def started():
                    try:
                        return "bridge.started" in log.read_text(errors="replace")
                    except OSError:
                        return False

                wait_for(started, timeout=20, description="bridge.started")
                os.kill(process.pid, signal.SIGUSR1)

                def dumped():
                    try:
                        return "most recent call first" in log.read_text(errors="replace")
                    except OSError:
                        return False

                wait_for(dumped, timeout=10, description="faulthandler dump")
            finally:
                process.terminate()
                try:
                    process.wait(10)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(10)


if __name__ == "__main__":
    unittest.main()


class HangWatchdogTest(unittest.TestCase):
    """158: a bridge whose lock stays held writes its own stacks, once per hang."""

    @staticmethod
    def _load():
        import importlib.util
        spec = importlib.util.spec_from_file_location("rc_bridge_watchdog", ROOT / "bridge/rc_bridge.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    @staticmethod
    def _bridge(lock):
        # The watchdog only needs the bridge lock; no HTTP listener exists.
        return type("BridgeStub", (), {"lock": lock})()

    def _stream(self):
        handle = tempfile.TemporaryFile("w+", encoding="utf-8")
        self.addCleanup(handle.close)
        return handle

    @staticmethod
    def _read_stream(stream):
        # faulthandler writes via the file descriptor, not TextIO. Seeking on the
        # shared descriptor while it dumps can overwrite the header mid-write.
        return os.pread(stream.fileno(), os.fstat(stream.fileno()).st_size, 0).decode()

    @staticmethod
    def _log():
        class Log:
            def __init__(self):
                self.lines = []

            def info(self, fmt, *args):
                self.lines.append(fmt % args if args else fmt)
        return Log()

    def test_held_lock_dumps_stacks_once(self):
        bridge = self._load()
        stream = self._stream()
        log = self._log()
        lock = threading.Lock()
        lock.acquire()
        try:
            bridge.start_hang_watchdog(self._bridge(lock), stream, log,
                                       interval=0.05, limit=0.15, probe_timeout=0.02)

            def dumped():
                text = self._read_stream(stream)
                return "bridge.hung_detected" in text and "most recent call first" in text

            wait_for(dumped, timeout=10, description="hung dump")
            time.sleep(0.6)  # still held: must not dump again
            text = self._read_stream(stream)
        finally:
            lock.release()
        self.assertEqual(text.count("bridge.hung_detected"), 1)
        self.assertIn("most recent call first", text)
        self.assertTrue(any("bridge.hung_detected" in line for line in log.lines))

    def test_free_lock_never_dumps_or_logs_auth_failures(self):
        bridge = self._load()
        stream = self._stream()
        log = self._log()
        lock = threading.Lock()
        bridge.start_hang_watchdog(self._bridge(lock), stream, log,
                                   interval=0.05, limit=0.2, probe_timeout=0.2)
        time.sleep(0.6)
        self.assertEqual(self._read_stream(stream), "")
        self.assertFalse(any("auth.failed" in line for line in log.lines), log.lines)

    def test_without_a_log_stream_nothing_starts(self):
        self.assertIsNone(self._load().start_hang_watchdog(self._bridge(threading.Lock()), None))
