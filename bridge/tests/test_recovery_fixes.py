"""Regression tests for task 148: recovery cache, orphan scan and lane naming."""

import json
import re
import sqlite3
import tempfile
from pathlib import Path
import unittest

from test_bridge import ROOT, rc
from test_usage_limit import BridgeCase


class OrphanScanTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="orphan-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.project = self.root / "projects" / "p"
        self.project.mkdir(parents=True)
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.execute("CREATE TABLE claude_metadata (path TEXT PRIMARY KEY, mtime INTEGER, size INTEGER, "
                        "directory TEXT, value TEXT)")
        self.db.execute("CREATE TABLE claude_recovery (path TEXT PRIMARY KEY, mtime INTEGER, size INTEGER, "
                        "value TEXT)")
        self.files = rc.ClaudeFiles(self.root / "projects", self.db)
        self.path = self.project / "00000000-0000-4000-8000-000000000001.jsonl"

    def row(self, kind, content, **extra):
        return dict({"type": kind, "cwd": str(self.root), "timestamp": rc.timestamp(1),
                     "message": {"content": content}}, **extra)

    def write(self, rows):
        self.path.write_text("".join(json.dumps(row) + "\n" for row in rows))

    def tool_use(self, tool_id):
        return {"type": "tool_use", "id": tool_id, "name": "Bash", "input": {"command": "secret"}}

    def tool_result(self, tool_id):
        return {"type": "tool_result", "tool_use_id": tool_id, "content": "ok"}

    def test_non_conversation_records_never_mark_a_resolved_tool_as_orphaned(self):
        self.write([
            self.row("assistant", [self.tool_use("good")]),
            self.row("user", [self.tool_result("good")]),
            # A copy of the API request repeats the tool_use after the result.
            self.row("api-request-blob", [self.tool_use("good")]),
            self.row("assistant", [self.tool_use("real-orphan")]),
        ])
        self.assertEqual(self.files.orphaned_tools(self.path), {"real-orphan"})

    def test_sidechain_records_are_still_ignored(self):
        self.write([
            self.row("assistant", [self.tool_use("good")]),
            self.row("user", [self.tool_result("good")]),
            self.row("assistant", [self.tool_use("side")], isSidechain=True),
        ])
        self.assertEqual(self.files.orphaned_tools(self.path), set())

    def test_old_cache_rows_are_discarded_even_with_the_same_signature(self):
        self.write([
            self.row("assistant", [self.tool_use("good")]),
            self.row("user", [self.tool_result("good")]),
        ])
        info = self.path.stat()
        self.db.execute("INSERT OR REPLACE INTO claude_recovery VALUES (?,?,?,?)",
                        (str(self.path), info.st_mtime_ns, info.st_size, json.dumps(["good"])))
        self.db.commit()
        # The legacy row claimed an orphan; the scan must ignore the old format.
        self.assertEqual(self.files.orphaned_tools(self.path), set())

    def test_old_cached_recovery_context_is_not_reused_as_a_title(self):
        user = {"type": "user", "uuid": "u", "cwd": str(self.root), "timestamp": rc.timestamp(1),
                "message": {"content": "Real title"}}
        padding = (json.dumps({"type": "progress", "padding": "x" * 2000}) + "\n") * 10
        self.path.write_text(json.dumps(user) + "\n" + padding)
        info = self.path.stat()
        prefix = "Previous conversation (reference only; denied tool)"
        value = {"id": self.path.stem, "backend": "claude", "directory": str(self.root),
                 "title": prefix, "scannedTitle": prefix, "metadataVersion": 13,
                 "origin": "terminal", "state": "idle"}
        self.db.execute("INSERT OR REPLACE INTO claude_metadata VALUES (?,?,?,?,?)",
                        (str(self.path), info.st_mtime_ns, info.st_size, str(self.root),
                         json.dumps(value)))
        self.db.commit()
        session = self.files.metadata(self.path, info, force_first_user=True)
        self.assertEqual(session["title"], "Real title")
        self.assertFalse(session["title"].startswith("Previous conversation"))


class RecoveryUpgradeTest(BridgeCase):
    def transcript(self, session):
        aid = self.bridge.default_account
        directory = session["directory"]
        slug = re.sub(r"[^a-zA-Z0-9]", "-", directory)
        project = Path(self.bridge.accounts[aid]["configDir"]) / "projects" / slug
        project.mkdir(parents=True, exist_ok=True)
        path = project / (session["nativeId"] + ".jsonl")
        rows = [
            {"type": "assistant", "cwd": directory, "timestamp": rc.timestamp(1),
             "message": {"id": "a", "content": [
                 {"type": "tool_use", "id": "resolved", "name": "Bash", "input": {"command": "x"}}]}},
            {"type": "user", "cwd": directory, "timestamp": rc.timestamp(2),
             "message": {"content": [
                 {"type": "tool_result", "tool_use_id": "resolved", "content": "ok"}]}},
        ]
        path.write_text("".join(json.dumps(row) + "\n" for row in rows))
        return path

    def stored(self, sid):
        with self.bridge.lock:
            return json.loads(self.bridge.db.execute(
                "SELECT value FROM sessions WHERE id=?", (sid,)).fetchone()[0])

    def write_stored(self, sid, value):
        with self.bridge.lock:
            self.bridge.db.execute("UPDATE sessions SET value=? WHERE id=?", (json.dumps(value), sid))
            self.bridge.db.commit()

    def test_stale_cache_and_wrong_flag_are_dropped_after_upgrade(self):
        sid = self.create()
        session = self.bridge.session(sid)
        path = self.transcript(session)
        info = path.stat()
        with self.bridge.lock:
            self.bridge.db.execute("INSERT OR REPLACE INTO claude_recovery VALUES (?,?,?,?)",
                                   (str(path), info.st_mtime_ns, info.st_size, json.dumps(["resolved"])))
            self.bridge.db.commit()
        value = self.stored(sid)
        value["needsRecovery"] = True
        self.write_stored(sid, value)
        self.restart()
        self.assertFalse(self.stored(sid).get("needsRecovery", False))
        self.assertFalse(self.bridge.session(sid)["needsRecovery"])
        # The stale cache row must not survive, either.
        self.assertEqual(self.bridge.files.orphaned_tools(path), set())

    def test_previous_conversation_context_is_not_a_session_name(self):
        sid = self.create()
        session = self.bridge.session(sid)
        path = self.transcript(session)
        rows = [json.loads(line) for line in path.read_text().splitlines()]
        rows.insert(0, {"type": "user", "cwd": session["directory"],
                        "timestamp": rc.timestamp(1),
                        "message": {"content": "Previous conversation (reference only; denied tool):\nold"}})
        path.write_text("".join(json.dumps(row) + "\n" for row in rows))
        with self.bridge.lock:
            value = self.bridge.files.metadata(path, path.stat(), force_first_user=True)
        self.assertFalse(value["title"].startswith("Previous conversation"))
        self.assertFalse(self.bridge.files.matches_user_title(path, "Previous conversation (reference only"))


if __name__ == "__main__":
    unittest.main()
