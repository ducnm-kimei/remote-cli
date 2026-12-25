import tempfile
import threading
import unittest
from pathlib import Path

from test_bridge import rc, ROOT


class PushDispatcherTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="push-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.sent = []
        self.event = threading.Event()

    def _sender(self, url, payload):
        self.sent.append((url, payload))
        self.event.set()

    def test_register_dispatches_when_unobserved_and_respects_idle_cooldown(self):
        dispatcher = rc.PushDispatcher(Path(self.temp.name), sender=self._sender)
        bus = rc.EventBus(on_unobserved=dispatcher.notify)
        token = "a" * 64
        dispatcher.register({
            "deviceToken": token,
            "relayUrl": "https://push.example.com/",
            "serverId": "srv-1",
            "sandbox": True,
        })
        bus.emit("permission.asked", "s-1", {"id": "p-1"}, backend="antigravity")
        self.assertTrue(self.event.wait(timeout=2))
        self.assertEqual(len(self.sent), 1)
        url, payload = self.sent[0]
        self.assertEqual(url, "https://push.example.com/v1/push")
        self.assertEqual(payload["deviceToken"], token)
        self.assertEqual(payload["serverId"], "srv-1")
        self.assertEqual(payload["sessionId"], "s-1")
        self.assertEqual(payload["interruptionLevel"], "time-sensitive")
        self.assertTrue(payload["sandbox"])

        # When an SSE listener is attached, push is suppressed.
        self.event.clear()
        ch = bus.subscribe()
        bus.emit("session.error", "s-1", {"message": "boom"}, backend="antigravity")
        self.assertFalse(self.event.wait(timeout=0.2))
        bus.unsubscribe(ch)

        # Idle push fires once and is deduplicated within cooldown.
        self.event.clear()
        bus.emit("session.status", "s-1", {"status": "idle"}, backend="antigravity")
        self.assertTrue(self.event.wait(timeout=2))
        self.assertEqual(len(self.sent), 2)
        self.event.clear()
        bus.emit("session.status", "s-1", {"status": "idle"}, backend="antigravity")
        self.assertFalse(self.event.wait(timeout=0.2))

    def test_rejects_non_https_relay_or_invalid_token(self):
        dispatcher = rc.PushDispatcher(Path(self.temp.name), sender=self._sender)
        with self.assertRaises(rc.ApiError):
            dispatcher.register({"deviceToken": "short", "relayUrl": "https://push.example.com", "serverId": "s"})
        with self.assertRaises(rc.ApiError):
            dispatcher.register({"deviceToken": "a" * 64, "relayUrl": "http://push.example.com", "serverId": "s"})
