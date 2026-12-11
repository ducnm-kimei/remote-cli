"""158: archive/delete/messages on a hidden background child are idempotent, not 404."""
import unittest
import uuid

import test_bridge as helpers


class HiddenSessionTest(unittest.TestCase):
    setUp = helpers.BridgeTest.setUp
    tearDown = helpers.BridgeTest.tearDown
    request = helpers.BridgeTest.request

    def hidden(self):
        sid = str(uuid.uuid4())
        self.bridge.background_suppressed = {sid}
        return sid

    def events(self, channel):
        found = []
        while True:
            try:
                found.append(channel.get_nowait())
            except Exception:
                return found

    def test_patch_delete_and_messages_are_idempotent_for_suppressed_sessions(self):
        sid = self.hidden()
        channel = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, channel)
        for method, path, body in [("GET", "/sessions/" + sid + "/messages", None),
                                   ("PATCH", "/sessions/" + sid, {"archived": True}),
                                   ("DELETE", "/sessions/" + sid, None)]:
            code, result = self.request(method, path, body)
            self.assertEqual(code, 200, (method, path, result))
            if method == "GET":
                self.assertEqual(result, [])
            else:
                self.assertEqual(result, {"ok": True, "suppressed": True})
        deleted = [event for event in self.events(channel)
                   if event and event["type"] == "session.deleted" and event["sessionId"] == sid]
        self.assertEqual(1, len(deleted))

    def test_repeated_snapshot_and_ack_emit_session_deleted_once(self):
        sid = str(uuid.uuid4())
        channel = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, channel)
        with self.bridge.lock:
            self.bridge._apply_background_work({}, {sid}, set(), {})
            self.bridge._apply_background_work({}, {sid}, set(), {})
            self.bridge.suppressed_ack(sid)
        deleted = [event for event in self.events(channel)
                   if event and event["type"] == "session.deleted" and event["sessionId"] == sid]
        self.assertEqual(1, len(deleted), deleted)

    def test_helper_id_is_also_idempotent(self):
        native = str(uuid.uuid4())
        self.bridge.helper_ids.add(native)
        code, result = self.request("PATCH", "/sessions/" + native, {"archived": True})
        self.assertEqual((200, {"ok": True, "suppressed": True}), (code, result))
        code, result = self.request("GET", "/sessions/" + native + "/messages")
        self.assertEqual((200, []), (code, result))

    def test_helper_deleted_is_not_reemitted_after_a_background_scan(self):
        native = str(uuid.uuid4())
        self.bridge.helper_ids.add(native)
        channel = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, channel)
        with self.bridge.lock:
            self.bridge.suppressed_ack(native)
            self.bridge._apply_background_work({}, set(), set(), {})
            self.bridge.suppressed_ack(native)
        deleted = [event for event in self.events(channel)
                   if event and event["type"] == "session.deleted"]
        self.assertEqual(1, len(deleted), deleted)

    def test_unknown_id_still_returns_404(self):
        unknown = str(uuid.uuid4())
        for method, path, body in [("PATCH", "/sessions/" + unknown, {"archived": True}),
                                   ("DELETE", "/sessions/" + unknown, None),
                                   ("GET", "/sessions/" + unknown + "/messages", None)]:
            code, error = self.request(method, path, body)
            self.assertEqual(404, code, (method, code, error))
