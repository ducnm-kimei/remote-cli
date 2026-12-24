import importlib.util
from pathlib import Path
import tempfile
import threading
import time
import unittest
import uuid

import isolate_env  # noqa: F401

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("rc_bridge", str(ROOT / "bridge/rc_bridge.py"))
rc = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(rc)


class _FakeBusyRuntime:
    def __init__(self, sid, backend="claude"):
        self.sid = sid
        self.backend = backend
        self.process = None
        self.status = "busy"
        self.stopping = False
        self.last_used = time.monotonic()
        self.turn_done = threading.Event()

    def stop(self, interrupt=False):
        pass


class PromptQueueTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="pqueue-")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.projects = self.work / "projects"
        self.projects.mkdir(parents=True)
        self.bridge = rc.Bridge(
            "pw",
            state=self.work / "state",
            projects=self.projects,
            binary=False,
            agy_binary=False,
            home=self.home,
            heartbeat_seconds=0.05,
        )
        self.sid = str(uuid.uuid4())
        session = {
            "id": self.sid,
            "nativeId": self.sid,
            "backend": "claude",
            "directory": str(self.work),
            "title": "Test",
            "createdAt": rc.now(),
            "updatedAt": rc.now(),
            "status": "idle",
            "state": "idle",
            "origin": "app",
        }
        with self.bridge.lock:
            self.bridge.db.execute(
                "INSERT INTO sessions VALUES (?,?)", (self.sid, rc.encode(session))
            )
            self.bridge.db.commit()

    def tearDown(self):
        self.bridge.close()
        self.temp.cleanup()

    def test_queue_if_busy_accepts_and_keeps_default_409(self):
        runtime = _FakeBusyRuntime(self.sid)
        with self.bridge.lock:
            self.bridge.runtimes[self.sid] = runtime
            session = self.bridge.session(self.sid)
            with self.assertRaises(rc.ApiError) as raised:
                self.bridge._prompt(session, {"id": "m1", "text": "first"}, "m1", "first", None, ())
            self.assertEqual((raised.exception.status, raised.exception.code), (409, "session_busy"))

            receipt = self.bridge._prompt(
                session,
                {"id": "m2", "text": "second", "queueIfBusy": True},
                "m2",
                "second",
                None,
                (),
            )
            self.assertEqual(receipt, {"id": "m2", "accepted": True, "duplicate": False, "queued": True})

            dup = self.bridge._prompt(
                session,
                {"id": "m2", "text": "second", "queueIfBusy": True},
                "m2",
                "second",
                None,
                (),
            )
            self.assertEqual(dup, {"id": "m2", "accepted": True, "duplicate": True, "queued": True})

            with self.assertRaises(rc.ApiError) as conflict:
                self.bridge._prompt(
                    session,
                    {"id": "m2", "text": "different", "queueIfBusy": True},
                    "m2",
                    "different",
                    None,
                    (),
                )
            self.assertEqual((conflict.exception.status, conflict.exception.code), (409, "id_conflict"))

    def test_save_turn_state_drains_queued_prompt_in_fifo_order(self):
        runtime = _FakeBusyRuntime(self.sid)
        dispatched = []
        done = threading.Event()
        original_prompt = self.bridge._prompt

        def capture_prompt(session, body, pid, text, model, images, compaction=False):
            if body.get("confirmActive") and pid in ("m2", "m3"):
                dispatched.append((pid, text))
                done.set()
                return {"id": pid, "accepted": True, "duplicate": False}
            return original_prompt(session, body, pid, text, model, images, compaction=compaction)

        self.bridge._prompt = capture_prompt
        with self.bridge.lock:
            self.bridge.runtimes[self.sid] = runtime
            session = self.bridge.session(self.sid)
            self.bridge._prompt(session, {"id": "m2", "text": "second", "queueIfBusy": True}, "m2", "second", None, ())
            self.bridge._prompt(session, {"id": "m3", "text": "third", "queueIfBusy": True}, "m3", "third", None, ())
            runtime.status = "idle"
            self.bridge.save_turn_state(self.sid, "finished", "idle")

        self.assertTrue(done.wait(3.0))
        self.assertEqual(dispatched, [("m2", "second")])

        done.clear()
        with self.bridge.lock:
            self.bridge.save_turn_state(self.sid, "finished", "idle")
        self.assertTrue(done.wait(3.0))
        self.assertEqual(dispatched, [("m2", "second"), ("m3", "third")])

    def test_clear_prompt_queue_removes_pending_items(self):
        runtime = _FakeBusyRuntime(self.sid)
        with self.bridge.lock:
            self.bridge.runtimes[self.sid] = runtime
            session = self.bridge.session(self.sid)
            self.bridge._prompt(session, {"id": "m2", "text": "second", "queueIfBusy": True}, "m2", "second", None, ())
            self.bridge.clear_prompt_queue(self.sid)
            remaining = self.bridge.db.execute(
                "SELECT COUNT(*) FROM prompt_queue WHERE session=?", (self.sid,)
            ).fetchone()[0]
            self.assertEqual(remaining, 0)


if __name__ == "__main__":
    unittest.main()
