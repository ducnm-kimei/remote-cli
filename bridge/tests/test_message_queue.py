"""173: one message queue for claude / codex / antigravity, with isolated fakes only."""

import contextlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import types
import unittest
import uuid
from unittest import mock

from test_bridge import rc
from test_terminal_queue import FakeTerminal


class FakeAttachments:
    """Stands in for BackgroundAttachments: one helper process per attach, killed by PID."""

    def __init__(self, fail=None):
        self.fail, self.attached, self.detached, self.processes = fail, [], [], []

    def attach(self, session):
        if self.fail:
            raise rc.ApiError(503, self.fail, "x")
        self.attached.append(session["id"])
        self.processes.append(subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(60)"], stdin=subprocess.DEVNULL))
        return {"attached": True, "status": "started"}

    def detach(self, session):
        self.detached.append(session["id"])
        self.reap()
        return {"detached": True}

    def is_background(self, *args, **kwargs):
        return False

    def reap(self):
        for process in self.processes:
            if process.poll() is None:
                process.kill()
            try:
                process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                pass

    def close(self):
        self.reap()


class MessageQueueTest(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="mq-", dir="/tmp")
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
        self.bridge = None
        self.addCleanup(self.stop_bridge)
        self.open_bridge()

    def open_bridge(self):
        self.bridge = rc.Bridge("fixture", state=self.work / "s", home=self.home, alias_output="",
                                binary=False, agy_binary=False, auto_archive_minutes=0)
        self.queue = self.bridge.terminal_queue
        self.queue.tick = 3600  # Tests drive deliveries themselves.
        self.queue.wake.set()
        self.sid = self.bridge.default_account + ":" + self.native
        self.calls = []
        self.prompt_error = None
        self.busy_after_prompt = False

        def prompt(sid, body):
            self.calls.append(("prompt", body["id"], body.get("attachments")))
            if self.prompt_error:
                raise self.prompt_error
            runtime = self.bridge.runtimes.get(sid)
            if self.busy_after_prompt and runtime is not None:
                runtime.status = "busy"  # A real accepted prompt starts a turn.
            return {"id": body["id"], "accepted": True}

        def interrupt(sid):
            self.calls.append(("interrupt",))
            return {"ok": True}

        self.bridge.prompt, self.bridge.interrupt = prompt, interrupt

    def stop_bridge(self):
        if self.bridge:
            self.bridge.runtimes.clear()
            self.bridge.close()
            self.bridge = None

    def runtime(self, status="busy"):
        runtime = types.SimpleNamespace(status=status, stopping=False, process=None, sid=self.sid,
                                        stop=lambda *a, **k: None, backend="claude")
        self.bridge.runtimes[self.sid] = runtime
        return runtime

    def add(self, text="hello", mode="idle", pid="m1", **extra):
        with self.queue.delivery:  # Hold the worker so each step is visible.
            return self.queue.add(self.sid, dict({"id": pid, "text": text, "mode": mode}, **extra))

    def items(self):
        return self.queue.list(self.sid)["items"]

    def states(self):
        return [(item["id"], item["state"]) for item in self.items()]

    def foreign_session(self, backend, **extra):
        """A session of another backend, served to the queue without touching real CLIs."""
        sid = {"codex": "cdx:abc", "antigravity": "agy:" + str(uuid.uuid4())}[backend]
        base = {"id": sid, "backend": backend, "directory": str(self.work), "status": "idle", "state": "idle"}
        base.update(extra)
        self.sid = sid
        patch = mock.patch.object(self.bridge, "session", side_effect=lambda *a, **k: dict(base))
        patch.start()
        self.addCleanup(patch.stop)
        return base

    # -- runtime deliverer -------------------------------------------------

    def test_busy_runtime_keeps_messages_queued_and_delivers_in_order(self):
        runtime = self.runtime("busy")
        self.assertEqual(self.add("one", pid="m1")["deliverer"], "runtime")
        self.add("two", pid="m2")
        self.queue.deliver()
        self.assertEqual(self.states(), [("m1", "queued"), ("m2", "queued")])
        self.assertEqual(self.items()[0]["reason"], "runtime_busy")
        self.assertEqual(self.calls, [])
        self.busy_after_prompt = True
        runtime.status = "idle"
        self.queue.deliver()
        self.assertEqual(self.states(), [("m1", "delivered"), ("m2", "queued")])
        runtime.status = "idle"
        self.queue.deliver()
        self.assertEqual(self.states(), [("m1", "delivered"), ("m2", "delivered")])
        self.assertEqual([call[1] for call in self.calls], ["m1", "m2"])

    def test_cancelled_message_is_never_delivered(self):
        self.runtime("busy")
        self.add("one", pid="m1")
        self.add("two", pid="m2")
        self.queue.cancel(self.sid, "m1")
        self.bridge.runtimes.clear()
        self.queue.deliver()
        self.queue.deliver()
        self.assertEqual([call[1] for call in self.calls], ["m2"])

    def test_session_busy_from_prompt_waits_without_failing(self):
        self.prompt_error = rc.ApiError(409, "session_busy", "x")
        self.add()
        self.queue.deliver()
        self.assertEqual(self.states(), [("m1", "queued")])
        self.prompt_error = None
        self.queue.deliver()
        self.assertEqual(self.states(), [("m1", "delivered")])

    def test_prompt_rejection_marks_failed_and_is_not_retried(self):
        self.prompt_error = rc.ApiError(401, "auth_required", "x")
        self.add()
        self.queue.deliver()
        self.assertEqual((self.items()[0]["state"], self.items()[0]["error"]), ("failed", "auth_required"))
        self.prompt_error = None
        self.queue.deliver()
        self.assertEqual(len(self.calls), 1)

    def test_unexpected_error_is_unknown_and_never_resent(self):
        self.prompt_error = RuntimeError("boom")
        self.add()
        self.queue.deliver()
        self.prompt_error = None
        self.queue.deliver()
        self.assertEqual((self.items()[0]["state"], len(self.calls)), ("unknown", 1))

    def test_now_interrupts_then_prompts_for_claude_and_agy_acp(self):
        self.runtime("busy")
        self.add(mode="now")
        self.queue.deliver()
        self.assertEqual([call[0] for call in self.calls], ["interrupt", "prompt"])
        self.assertEqual(self.states(), [("m1", "delivered")])
        self.calls.clear()
        self.foreign_session("antigravity")
        self.runtime("busy")
        self.add(mode="now", pid="a1")
        self.queue.deliver()
        self.assertEqual([call[0] for call in self.calls], ["interrupt", "prompt"])

    def test_idle_mode_never_interrupts(self):
        self.runtime("busy")
        self.add()
        self.queue.deliver()
        self.assertEqual(self.calls, [])

    def test_codex_now_steers_and_falls_back_to_interrupt_and_start(self):
        self.foreign_session("codex")
        self.runtime("busy")
        steer = mock.Mock(return_value={"accepted": True})
        with mock.patch.object(self.bridge.codex, "steer", steer):
            self.add(mode="now", pid="c1")
            self.queue.deliver()
            self.assertEqual((self.calls, self.states()), ([], [("c1", "delivered")]))
            steer.assert_called_once_with(self.sid, "c1", "hello", None)
            steer.side_effect = rc.ApiError(409, "steer_unavailable", "x")
            self.add(mode="now", pid="c2")
            self.queue.deliver()
        self.assertEqual([call[0] for call in self.calls], ["interrupt", "prompt"])
        self.assertEqual(self.states(), [("c1", "delivered"), ("c2", "delivered")])

    def test_codex_never_starts_a_turn_while_busy_and_idle_mode_waits(self):
        self.foreign_session("codex")
        runtime = self.runtime("busy")
        with mock.patch.object(self.bridge.codex, "steer") as steer:
            self.add(pid="c1")
            self.queue.deliver()
            steer.assert_not_called()
        self.assertEqual((self.calls, self.states()), ([], [("c1", "queued")]))
        runtime.status = "idle"
        self.queue.deliver()
        self.assertEqual([call[0] for call in self.calls], ["prompt"])

    def test_codex_steer_uses_the_exact_running_turn(self):
        sent = []
        stub = types.SimpleNamespace(
            bridge=self.bridge, checked=contextlib.nullcontext,
            session=lambda sid, include_history=False: {"nativeId": "thread-1"},
            require_write=lambda value: None,
            call=lambda method, params: sent.append((method, params)) or {"turnId": "turn-7"})
        sid = "cdx:thread-1"
        self.bridge.runtimes[sid] = types.SimpleNamespace(
            status="busy", stopping=False, compacting=False, turn_id="turn-7", process=None, sid=sid)
        with mock.patch.object(self.bridge, "store_message") as store:
            rc.CodexAdapter.steer(stub, sid, "p1", "extra")
        self.assertEqual(sent[0][0], "turn/steer")
        self.assertEqual((sent[0][1]["threadId"], sent[0][1]["expectedTurnId"]), ("thread-1", "turn-7"))
        self.assertEqual(sent[0][1]["input"][0]["text"], "extra")
        self.assertEqual(store.call_args.args[1]["id"], "p1")
        # No running turn, or a turn that is not ours: nothing is sent.
        for runtime in (None, types.SimpleNamespace(status="idle", stopping=False, compacting=False, turn_id="t",
                                                   process=None, sid=sid)):
            self.bridge.runtimes.pop(sid, None)
            if runtime:
                self.bridge.runtimes[sid] = runtime
            with self.assertRaises(rc.ApiError):
                rc.CodexAdapter.steer(stub, sid, "p2", "extra")
        self.assertEqual(len(sent), 1)

    # -- agy terminal ------------------------------------------------------

    def test_agy_terminal_without_idle_signal_fails_with_a_reason_and_types_nothing(self):
        self.foreign_session("antigravity", liveOnTerminal=True, liveKind="interactive")
        with mock.patch.object(self.queue, "find", return_value=("/tmp/none.sock", {"ok": True, "state": "unknown"})), \
                mock.patch.object(self.queue, "call", side_effect=AssertionError("typed into agy terminal")):
            item = self.add()
            self.queue.deliver()
        self.assertEqual((item["state"], item["error"], item["deliverer"]),
                         ("failed", "agy_terminal_unsupported", "none"))
        self.assertEqual(self.calls, [])

    # -- bg attach ---------------------------------------------------------

    def background(self, **extra):
        attachments = FakeAttachments(**extra)
        self.bridge.bg_attachments = attachments
        self.addCleanup(attachments.close)
        patch = mock.patch.object(self.queue, "background", return_value=True)
        patch.start()
        self.addCleanup(patch.stop)
        return attachments

    def test_background_session_is_attached_once_then_typed(self):
        attachments = self.background()
        item = self.add()
        self.assertEqual(item["deliverer"], "bg-attach")
        self.queue.deliver()
        self.queue.deliver()
        self.assertEqual((attachments.attached, self.states()), ([self.sid], [("m1", "queued")]))
        self.assertEqual(self.items()[0]["reason"], "attaching")
        terminal = FakeTerminal(self.queue.directory, self.config, self.native, self.transcript)
        self.addCleanup(terminal.close)
        self.queue.deliver()
        self.assertEqual((terminal.sent, self.states(), attachments.attached),
                         (["hello"], [("m1", "delivered")], [self.sid]))
        self.assertEqual(self.calls, [])

    def test_attach_timeout_fails_once_and_leaves_no_process(self):
        attachments = self.background()
        self.queue.attach_seconds = 0.05
        self.add()
        self.queue.deliver()
        time.sleep(0.1)
        self.queue.deliver()
        item = self.items()[0]
        self.assertEqual((item["state"], item["error"]), ("failed", "attach_timeout"))
        self.assertEqual(attachments.detached, [self.sid])
        self.assertTrue(all(process.poll() is not None for process in attachments.processes))
        self.queue.deliver()
        self.assertEqual(len(attachments.attached), 1)  # A failed row never respawns.

    def test_attach_error_fails_with_the_attach_code(self):
        attachments = self.background(fail="attach_unavailable")
        self.add()
        self.queue.deliver()
        self.assertEqual((self.items()[0]["state"], self.items()[0]["error"]), ("failed", "attach_unavailable"))
        self.assertEqual(attachments.attached, [])

    def test_bridge_close_leaves_no_attach_process(self):
        attachments = self.background()
        self.add()
        self.queue.deliver()
        self.assertTrue(any(process.poll() is None for process in attachments.processes))
        attachments.close()
        self.assertTrue(all(process.poll() is not None for process in attachments.processes))

    # -- rules shared by all deliverers -----------------------------------

    def test_same_id_is_idempotent_and_failed_or_unknown_are_not_resent(self):
        self.runtime("busy")
        first = self.add(pid="m1")
        self.assertEqual(self.add(pid="m1")["id"], first["id"])
        self.assertEqual(len(self.items()), 1)
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("UPDATE terminal_queue SET state='unknown'")
            self.bridge.db.execute(
                "INSERT INTO terminal_queue (id,session,text,state,created) VALUES ('m2',?,'x','failed','t')",
                (self.sid,))
        self.bridge.runtimes.clear()
        self.queue.deliver()
        self.assertEqual(self.calls, [])
        self.assertEqual([item["state"] for item in self.items()], ["unknown", "failed"])

    def test_restart_turns_sending_into_unknown_without_redelivery(self):
        self.runtime("busy")
        self.add()
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("UPDATE terminal_queue SET state='sending'")
        self.stop_bridge()
        self.open_bridge()
        self.queue.deliver()
        self.assertEqual((self.items()[0]["state"], self.items()[0]["error"], self.calls),
                         ("unknown", "inject_not_delivered", []))

    def test_closed_or_archived_session_does_not_leave_hanging_items(self):
        self.runtime("busy")
        self.add(pid="m1")
        with mock.patch.object(self.bridge, "session",
                               side_effect=rc.ApiError(404, "session_not_found", "x")):
            self.queue.deliver()
        self.assertEqual((self.items()[0]["state"], self.items()[0]["error"]), ("failed", "session_closed"))
        self.add(pid="m2")
        base = self.bridge.session(self.sid, check_recovery=False)
        with mock.patch.object(self.bridge, "session", return_value=dict(base, archived=True)):
            self.queue.deliver()
        self.assertEqual([item["error"] for item in self.items()], ["session_closed", "session_archived"])
        self.assertEqual(self.calls, [])

    def test_transient_session_errors_keep_the_message_waiting(self):
        self.add()
        with mock.patch.object(self.bridge, "session", side_effect=rc.ApiError(503, "process_probe_unavailable", "x")):
            self.queue.deliver()
        self.assertEqual(self.states(), [("m1", "queued")])

    def test_images_go_to_the_runtime_and_are_refused_for_terminal_typing(self):
        shot = {"path": str(self.work / "a.png"), "mime": "image/png", "name": "a.png", "sha256": "0" * 64}
        item = self.add("", attachments=[shot])
        self.assertEqual((item["deliverer"], item["imageCount"]), ("runtime", 1))
        self.queue.deliver()
        self.assertEqual(self.calls, [("prompt", "m1", [shot])])
        terminal = FakeTerminal(self.queue.directory, self.config, self.native, self.transcript)
        self.addCleanup(terminal.close)
        with self.assertRaises(rc.ApiError) as raised:
            self.add("x", pid="m2", attachments=[shot])
        self.assertEqual(raised.exception.code, "image_input_unsupported")
        self.assertEqual(terminal.sent, [])
        with self.assertRaises(rc.ApiError):
            self.add("x", pid="m3", attachments=["not-an-object"])

    def test_terminal_deliverer_keeps_old_contract(self):
        terminal = FakeTerminal(self.queue.directory, self.config, self.native, self.transcript)
        self.addCleanup(terminal.close)
        listing = self.queue.list(self.sid)
        self.assertEqual((listing["injectable"], listing["deliverer"], listing["messageQueue"]),
                         (True, "terminal", True))
        self.assertEqual(self.add()["deliverer"], "terminal")
        self.queue.deliver()
        self.assertEqual((terminal.sent, self.calls), (["hello"], []))

    def test_info_advertises_message_queue_next_to_the_old_flag(self):
        info = self.bridge.info()
        by_id = {row["id"]: row["capabilities"] for row in info["backends"]}
        for backend in ("claude", "antigravity"):
            self.assertTrue(by_id[backend]["messageQueue"], backend)
        self.assertTrue(by_id["claude"]["terminalQueue"])


if __name__ == "__main__":
    unittest.main()
