"""158: `kill -USR1` writes every thread's stack to bridge.log, even when the bridge hangs."""
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys
import tempfile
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
            environment = dict(os.environ, HOME=str(home))
            process = subprocess.Popen(
                [sys.executable, str(ROOT / "bridge/rc_bridge.py"), "--port", str(port),
                 "--auto-archive-minutes", "0"],
                stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                env=environment, text=True,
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
    """158: a bridge that stops answering writes its own stacks, once per hang."""

    @staticmethod
    def _load():
        import importlib.util
        spec = importlib.util.spec_from_file_location("rc_bridge_watchdog", ROOT / "bridge/rc_bridge.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def _stream(self):
        handle = tempfile.TemporaryFile("w+", encoding="utf-8")
        self.addCleanup(handle.close)
        return handle

    def test_silent_listener_dumps_stacks_once(self):
        bridge = self._load()
        stream = self._stream()
        with socket.socket() as silent:
            silent.bind(("127.0.0.1", 0))
            silent.listen(8)  # accepts into the backlog, never answers
            port = silent.getsockname()[1]
            bridge.start_hang_watchdog(port, stream, None, interval=0.1, limit=0.4, probe_timeout=0.2)

            def dumped():
                stream.seek(0)
                return "bridge.hung_detected" in stream.read()

            wait_for(dumped, timeout=10, description="hung dump")
            import time
            time.sleep(0.8)  # still silent: must not dump again
            stream.seek(0)
            text = stream.read()
        self.assertEqual(text.count("bridge.hung_detected"), 1)
        self.assertIn("most recent call first", text)

    def test_answering_listener_never_dumps(self):
        import http.server
        import threading
        import time
        bridge = self._load()
        stream = self._stream()

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(401)
                self.send_header("Content-Length", "0")
                self.end_headers()

            def log_message(self, *args):
                pass

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.addCleanup(server.server_close)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.shutdown)
        bridge.start_hang_watchdog(server.server_address[1], stream, None, interval=0.1, limit=0.3, probe_timeout=0.5)
        time.sleep(1.2)
        stream.seek(0)
        self.assertEqual(stream.read(), "")

    def test_without_a_log_stream_nothing_starts(self):
        self.assertIsNone(self._load().start_hang_watchdog(1, None))
