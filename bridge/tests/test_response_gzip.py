"""Compression negotiation without home state, subprocesses or listening ports."""
import gzip
import io
import queue
import threading
import unittest
from email.message import Message
from types import SimpleNamespace

from test_bridge import rc


class ResponseGzipTest(unittest.TestCase):
    def handler(self, accept=None):
        handler = object.__new__(rc.Handler)
        handler.headers = Message()
        if accept is not None:
            handler.headers["Accept-Encoding"] = accept
        handler.wfile = io.BytesIO()
        handler.response_bytes = 0
        handler.write_seconds = 0
        handler.sent = {}
        handler.send_response = lambda status: None
        handler.send_header = lambda key, value: handler.sent.update({key: value})
        handler.end_headers = lambda: None
        return handler

    def test_large_body_negotiates_gzip_and_counts_wire_bytes(self):
        body = {"sessions": ["Tiếng Việt"] * 1000}
        expected = rc.encode(body).encode()
        for accept, compressed in ((None, False), ("br, gzip", True),
                                   ("GZip; q=0.5", True), ("gzip;q=0", False),
                                   ("gzip;q=invalid", False), ("xgzip", False)):
            with self.subTest(accept=accept):
                handler = self.handler(accept)
                handler.respond(200, body)
                wire = handler.wfile.getvalue()
                self.assertEqual(handler.sent.get("Content-Encoding"),
                                 "gzip" if compressed else None)
                self.assertEqual(handler.sent["Vary"], "Accept-Encoding")
                self.assertEqual(int(handler.sent["Content-Length"]), len(wire))
                self.assertEqual(handler.response_bytes, len(wire))
                self.assertEqual(gzip.decompress(wire) if compressed else wire, expected)
                if compressed:
                    self.assertLess(len(wire), len(expected))

    def test_small_body_stays_plain(self):
        handler = self.handler("gzip")
        handler.respond(200, {"ok": True})
        self.assertNotIn("Content-Encoding", handler.sent)
        self.assertEqual(handler.wfile.getvalue(), rc.encode({"ok": True}).encode())

    def test_malformed_request_without_parsed_headers_stays_plain(self):
        handler = self.handler()
        del handler.headers
        handler.respond(400, {"error": {"code": "http_error", "message": "x" * 2048}})
        self.assertNotIn("Content-Encoding", handler.sent)

    def test_threshold_is_utf8_bytes_inclusive(self):
        for size in (1023, 1024):
            body = "a" * (size - 2)  # JSON string includes two quotation marks.
            handler = self.handler("gzip")
            handler.respond(200, body)
            self.assertEqual("Content-Encoding" in handler.sent, size >= 1024)

    def test_sse_is_never_compressed(self):
        handler = self.handler("gzip")
        channel = queue.Queue()
        channel.put({"text": "x" * 4096})
        channel.put(None)
        handler.server = SimpleNamespace(
            streams=threading.Semaphore(1),
            bridge=SimpleNamespace(
                bus=SimpleNamespace(subscribe=lambda: channel, unsubscribe=lambda _: None),
                closed=threading.Event(), heartbeat_seconds=1))
        handler.connection = SimpleNamespace(settimeout=lambda _: None)
        handler.events()
        self.assertNotIn("Content-Encoding", handler.sent)
        self.assertNotIn("Content-Length", handler.sent)
        self.assertTrue(handler.wfile.getvalue().startswith(b": hb\n\ndata: "))
        self.assertGreater(len(handler.wfile.getvalue()), 4096)


if __name__ == "__main__":
    unittest.main()
