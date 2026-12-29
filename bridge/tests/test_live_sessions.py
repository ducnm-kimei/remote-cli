import importlib.util
import json
import os
from pathlib import Path
import queue
import tempfile
import time
import unittest
import uuid

import isolate_env  # noqa: F401

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("rc_bridge", str(ROOT / "bridge/rc_bridge.py"))
rc = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(rc)


def wait_for(predicate, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError("timed out")


def events(channel, timeout=4):
    found = []
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            found.append(channel.get(timeout=0.1))
        except queue.Empty:
            continue
    return found


class LiveSessionsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="live-")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.projects = self.work / "projects"
        self.projects.mkdir(parents=True)
        (self.home / ".local/share/opencode/storage/session/p").mkdir(parents=True)
        self.bridge = rc.Bridge("pw", state=self.work / "state", projects=self.projects,
                                binary=False, agy_binary=False, home=self.home,
                                heartbeat_seconds=0.05)
        self.channel = self.bridge.bus.subscribe()
        wait_for(lambda: self.bridge.live_watcher.state)

    def tearDown(self):
        self.bridge.bus.unsubscribe(self.channel)
        self.bridge.close()
        self.temp.cleanup()

    def claude_event(self, name, uuid_value, directory):
        path = self.projects / name / (uuid_value + ".jsonl")
        path.parent.mkdir(exist_ok=True)
        row = {"type": "user", "uuid": str(uuid.uuid4()), "cwd": directory,
               "timestamp": "2026-12-05T10:01:42.717386Z",
               "message": {"role": "user", "content": "hello"}}
        path.write_text(json.dumps(row) + "\n")
        return path

    def test_claude_new_file_created_then_updated_without_repeats(self):
        sid = str(uuid.uuid4())
        path = self.claude_event("p-project", sid, str(self.work))
        created = wait_for(lambda: [e for e in events(self.channel, 0.2)
                                    if e["type"] == "session.created" and e["sessionId"] == sid])
        self.assertEqual(len(created), 1)
        self.assertEqual(created[0]["backend"], "claude")
        idle = events(self.channel, 2.0)
        self.assertFalse([e for e in idle if e["type"] == "session.created" and e["sessionId"] == sid])
        with path.open("a") as stream:
            stream.write(json.dumps({"type": "assistant", "message": {
                "role": "assistant", "content": [{"type": "text", "text": "hi"}]}}) + "\n")
        updated = wait_for(lambda: [e for e in events(self.channel, 0.2)
                                    if e["type"] == "session.updated" and e["sessionId"] == sid])
        self.assertEqual(len(updated), 1)

    def title_pending_transcript(self, sid, directory):
        path = self.projects / "p-project" / (sid + ".jsonl")
        path.parent.mkdir(exist_ok=True)
        head = {"type": "assistant", "cwd": directory,
                "timestamp": "2026-12-05T10:01:42.717386Z",
                "message": {"role": "assistant", "model": "m",
                            "content": [{"type": "text", "text": "hi"}]}}
        filler = {"type": "assistant", "cwd": directory,
                  "message": {"role": "assistant",
                              "content": [{"type": "text", "text": "x" * 1024}]}}
        path.write_text(json.dumps(head) + "\n" + (json.dumps(filler) + "\n") * 40)
        return path

    def test_transcript_keeps_stored_title_instead_of_placeholder(self):
        sid = str(uuid.uuid4())
        with self.bridge.lock:
            self.bridge.db.execute(
                "INSERT OR REPLACE INTO sessions (id,value) VALUES (?,?)",
                (sid, json.dumps({"id": sid, "backend": "claude", "title": "S10-01"})))
            self.bridge.db.commit()
        self.title_pending_transcript(sid, str(self.work))
        found = wait_for(lambda: [e for e in events(self.channel, 0.2)
                                  if e["sessionId"] == sid])
        self.assertTrue(found)
        for record in found:
            self.assertEqual(record["data"].get("title"), "S10-01")

    def test_transcript_without_stored_title_omits_placeholder(self):
        sid = str(uuid.uuid4())
        self.title_pending_transcript(sid, str(self.work))
        found = wait_for(lambda: [e for e in events(self.channel, 0.2)
                                  if e["sessionId"] == sid])
        self.assertTrue(found)
        for record in found:
            self.assertNotIn("title", record["data"])

    def test_claude_registry_emits_created_for_live_pid(self):
        sessions = self.work / "sessions"
        sessions.mkdir()
        sid = str(uuid.uuid4())
        (sessions / (str(os.getpid()) + ".json")).write_text(json.dumps({
            "pid": os.getpid(), "sessionId": sid, "status": "idle",
            "cwd": str(self.work), "procStart": rc.process_started(os.getpid())}))
        created = wait_for(lambda: [e for e in events(self.channel, 0.2)
                                    if e["type"] == "session.created" and e["sessionId"] == sid])
        self.assertEqual(len(created), 1)
        self.assertEqual(created[0]["backend"], "claude")

    def test_opencode_new_file_emits_created_once(self):
        root = self.home / ".local/share/opencode/storage/session/p"
        sid = "ses_" + uuid.uuid4().hex[:12]
        path = root / (sid + ".json")
        path.write_text(json.dumps({"id": sid, "directory": str(self.work), "title": "O",
                                    "time": {"created": int(time.time() * 1000),
                                             "updated": int(time.time() * 1000)}}))
        created = wait_for(lambda: [e for e in events(self.channel, 0.2)
                                    if e["type"] == "session.created" and e["sessionId"] == sid])
        self.assertEqual(len(created), 1)
        self.assertEqual(created[0]["backend"], "opencode")
        self.assertFalse([e for e in events(self.channel, 2.0)
                          if e["type"] == "session.created" and e["sessionId"] == sid])

    def test_unverified_wrapper_hint_is_not_emitted(self):
        self.bridge.live_hint({"op": "opened", "backend": "opencode", "sessionId": "ses_fake",
                               "pid": os.getpid(), "started": rc.process_started(os.getpid()),
                               "directory": str(self.work)})
        self.assertFalse([e for e in events(self.channel, 2.5) if e["sessionId"] == "ses_fake"])

    def test_server_process_hint_is_rejected(self):
        started = rc.process_started(os.getpid())
        original = rc.process_snapshot
        rc.process_snapshot = lambda: rc.ProcessSnapshot({
            os.getpid(): {"ppid": 1, "started": started, "backend": "codex", "server": True}})
        try:
            self.bridge.live_hint({"op": "opened", "backend": "codex", "sessionId": str(uuid.uuid4()),
                                   "pid": os.getpid(), "started": started, "directory": str(self.work)})
            self.assertEqual(events(self.channel, 2.5), [])
        finally:
            rc.process_snapshot = original

    def test_claude_transcript_append_emits_message_refresh(self):
        sid = str(uuid.uuid4())
        path = self.claude_event("p-project", sid, str(self.work))
        wait_for(lambda: [e for e in events(self.channel, 0.2)
                          if e["type"] == "session.created" and e["sessionId"] == sid])
        with path.open("a") as stream:
            stream.write(json.dumps({"type": "assistant", "message": {
                "role": "assistant", "content": [{"type": "text", "text": "synced"}]}}) + "\n")
        refreshed = wait_for(lambda: [e for e in events(self.channel, 0.2)
                                      if e["type"] == "message.refresh" and e["sessionId"] == sid])
        self.assertEqual(refreshed[0]["backend"], "claude")

    def test_claude_busy_runtime_suppresses_message_refresh(self):
        sid = str(uuid.uuid4())
        path = self.claude_event("p-project", sid, str(self.work))
        wait_for(lambda: [e for e in events(self.channel, 0.2)
                          if e["type"] == "session.created" and e["sessionId"] == sid])

        class _BusyRuntime:
            backend = "claude"
            process = None
            status = "busy"
            stopping = False
            last_used = time.monotonic()

        with self.bridge.lock:
            self.bridge.runtimes[sid] = _BusyRuntime()
        try:
            with path.open("a") as stream:
                stream.write(json.dumps({"type": "assistant", "message": {
                    "role": "assistant", "content": [{"type": "text", "text": "streaming"}]}}) + "\n")
            seen = events(self.channel, 2.5)
            self.assertTrue([e for e in seen if e["type"] == "session.updated" and e["sessionId"] == sid])
            self.assertFalse([e for e in seen if e["type"] == "message.refresh" and e["sessionId"] == sid])
        finally:
            with self.bridge.lock:
                self.bridge.runtimes.pop(sid, None)

    def test_antigravity_brain_transcript_change_emits_message_refresh(self):
        conv_id = str(uuid.uuid4())
        logs = self.home / ".gemini/antigravity-cli/brain" / conv_id / ".system_generated/logs"
        logs.mkdir(parents=True)
        transcript = logs / "transcript.jsonl"
        transcript.write_text('{"role":"user","text":"first"}\n')
        # Trigger a watcher tick so the new brain root is primed.
        self.bridge.live_watcher.wake.set()
        events(self.channel, 2.0)
        with transcript.open("a") as stream:
            stream.write('{"role":"assistant","text":"second"}\n')
        self.bridge.live_watcher.wake.set()
        refreshed = wait_for(lambda: [e for e in events(self.channel, 0.2)
                                      if e["type"] == "message.refresh"
                                      and e["sessionId"] == "agy:" + conv_id])
        self.assertEqual(refreshed[0]["backend"], "antigravity")

    def test_opencode_session_update_emits_message_refresh(self):
        sid = "ses_sync_refresh"
        path = self.home / ".local/share/opencode/storage/session/p" / (sid + ".json")
        now_ms = int(time.time() * 1000)
        path.write_text(json.dumps({
            "id": sid, "directory": str(self.work), "title": "sync",
            "time": {"created": now_ms, "updated": now_ms},
        }))
        wait_for(lambda: [e for e in events(self.channel, 0.2)
                          if e["type"] == "session.created" and e["sessionId"] == sid])
        path.write_text(json.dumps({
            "id": sid, "directory": str(self.work), "title": "sync",
            "time": {"created": now_ms, "updated": now_ms + 5000},
        }))
        refreshed = wait_for(lambda: [e for e in events(self.channel, 0.2)
                                      if e["type"] == "message.refresh" and e["sessionId"] == sid])
        self.assertEqual(refreshed[0]["backend"], "opencode")

    def test_antigravity_recent_transcript_blocks_concurrent_prompt(self):
        conv_id = str(uuid.uuid4())
        logs = self.home / ".gemini/antigravity-cli/brain" / conv_id / ".system_generated/logs"
        logs.mkdir(parents=True)
        (logs / "transcript.jsonl").write_text('{"role":"user","text":"from pc"}\n')
        session = {"id": "agy:" + conv_id, "backend": "antigravity",
                   "liveOnTerminal": False, "status": "idle", "state": "idle"}
        with self.assertRaises(rc.ApiError) as raised:
            self.bridge.check_external_prompt(session, {})
        self.assertEqual(raised.exception.status, 409)
        self.assertEqual(raised.exception.code, "terminal_busy")


if __name__ == "__main__":
    unittest.main()
