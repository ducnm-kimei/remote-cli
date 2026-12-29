"""148: a recovered Claude conversation keeps its app lane in watcher events."""

import json
import os
from pathlib import Path
import queue
import tempfile
import time
import unittest
import uuid

import isolate_env  # noqa: F401

from test_bridge import ROOT, rc


def wait_for(predicate, timeout=6):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError("timed out")


def collect(channel, seconds=2.0):
    found = []
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        try:
            found.append(channel.get(timeout=0.1))
        except queue.Empty:
            continue
    return found


def drain(channel):
    while True:
        try:
            channel.get_nowait()
        except queue.Empty:
            return


class RecoveryLaneTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="recovery-lane-")
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.config = self.home / ".claude"
        (self.config / "projects" / "p-project").mkdir(parents=True)
        (self.config / "sessions").mkdir(parents=True)
        self.bridge = rc.Bridge("pw", state=self.work / "state", home=self.home,
                                alias_output="", binary=False, agy_binary=False,
                                heartbeat_seconds=0.05)
        self.addCleanup(self.bridge.close)
        self.aid = self.bridge.default_account
        self.channel = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, self.channel)
        self.old = str(uuid.uuid4())
        self.new = str(uuid.uuid4())
        self.sid = self.aid + ":" + self.old
        self.store(self.sid, self.new, "Lanebook", [self.old])
        self.plain_dir = self.work / "plain-dir"
        self.plain_dir.mkdir()
        self.plain_native = str(uuid.uuid4())
        self.plain_sid = self.aid + ":" + str(uuid.uuid4())
        self.plain_created = "2026-01-02T03:04:05Z"
        self.store(self.plain_sid, self.plain_native, "Plain Lane", None,
                   directory=str(self.plain_dir), created=self.plain_created)
        # Initial scans treat existing transcripts as a baseline. Wait for this
        # account to be primed before tests write transcripts.
        watcher = self.bridge.live_watcher
        wait_for(lambda: watcher.state.get("claude:" + self.aid, {}).get("primed"))

    def store(self, sid, native, title, recovery, directory=None, created=None):
        value = {"id": sid, "backend": "claude", "account": self.aid,
                 "nativeId": native, "title": title, "directory": directory or str(self.work),
                 "createdAt": created or rc.now(), "updatedAt": rc.now(), "status": "idle",
                 "state": "idle", "origin": "app"}
        if recovery:
            value["recoveryHistory"] = recovery
        with self.bridge.lock:
            self.bridge.db.execute("INSERT OR REPLACE INTO sessions VALUES (?,?)",
                                   (sid, rc.encode(value)))
            self.bridge.db.commit()

    def mark_known(self, sid):
        watcher = self.bridge.live_watcher
        watcher.known[watcher._key("claude", sid)] = None

    def forget_known(self, sid):
        watcher = self.bridge.live_watcher
        watcher.known.pop(watcher._key("claude", sid), None)

    def transcript(self, native, text):
        path = self.config / "projects" / "p-project" / (native + ".jsonl")
        path.write_text(json.dumps({
            "type": "user", "cwd": str(self.work), "timestamp": rc.timestamp(1),
            "message": {"role": "user", "content": text}}) + "\n")
        return path

    def registry(self, native):
        path = self.config / "sessions" / (str(os.getpid()) + ".json")
        path.write_text(json.dumps({"pid": os.getpid(), "sessionId": native, "status": "idle",
                                    "cwd": str(self.work),
                                    "procStart": rc.process_started(os.getpid())}))

    def test_new_native_transcript_uses_the_app_lane_and_its_name(self):
        self.transcript(self.new, "Previous conversation (reference only; the interrupted tool "
                                  "was denied):\nold context")
        events = wait_for(lambda: [e for e in collect(self.channel, 0.2)
                                   if e["sessionId"] == self.sid])
        self.assertFalse([e for e in events if e["sessionId"] == self.new])
        self.assertEqual({e["data"].get("title") for e in events}, {"Lanebook"})
        self.assertFalse(any(str(e["data"].get("title", "")).startswith("Previous conversation")
                             for e in events))

    def test_superseded_native_files_do_not_emit(self):
        self.forget_known(self.sid)
        self.registry(self.new)
        wait_for(lambda: any(e["sessionId"] == self.sid for e in collect(self.channel, 0.2)))
        drain(self.channel)
        self.transcript(self.old, "old duplicate")
        self.assertEqual(collect(self.channel, 1.8), [])

    def test_registry_for_an_app_native_never_creates_a_terminal_row(self):
        self.forget_known(self.sid)
        drain(self.channel)
        self.registry(self.new)
        events = collect(self.channel, 2.0)
        terminal = self.aid + ":" + self.new
        self.assertTrue([e for e in events if e["sessionId"] == self.sid])
        self.assertFalse([e for e in events if e["sessionId"] in (terminal, self.new)])

    def test_registry_for_a_superseded_native_does_not_emit(self):
        self.forget_known(self.sid)
        self.registry(self.new)
        wait_for(lambda: any(e["sessionId"] == self.sid for e in collect(self.channel, 0.2)))
        drain(self.channel)
        self.registry(self.old)
        self.assertEqual(collect(self.channel, 1.8), [])

    def test_registry_does_not_override_a_known_recovered_lane(self):
        self.mark_known(self.sid)
        drain(self.channel)
        self.registry(self.new)
        self.assertEqual(collect(self.channel, 1.2), [])

    def test_registry_does_not_override_a_known_plain_lane(self):
        self.mark_known(self.plain_sid)
        drain(self.channel)
        self.registry(self.plain_native)
        self.assertEqual(collect(self.channel, 1.2), [])

    def test_registry_for_unknown_plain_lane_uses_stored_identity(self):
        self.forget_known(self.plain_sid)
        drain(self.channel)
        self.registry(self.plain_native)
        events = wait_for(lambda: [e for e in collect(self.channel, 0.2)
                                   if e["sessionId"] == self.plain_sid])
        data = events[-1]["data"]
        self.assertEqual(data["title"], "Plain Lane")
        self.assertEqual(data["createdAt"], self.plain_created)
        self.assertEqual(data["directory"], str(self.plain_dir))
        self.assertFalse([e for e in events if e["sessionId"] == self.aid + ":" + self.plain_native])

    def test_raw_session_write_refreshes_cached_map(self):
        native = str(uuid.uuid4())
        sid = self.aid + ":" + str(uuid.uuid4())
        value = {"id": sid, "backend": "claude", "account": self.aid, "nativeId": native,
                 "title": "Raw", "directory": str(self.work), "createdAt": rc.now(),
                 "updatedAt": rc.now(), "status": "idle", "state": "idle", "origin": "app"}
        with self.bridge.lock:
            current, _ = self.bridge.claude_native_map(self.aid)
            self.assertNotIn(native, current)
            # Classes other than Bridge write through the shared connection.
            self.bridge.db.execute("INSERT INTO sessions VALUES (?,?)", (sid, rc.encode(value)))
            self.bridge.db.commit()
        with self.bridge.lock:
            current, _ = self.bridge.claude_native_map(self.aid)
        self.assertEqual(current[native], sid)

    def test_recover_refreshes_cached_map_for_transcripts(self):
        with self.bridge.lock:
            current, _ = self.bridge.claude_native_map(self.aid)
        self.assertEqual(current[self.new], self.sid)
        with self.bridge.lock:
            self.bridge._recover(self.bridge.session(self.sid))
        newer = self.bridge.session(self.sid)["nativeId"]
        with self.bridge.lock:
            current, history = self.bridge.claude_native_map(self.aid)
        self.assertEqual(current[newer], self.sid)
        self.assertEqual(history[self.new], self.sid)
        self.transcript(newer, "fresh context")
        events = wait_for(lambda: [e for e in collect(self.channel, 0.2)
                                   if e["sessionId"] == self.sid
                                   and e["data"].get("nativeId") == newer])
        self.assertFalse([e for e in events if e["sessionId"] == self.aid + ":" + newer])

    def test_recover_refreshes_cached_map_for_registry(self):
        with self.bridge.lock:
            self.bridge.claude_native_map(self.aid)
            self.bridge._recover(self.bridge.session(self.sid))
        newer = self.bridge.session(self.sid)["nativeId"]
        self.forget_known(self.sid)
        drain(self.channel)
        self.registry(newer)
        events = wait_for(lambda: [e for e in collect(self.channel, 0.2)
                                   if e["sessionId"] == self.sid])
        self.assertFalse([e for e in events if e["sessionId"] == self.aid + ":" + newer])

    def test_create_refreshes_cached_map_for_transcripts(self):
        with self.bridge.lock:
            self.bridge.claude_native_map(self.aid)
        session = self.bridge.create({"backend": "claude", "directory": str(self.work)})
        native = session["nativeId"]
        with self.bridge.lock:
            current, _ = self.bridge.claude_native_map(self.aid)
        self.assertEqual(current[native], session["id"])
        drain(self.channel)
        self.transcript(native, "hello")
        events = wait_for(lambda: [e for e in collect(self.channel, 0.2)
                                   if e["sessionId"] == session["id"]])
        self.assertEqual({e["data"].get("nativeId") for e in events}, {native})


if __name__ == "__main__":
    unittest.main()
