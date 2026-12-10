"""150: Claude task notifications are not user turns and must not end a turn."""
import json
import os
from pathlib import Path
import shutil
import unittest
import uuid

import test_bridge as bridge_tests
import test_auto_archive as archive_tests

rc = bridge_tests.rc
wait_for = bridge_tests.wait_for
wait_frames = bridge_tests.wait_frames
wait_json = bridge_tests.wait_json

FIXTURE = Path(bridge_tests.ROOT) / "bridge/tests/fixtures/claude_task_notification_stream.jsonl"


class TaskNotificationRuntimeTest(unittest.TestCase):
    def setUp(self):
        bridge_tests.BridgeTest.setUp(self)
        fixtures = self.work / "fixtures"
        fixtures.mkdir(exist_ok=True)
        shutil.copy(FIXTURE, fixtures / FIXTURE.name)

    tearDown = bridge_tests.BridgeTest.tearDown
    request = bridge_tests.BridgeTest.request
    create = bridge_tests.BridgeTest.create
    prompt = bridge_tests.BridgeTest.prompt
    idle = bridge_tests.BridgeTest.idle

    def test_notification_result_keeps_the_turn_busy_until_its_own_result(self):
        sid = self.create()
        events = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, events)
        status, body = self.prompt(sid, "task-notification")
        self.assertEqual(status, 202)
        self.assertFalse(body.get("duplicate"))
        # The fake replays the real captured stream-json: a system
        # task_notification, then a result whose origin is task-notification.
        frames = wait_frames(events, lambda rows: any(
            row["type"] == "permission.requested" for row in rows), timeout=10,
            description="permission after a background task notification")
        self.assertFalse(any(row["type"] == "session.status" and
                             row["data"].get("status") == "idle" for row in frames),
                         "a task-notification result ended the turn")
        with self.bridge.lock:
            self.assertEqual(self.bridge.runtimes[sid].status, "busy")
        pending = [row["data"] for row in frames if row["type"] == "permission.requested"]
        self.assertEqual(pending[0]["sessionId"], sid)
        self.assertEqual(self.request("POST", "/permissions/" + pending[0]["id"] + "/reply",
                                      {"decision": "once"})[0], 200)
        decision = wait_json(self.work / "permission.decision",
                             lambda row: row.get("behavior") == "allow",
                             description="approval after the background task notification")
        self.assertEqual(decision["behavior"], "allow")
        self.idle(sid)
        status, history = self.request("GET", "/sessions/" + sid + "/messages")
        self.assertEqual(status, 200)
        answers = [part.get("text") for message in history if message["role"] == "assistant"
                   for part in message["parts"] if part["type"] == "text"]
        self.assertIn("pong", answers)
        frames = wait_frames(events, lambda rows: any(
            row["type"] == "session.status" and row["data"].get("status") == "idle" for row in rows),
            description="the real turn to finish exactly once")
        idle = [row for row in frames if row["type"] == "session.status" and
                row["sessionId"] == sid and row["data"].get("status") == "idle"]
        self.assertEqual(len(idle), 1)


class TaskNotificationHistoryTest(unittest.TestCase):
    setUp = archive_tests.AutoArchiveTest.setUp
    open = archive_tests.AutoArchiveTest.open
    transcript = archive_tests.AutoArchiveTest.transcript
    value = archive_tests.AutoArchiveTest.value

    def write_rows(self, sid, rows):
        native = sid.split(":")[-1]
        path = self.project / (native + ".jsonl")
        path.write_text("".join(json.dumps(row) + "\n" for row in rows))
        os.utime(path, (self.clock, self.clock))
        return path

    def row(self, kind, text, timestamp, origin=None):
        value = {"type": kind, "uuid": str(uuid.uuid4()), "timestamp": timestamp,
                 "cwd": str(self.work), "entrypoint": "cli",
                 "message": {"role": kind, "content": [{"type": "text", "text": text}]}}
        if kind == "assistant":
            value["message"].update(id="msg_" + uuid.uuid4().hex, stop_reason="end_turn")
        if origin:
            value["origin"] = origin
        return value

    def test_notification_record_is_hidden_from_history_and_title(self):
        sid, _ = self.transcript(age=0, automated=False, prime=False)
        notification = self.row("user", "<task-notification>\n<task-id>sample</task-id>\n"
                                "</task-notification>", "2026-01-01T00:00:01.000Z",
                                {"kind": "task-notification"})
        real = self.row("user", "Xin chào", "2026-01-01T00:00:02.000Z")
        answer = self.row("assistant", "Chào bạn", "2026-01-01T00:00:03.000Z")
        self.write_rows(sid, [notification, real, answer,
                              {"type": "result", "subtype": "success",
                               "timestamp": "2026-01-01T00:00:04.000Z"}])
        messages = self.bridge.messages(sid, 50, None)
        users = [part["text"] for message in messages if message["role"] == "user"
                 for part in message["parts"] if part["type"] == "text"]
        self.assertEqual(users, ["Xin chào"])
        self.assertNotIn("<task-notification>", "\n".join(users))
        session = self.value(sid)
        self.assertEqual(session["title"], "Xin chào")
        self.assertEqual(session["lastUserAt"],
                         rc.timestamp_seconds("2026-01-01T00:00:02.000Z"))

    def test_last_user_time_ignores_a_later_notification(self):
        sid, _ = self.transcript(age=0, automated=False, prime=False)
        real = self.row("user", "Tin người dùng", "2026-01-01T00:00:01.000Z")
        notification = self.row("user", "<task-notification>\n<status>stopped</status>\n"
                                "</task-notification>", "2026-01-01T00:00:05.000Z",
                                {"kind": "task-notification"})
        answer = self.row("assistant", "Đã xong", "2026-01-01T00:00:06.000Z")
        self.write_rows(sid, [real, notification, answer,
                              {"type": "result", "subtype": "success",
                               "timestamp": "2026-01-01T00:00:07.000Z"}])
        self.bridge.messages(sid, 50, None)
        session = self.value(sid)
        self.assertEqual(session["lastUserAt"],
                         rc.timestamp_seconds("2026-01-01T00:00:01.000Z"))

    def test_user_text_that_mentions_the_marker_is_preserved(self):
        sid, _ = self.transcript(age=0, automated=False, prime=False)
        text = "<task-notification> chỉ là chữ tôi tự gõ"
        real = self.row("user", text, "2026-01-01T00:00:01.000Z")
        answer = self.row("assistant", "Rõ", "2026-01-01T00:00:02.000Z")
        self.write_rows(sid, [real, answer,
                              {"type": "result", "subtype": "success",
                               "timestamp": "2026-01-01T00:00:03.000Z"}])
        messages = self.bridge.messages(sid, 50, None)
        users = [part["text"] for message in messages if message["role"] == "user"
                 for part in message["parts"] if part["type"] == "text"]
        self.assertEqual(users, [text])
