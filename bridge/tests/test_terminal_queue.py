"""072: queued terminal messages are typed once, only when rcc says it is safe."""

import base64
import http.client
import json
import os
from pathlib import Path
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
from unittest import mock

from test_bridge import ROOT, rc
from test_rcc import FAKE_CLI, RCC


class FakeTerminal:
    """The rcc side of the socket, with scripted state."""

    def __init__(self, directory, config, session, transcript):
        self.state, self.draft, self.reply, self.record = "idle", False, None, True
        self.session, self.transcript, self.sent, self.interrupts = session, transcript, [], 0
        directory.mkdir(parents=True, mode=0o700, exist_ok=True)
        self.meta = directory / ("%d.json" % os.getpid())
        self.path = self.meta.with_suffix(".sock")
        self.meta.write_text(json.dumps({"protocol": 1, "pid": os.getpid(), "wrapper": os.getpid(),
                                         "backend": "claude", "configDir": str(config)}))
        self.server = socket.socket(socket.AF_UNIX)
        self.server.bind(str(self.path))
        self.server.listen(8)
        self.server.settimeout(0.1)
        self.closed = threading.Event()
        self.thread = threading.Thread(target=self.serve, daemon=True)
        self.thread.start()

    def serve(self):
        while not self.closed.is_set():
            try:
                connection, _ = self.server.accept()
            except socket.timeout:
                continue
            with connection:
                connection.settimeout(2)
                request = json.loads(connection.makefile("rb").readline())
                if request["op"] == "status":
                    value = {"ok": True, "state": self.state, "draft": self.draft, "session": self.session}
                elif request["op"] == "interrupt":
                    self.interrupts += 1
                    value = {"ok": True}
                else:
                    self.sent.append(request["text"])
                    value = self.reply or {"ok": True}
                    if value["ok"] and self.record:
                        with self.transcript.open("a") as stream:
                            stream.write(json.dumps({"type": "user", "message": {"content": request["text"]}}) + "\n")
                connection.sendall(json.dumps(value).encode() + b"\n")

    def close(self):
        self.closed.set()
        self.thread.join(timeout=2)
        self.server.close()


class QueueTest(unittest.TestCase):
    def setUp(self):
        # /tmp keeps unix socket paths short enough for macOS.
        temp = tempfile.TemporaryDirectory(prefix="tq-", dir="/tmp")
        self.addCleanup(temp.cleanup)
        self.work = Path(temp.name).resolve()
        self.home = self.work / "h"
        self.config = self.home / ".claude"
        project = self.config / "projects/fixture"
        project.mkdir(parents=True)
        self.native = str(uuid.uuid4())
        self.transcript = project / (self.native + ".jsonl")
        self.transcript.write_text(json.dumps({"type": "user", "cwd": str(self.work),
                                               "message": {"content": "Start"}}) + "\n")
        self.bridge = self.server = None
        self.addCleanup(self.stop_bridge)
        self.open_bridge()

    def open_bridge(self):
        self.bridge = rc.Bridge("fixture", state=self.work / "s", home=self.home, alias_output="",
                                binary=False, agy_binary=False, auto_archive_minutes=0)
        queue = self.bridge.terminal_queue
        queue.tick, queue.confirm_seconds = 3600, 0.5  # Tests drive deliveries themselves.
        queue.wake.set()
        self.queue = queue
        self.sid = self.bridge.default_account + ":" + self.native

    def stop_bridge(self):
        if self.server:
            self.server.shutdown()
            self.server.server_close()
            self.server = None
        if self.bridge:
            self.bridge.close()
            self.bridge = None

    def terminal(self):
        terminal = FakeTerminal(self.queue.directory, self.config, self.native, self.transcript)
        self.addCleanup(terminal.close)
        return terminal

    def add(self, text="hello", mode="idle", pid="m1"):
        # Hold the worker so assertions see each step.
        with self.queue.delivery:
            return self.queue.add(self.sid, {"id": pid, "text": text, "mode": mode})

    def item(self):
        return self.queue.list(self.sid)["items"][0]

    def settle(self):
        self.queue.deliver()

    def test_without_rcc_the_message_goes_to_the_runtime_deliverer(self):
        # Task 173: a session the bridge itself drives no longer needs a terminal.
        self.assertIsNone(self.queue.list(self.sid)["injectable"])
        self.assertEqual(self.add()["deliverer"], "runtime")

    def test_waits_while_busy_waiting_or_drafting_then_types_once(self):
        terminal = self.terminal()
        terminal.state = "busy"
        self.add()
        for state, draft in (("busy", False), ("waiting", False), ("unknown", False), ("idle", True)):
            terminal.state, terminal.draft = state, draft
            self.settle()
            self.assertEqual((self.item()["state"], terminal.sent), ("queued", []))
        terminal.state, terminal.draft = "idle", False
        channel = self.bridge.bus.subscribe()
        try:
            self.settle()
            self.settle()
            self.assertEqual(terminal.sent, ["hello"])
            self.assertEqual(self.item()["state"], "delivered")
            self.assertEqual(self.add()["state"], "delivered")  # Same id is not queued twice.
            emitted = []
            while not channel.empty():
                emitted.append(channel.get_nowait())
            self.assertTrue(any(
                e["type"] == "message.refresh" and e["sessionId"] == self.sid
                and e["data"].get("source") == "terminal_queue"
                for e in emitted
            ))
        finally:
            self.bridge.bus.unsubscribe(channel)

    def test_unconfirmed_or_half_typed_messages_are_never_retried(self):
        terminal = self.terminal()
        terminal.record = False
        self.add()
        self.settle()
        self.settle()
        self.assertEqual((self.item()["state"], self.item()["error"], len(terminal.sent)),
                         ("unknown", "inject_not_delivered", 1))
        terminal.reply = {"ok": False, "error": "terminal_busy", "typed": True}
        self.add("second", pid="m2")
        self.settle()
        self.settle()
        self.assertEqual(self.queue.list(self.sid)["items"][1]["state"], "failed")
        self.assertEqual(len(terminal.sent), 2)

    def test_refusal_before_typing_stays_queued(self):
        terminal = self.terminal()
        terminal.reply = {"ok": False, "error": "terminal_draft", "typed": False}
        self.add()
        self.settle()
        self.assertEqual(self.item()["state"], "queued")

    def test_send_now_interrupts_and_cancel_removes(self):
        terminal = self.terminal()
        terminal.state = "busy"
        self.add(mode="now")
        self.assertEqual(terminal.interrupts, 0)  # No answer yet: Escape would restore the old prompt.
        with self.transcript.open("a") as stream:
            stream.write(json.dumps({"type": "assistant", "message": {"content": [{"type": "tool_use"}]}}) + "\n")
            stream.write(json.dumps({"type": "user", "message": {"content": [{"type": "tool_result"}]}}) + "\n")
        self.queue.cancel(self.sid, "m1")
        self.add(mode="now")
        self.assertEqual(terminal.interrupts, 1)
        self.queue.cancel(self.sid, "m1")
        terminal.state = "idle"
        self.settle()
        self.assertEqual((self.queue.list(self.sid)["items"], terminal.sent), ([], []))

    def test_send_now_keeps_interrupting_until_the_turn_answers_then_only_once(self):
        terminal = self.terminal()
        terminal.state = "busy"
        self.add(mode="now")
        self.assertEqual(terminal.interrupts, 0)
        self.settle()
        self.settle()
        self.assertEqual(terminal.interrupts, 0)  # No answer yet.
        with self.transcript.open("a") as stream:
            stream.write(json.dumps({"type": "assistant", "message": {"content": [{"type": "tool_use"}]}}) + "\n")
        self.settle()
        self.assertEqual(terminal.interrupts, 1)
        self.settle()
        self.settle()
        self.assertEqual(terminal.interrupts, 1)  # The same message never Escapes twice.
        terminal.state = "idle"
        self.settle()
        self.assertEqual(terminal.sent, ["hello"])
        self.assertEqual(self.item()["state"], "delivered")

    def test_is_meta_and_auto_rows_after_the_answer_do_not_block_the_interrupt(self):
        terminal = self.terminal()
        terminal.state = "busy"
        self.add(mode="now")
        with self.transcript.open("a") as stream:
            stream.write(json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "ok"}]}}) + "\n")
            stream.write(json.dumps({"type": "user", "isMeta": True,
                                     "message": {"content": "<system-reminder>note</system-reminder>"}}) + "\n")
            stream.write(json.dumps({"type": "user", "message": {"content": "<local-command-stdout>x"}}) + "\n")
        self.assertTrue(self.queue.responded(self.bridge.session(self.sid, check_recovery=False)))
        self.settle()
        self.assertEqual(terminal.interrupts, 1)

    def test_queue_reports_the_reason_and_mode_while_it_cannot_interrupt(self):
        terminal = self.terminal()
        terminal.state, terminal.draft = "busy", True
        self.add(mode="now")
        item = self.item()
        self.assertEqual((item["mode"], item["reason"]), ("now", "terminal_draft"))
        terminal.draft = False
        self.assertEqual(self.item()["reason"], "waiting_response")
        terminal.state = "waiting"
        self.assertEqual(self.item()["reason"], "permission_prompt")
        terminal.state = "idle"
        self.assertIsNone(self.item()["reason"])

    def test_now_is_delivered_before_an_older_idle_message(self):
        terminal = self.terminal()
        terminal.state = "busy"
        self.add("old", mode="idle", pid="m1")
        self.add("urgent", mode="now", pid="m2")
        self.queue.wake.clear()
        time.sleep(0.2)  # Let the background worker finish draining while busy.
        terminal.state = "idle"
        self.settle()
        self.assertEqual(terminal.sent, ["urgent"])
        self.settle()
        self.assertEqual(terminal.sent, ["urgent", "old"])

    def test_restart_keeps_queued_rows_and_never_resends_a_sending_row(self):
        terminal = self.terminal()
        terminal.state = "busy"
        self.add()
        self.add("second", pid="m2")
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("UPDATE terminal_queue SET state='sending' WHERE id='m1'")
        self.stop_bridge()
        self.open_bridge()
        items = self.queue.list(self.sid)["items"]
        self.assertEqual([row["state"] for row in items], ["unknown", "queued"])
        terminal.state = "idle"
        self.settle()
        self.assertEqual(terminal.sent, ["second"])

    def test_restart_does_not_escape_a_message_that_was_already_interrupted(self):
        terminal = self.terminal()
        terminal.state = "busy"
        self.add(mode="now")
        with self.transcript.open("a") as stream:
            stream.write(json.dumps({"type": "assistant", "message": {"content": [{"type": "text", "text": "ok"}]}}) + "\n")
        self.settle()
        self.assertEqual(terminal.interrupts, 1)
        self.stop_bridge()
        self.open_bridge()
        self.settle()
        self.settle()
        self.assertEqual(terminal.interrupts, 1)

    def test_two_terminals_or_another_account_never_receive_it(self):
        terminal = self.terminal()
        meta = json.loads(terminal.meta.read_text())
        terminal.meta.write_text(json.dumps(dict(meta, configDir=str(self.work / "other"))))
        self.assertIsNone(self.queue.list(self.sid)["injectable"])

    def test_meta_of_a_dead_wrapper_is_removed(self):
        self.queue.directory.mkdir(parents=True, mode=0o700)
        child = subprocess.Popen([sys.executable, "-c", ""])
        child.wait(timeout=10)
        meta = self.queue.directory / "1234.json"
        meta.write_text(json.dumps({"wrapper": child.pid, "protocol": 1, "backend": "claude"}))
        meta.with_suffix(".sock").write_text("")
        self.assertEqual(self.queue.terminals(), [])
        self.assertEqual(list(self.queue.directory.iterdir()), [])

    def compact(self):
        with mock.patch.object(self.bridge, "claude_compaction_profile",
                               return_value={"compact": True}), \
                mock.patch.object(self.bridge, "inspect_session"):
            return self.bridge.compact(self.sid)

    def test_compact_on_idle_terminal_types_the_slash_command_once(self):
        terminal = self.terminal()
        with self.queue.delivery:
            self.assertEqual(self.compact(), {"accepted": True, "queued": True})
            self.assertEqual(self.compact(), {"accepted": True, "queued": True})
        self.settle()
        self.assertEqual(terminal.sent, ["/compact"])
        self.assertEqual(self.item()["state"], "delivered")

    def test_compact_waits_while_terminal_is_busy_then_types_once(self):
        terminal = self.terminal()
        terminal.state = "busy"
        self.compact()
        self.settle()
        self.assertEqual((self.item()["state"], terminal.sent), ("queued", []))
        terminal.state = "idle"
        self.settle()
        self.assertEqual(terminal.sent, ["/compact"])
        self.assertEqual(self.item()["state"], "delivered")

    def test_slow_compact_ack_is_not_reported_as_not_delivered(self):
        terminal = self.terminal()
        terminal.record = False
        self.queue.compact_confirm_seconds, self.queue.confirm_seconds = 5.0, 0.2
        self.compact()
        sender = threading.Thread(target=self.settle)
        sender.start()
        deadline = time.monotonic() + 5
        while self.item()["state"] != "sending" and time.monotonic() < deadline:
            time.sleep(0.01)
        time.sleep(0.4)  # Past the normal confirm window, still within the compact one.
        with self.transcript.open("a") as stream:
            stream.write(json.dumps({"type": "system", "subtype": "compact_boundary",
                                     "session_id": self.native}) + "\n")
        sender.join(timeout=5)
        self.assertFalse(sender.is_alive())
        item = self.item()
        self.assertEqual((item["state"], item["error"]), ("delivered", None))

    def test_compact_again_after_unconfirmed_requeues_once(self):
        terminal = self.terminal()
        with self.queue.delivery:
            self.queue.bridge.db.execute(
                "INSERT INTO terminal_queue (id,session,text,state,error,created,mode)"
                " VALUES ('compact:old',?,'/compact','unknown','compact_unconfirmed',?,'idle')",
                (self.sid, rc.now()))
            self.queue.bridge.db.commit()
            self.assertEqual(self.compact(), {"accepted": True, "queued": True})
            self.assertEqual([row["state"] for row in self.queue.rows(self.sid)], ["queued"])
            self.assertEqual(self.compact(), {"accepted": True, "queued": True})
            self.assertEqual([row["state"] for row in self.queue.rows(self.sid)], ["queued"])
        self.settle()
        self.assertEqual(terminal.sent, ["/compact"])
        self.assertEqual(self.item()["state"], "delivered")

    def test_compact_rows_commit_for_a_second_connection(self):
        self.terminal()
        with self.queue.delivery:
            self.compact()
            other = sqlite3.connect(str(self.bridge.state / "bridge.sqlite3"))
            try:
                rows = other.execute("SELECT text,state,mode FROM terminal_queue WHERE session=?",
                                     (self.sid,)).fetchall()
            finally:
                other.close()
        self.assertEqual(rows, [("/compact", "queued", "idle")])

    def test_compact_without_rcc_explains_how_to_attach_control(self):
        session = {"id": self.sid, "backend": "claude", "status": "idle", "state": "idle",
                   "nativeId": self.native, "liveOnTerminal": True, "liveKind": "interactive"}
        with mock.patch.object(self.bridge, "inspect_session"), \
                mock.patch.object(self.bridge, "session", return_value=session), \
                mock.patch.object(self.bridge.terminal_queue, "find", return_value=None), \
                mock.patch.object(self.bridge, "_prompt", side_effect=AssertionError("must not spawn")):
            with self.assertRaises(rc.ApiError) as raised:
                self.bridge.compact(self.sid)
        self.assertEqual(raised.exception.status, 409)
        self.assertEqual(raised.exception.code, "terminal_control_unavailable")
        self.assertIn("rcc claude", raised.exception.message)

    def test_http_add_list_cancel(self):
        terminal = self.terminal()
        terminal.state = "busy"
        self.server = rc.BridgeHTTPServer(0, self.bridge)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()

        def request(method, path, body=None):
            connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=10)
            try:
                connection.request(method, path, body=json.dumps(body) if body else None, headers={
                    "Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode(),
                    "Content-Type": "application/json"})
                response = connection.getresponse()
                return response.status, json.loads(response.read())
            finally:
                connection.close()

        base = "/sessions/" + self.sid + "/queue"
        self.assertEqual(request("POST", base, {"id": "web", "text": "hi"})[0], 202)
        self.assertEqual(request("POST", base, {"id": "bad", "text": " "})[0], 400)
        code, value = request("GET", base)
        self.assertEqual((code, value["injectable"], [row["id"] for row in value["items"]]), (200, True, ["web"]))
        self.assertEqual(request("DELETE", base + "/web")[0], 200)
        self.assertEqual(request("DELETE", base + "/web")[0], 404)

    def test_end_to_end_through_the_real_rcc(self):
        bin_directory = self.work / "bin"
        bin_directory.mkdir()
        fake = bin_directory / "claude"
        # Same fake CLI, reporting this session and writing the transcript on Enter.
        source = FAKE_CLI.replace("/usr/bin/env python3", sys.executable, 1).replace(
            '"fake-session"', repr(self.native)).replace("        data += chunk\n", """        data += chunk
        if chunk.endswith(b"\\r"):
            text = data.split(b"\\x1b[200~")[1].split(b"\\x1b[201~")[0].decode()
            open(os.environ["FAKE_TRANSCRIPT"], "a").write(json.dumps({"type": "user", "message": {"content": text}}) + "\\n")
""")
        fake.write_text(source)
        fake.chmod(0o755)
        master, slave = os.openpty()
        environment = dict(os.environ, PATH="%s:%s" % (bin_directory, os.environ["PATH"]),
                           CLAUDE_CONFIG_DIR=str(self.config), RCC_DIR=str(self.queue.directory),
                           FAKE_STATE=str(self.work / "state"), FAKE_RECORD=str(self.work / "record"),
                           FAKE_TRANSCRIPT=str(self.transcript))
        process = subprocess.Popen([sys.executable, "-B", str(RCC), "claude"], stdin=slave, stdout=slave,
                                   stderr=slave, env=environment)
        stopped = threading.Event()

        def drain():
            import select
            while not stopped.is_set():
                if select.select([master], [], [], 0.05)[0]:
                    try:
                        os.read(master, 65536)
                    except OSError:
                        return

        reader = threading.Thread(target=drain, daemon=True)
        reader.start()

        def finish():
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()
            stopped.set()
            reader.join(timeout=2)
            os.close(master)
            os.close(slave)

        self.addCleanup(finish)
        end = time.monotonic() + 10
        while not self.queue.list(self.sid)["injectable"] and time.monotonic() < end:
            time.sleep(0.05)
        self.queue.confirm_seconds = 5
        self.add("line one\nline two")
        self.settle()
        self.assertEqual(self.item()["state"], "delivered")


if __name__ == "__main__":
    unittest.main()
