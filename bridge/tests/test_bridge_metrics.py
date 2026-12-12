"""Operational metrics expose timing and counts without request or project data."""
import http.client
import re
import sqlite3
import threading
import unittest
from unittest import mock

import test_auto_archive as archives
from test_bridge import rc, wait_for
import test_session_links as trees


class BridgeMetricsTest(unittest.TestCase):
    setUp = archives.AutoArchiveTest.setUp
    open = archives.AutoArchiveTest.open
    transcript = archives.AutoArchiveTest.transcript
    value = archives.AutoArchiveTest.value
    flag = archives.AutoArchiveTest.flag
    request = trees.BridgeTreeTest.request

    def logs(self):
        return (self.work / "state/bridge.log").read_text()

    def test_http_errors_slow_success_and_internal_frames_are_redacted(self):
        sid, _ = self.transcript()
        secret = "PRIVATE_PAYLOAD_AND_TOKEN"
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/prompt?token=" + secret,
                                      {"id": "prompt", "text": secret})[0], 503)
        with mock.patch.object(self.bridge, "relation_snapshot", side_effect=ValueError(secret)):
            self.assertEqual(self.request("GET", "/session-links", {})[0], 500)

        send = rc.Handler.send_response

        def slow(handler, code, message=None):
            # Simulate one second spent serving a request without a timed sleep
            # or changing the clock used by bridge workers.
            handler.request_started -= 1.1
            return send(handler, code, message)

        def events(handler):
            handler.respond(200, {})

        with mock.patch.object(rc.Handler, "send_response", new=slow), \
                mock.patch.object(rc.Handler, "events", new=events):
            with mock.patch.object(self.bridge, "relation_snapshot", return_value={"error": secret}):
                self.assertEqual(self.request("GET", "/session-links", {})[0], 200)
            self.assertEqual(self.request("GET", "/events?token=" + secret, {})[0], 200)
        self.assertEqual(self.request("GET", "/sessions/" + secret + "/queue/" + secret, {})[0], 404)
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        try:
            connection.request("POST", "/accounts/" + secret + "/logout?token=" + secret,
                               body=secret, headers={"Authorization": "Bearer " + secret})
            response = connection.getresponse()
            self.assertEqual(response.status, 401)
            response.read()
        finally:
            connection.close()
        # Metrics follow the response body; wait for the final handler to log.
        wait_for(lambda: "status=401 code=unauthorized" in self.logs(), description="HTTP request metric")
        text = self.logs()
        self.assertRegex(text, r"http.request method=POST route=/sessions/:id/prompt status=503 code=claude_missing duration_ms=\d+\.\d+")
        self.assertRegex(text, r"http.internal_error type=ValueError at=rc_bridge\.py:dispatch_authorized:\d+")
        self.assertRegex(text, r"http.request method=GET route=/session-links status=500 code=internal_error duration_ms=\d+\.\d+")
        self.assertRegex(text, r"http.request method=GET route=/session-links status=200 code=- duration_ms=1\d{3}\.\d+")
        self.assertIn("method=POST route=/accounts/:id/logout status=401 code=unauthorized", text)
        for line in text.splitlines():
            if "http.request " not in line:
                continue
            for field in ("receive_ms", "process_ms", "write_ms", "request_bytes", "response_bytes"):
                self.assertRegex(line, r"\b" + field + r"=\d+(?:\.\d+)?\b")
        for private in (secret, sid, str(self.project), str(self.work), "PRIVATE TITLE", "Bearer", "Authorization", "route=/events"):
            self.assertNotIn(private, text)

    def test_refresh_metrics_only_for_new_relations_or_slow_scans(self):
        parent, transcript = self.transcript()
        directory = transcript.parent / transcript.stem / "subagents"
        directory.mkdir(parents=True)
        (directory / "agent-one.jsonl").write_text('{"type":"result","subtype":"success"}\n')
        self.bridge.refresh_snapshot(force=True)
        self.bridge.refresh_snapshot(force=True)
        lines = [line for line in self.logs().splitlines() if "sessions.refresh_snapshot" in line]
        self.assertEqual(len(lines), 1)
        self.assertIn("new_relations=1", lines[0])

        monotonic, current, offset = rc.time.monotonic, threading.get_ident(), [0]

        def clock():
            return monotonic() + (offset[0] if threading.get_ident() == current else 0)

        def processes():
            offset[0] = 1.1
            return {}

        with mock.patch.object(rc.time, "monotonic", side_effect=clock), \
                mock.patch.object(rc, "process_snapshot", side_effect=processes):
            self.bridge.refresh_snapshot(force=True)
        lines = [line for line in self.logs().splitlines() if "sessions.refresh_snapshot" in line]
        self.assertEqual(len(lines), 2)
        self.assertIn("new_relations=0", lines[-1])
        self.assertGreaterEqual(float(re.search(r"duration_ms=([\d.]+)", lines[-1])[1]), 1000)
        self.assertNotIn(parent, self.logs())
        self.assertNotIn(str(self.project), self.logs())

    def test_auto_archive_counts_each_retention_reason_and_errors(self):
        names = ("archived", "recent", "viewed", "restore_hold", "running", "relation", "held", "error")
        sessions = {name: self.transcript(age=10 if name == "recent" else 600)[0] for name in names}
        self.bridge.refresh_snapshot(force=True)
        with self.bridge.lock, self.bridge.db:
            for name, column in (("viewed", "viewed_at"), ("restore_hold", "restore_hold")):
                sid = sessions[name]
                self.bridge.db.execute("INSERT OR IGNORE INTO session_flags(id) VALUES (?)", (sid,))
                self.bridge.db.execute("UPDATE session_flags SET " + column + "=? WHERE id=?", (self.clock, sid))
        root = lambda name: self.bridge.relation_key("claude", sessions[name])
        self.bridge.session_links.add(root("relation"), root("recent"))
        self.bridge.session_links.protect(root("held"), True, None)
        self.bridge.process_live[sessions["running"]] = {"liveKind": "headless", "state": "running", "status": "active"}
        archive = self.bridge.set_archive

        def apply(sid, *args, **kwargs):
            if sid == sessions["error"]:
                raise sqlite3.OperationalError("PRIVATE TITLE")
            return archive(sid, *args, **kwargs)

        indexes = {aid: files.index for aid, files in self.bridge.file_accounts.items()}
        with mock.patch.object(self.bridge, "set_archive", side_effect=apply):
            self.assertEqual(self.bridge.auto_archive(indexes), 1)
        line = next(line for line in self.logs().splitlines() if "sessions.auto_archive" in line)
        for field in ("archived=1", "recent=1", "viewed=1", "restore_hold=1", "running=1", "relation=1", "held=1", "process_probe=0", "error=1"):
            self.assertIn(field, line)
        self.assertTrue(self.flag(sessions["archived"])["archived"])
        self.assertNotIn("PRIVATE TITLE", self.logs())
        self.assertNotIn(str(self.project), self.logs())

    def test_process_probe_retention_count(self):
        self.transcript()
        self.bridge.refresh_snapshot(force=True)
        self.bridge.processes = rc.ProcessSnapshot()
        self.bridge.processes.available = False
        indexes = {aid: files.index for aid, files in self.bridge.file_accounts.items()}
        self.assertEqual(self.bridge.auto_archive(indexes), 0)
        self.assertIn("process_probe=1", self.logs())

    def test_log_rotation_keeps_every_file_private_even_with_open_umask(self):
        handler = self.bridge.log.handlers[0]
        self.assertIsInstance(handler, rc.logging.handlers.RotatingFileHandler)
        self.assertGreater(handler.maxBytes, 0)
        self.assertGreater(handler.backupCount, 0)
        handler.maxBytes = 160
        previous = rc.os.umask(0)
        try:
            for _ in range(20):
                self.bridge.log.info("http.request method=GET route=/info status=200 code=- duration_ms=1000")
        finally:
            rc.os.umask(previous)
        logs = list((self.work / "state").glob("bridge.log*"))
        self.assertEqual(len(logs), 3)
        self.assertTrue(all(path.stat().st_mode & 0o777 == 0o600 for path in logs))
        self.assertTrue(all(path.stat().st_size < 200 for path in logs))


if __name__ == "__main__":
    unittest.main()
