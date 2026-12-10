import json
import os
import sqlite3
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

from test_bridge import ROOT, rc


class SessionTitleTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="titles-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.projects = self.root / "projects"
        self.project = self.projects / "fixture"
        self.project.mkdir(parents=True)
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.execute("CREATE TABLE claude_metadata (path TEXT PRIMARY KEY, mtime INTEGER, size INTEGER, directory TEXT, value TEXT)")
        self.db.execute("CREATE TABLE claude_recovery (path TEXT PRIMARY KEY, mtime INTEGER, size INTEGER, value TEXT)")
        self.db.execute("CREATE TABLE sessions (id TEXT PRIMARY KEY, value TEXT)")
        self.files = rc.ClaudeFiles(self.projects, self.db)
        self.counter = 0

    def transcript(self, rows):
        self.counter += 1
        path = self.project / ("00000000-0000-4000-8000-%012d.jsonl" % self.counter)
        path.write_text("".join(json.dumps(row) + "\n" for row in rows))
        return path

    def user(self, text, cwd):
        return {"type": "user", "uuid": "u", "cwd": cwd, "timestamp": rc.timestamp(1),
                "message": {"content": text}}

    def assistant(self):
        return {"type": "assistant", "timestamp": rc.timestamp(2),
                "message": {"id": "answer", "stop_reason": "end_turn", "content": [{"type": "text", "text": "Done"}]}}

    def title(self, path):
        return self.files.metadata(path, path.stat())["title"]

    def test_custom_title_outranks_lane_and_native_names(self):
        cwd = str(self.root / "wcrm-cook2-S25")
        path = self.transcript([self.user("check s25", cwd),
                                {"type": "agent-name", "agentName": "Agent Name"},
                                {"type": "ai-title", "aiTitle": "AI Title"},
                                {"type": "custom-title", "customTitle": "My Title"}])
        self.assertEqual(self.title(path), "My Title")

    def test_lane_directory_name_outranks_agent_and_ai_titles(self):
        cwd = str(self.root / "wcrm-cook2-S25")
        path = self.transcript([self.user("check s25", cwd),
                                {"type": "agent-name", "agentName": "Agent Name"},
                                {"type": "ai-title", "aiTitle": "AI Title"}])
        self.assertEqual(self.title(path), "wcrm-cook2-S25")

    def test_task_lane_directory_uses_its_basename(self):
        cwd = str(self.root / "wcrm-cook2-S25-11")
        path = self.transcript([self.user("check s25", cwd)])
        self.assertEqual(self.title(path), "wcrm-cook2-S25-11")

    def test_latest_agent_name_outranks_ai_title(self):
        cwd = str(self.root / "plain")
        path = self.transcript([self.user("hello", cwd),
                                {"type": "ai-title", "aiTitle": "AI Title"},
                                {"type": "agent-name", "agentName": "Old Agent"},
                                {"type": "agent-name", "agentName": "New Agent"}])
        self.assertEqual(self.title(path), "New Agent")

    def test_latest_ai_title_is_used_without_agent_name(self):
        cwd = str(self.root / "plain")
        path = self.transcript([self.user("hello", cwd),
                                {"type": "ai-title", "aiTitle": "Old Title"},
                                {"type": "ai-title", "aiTitle": "AI Title"}])
        self.assertEqual(self.title(path), "AI Title")

    def test_first_user_message_is_the_last_fallback(self):
        path = self.transcript([self.user("check s25", str(self.root / "plain"))])
        self.assertEqual(self.title(path), "check s25")

    def test_found_title_survives_transcript_growth_outside_the_window(self):
        cwd = str(self.root / "plain")
        path = self.transcript([self.user("hello", cwd),
                                {"type": "progress", "padding": "x" * 20000},
                                {"type": "agent-name", "agentName": "Agent One"}])
        self.assertEqual(self.files.metadata(path, path.stat(), bounded=True)["title"], "Agent One")
        with path.open("a") as stream:
            stream.write(json.dumps({"type": "progress", "padding": "y" * 60000}) + "\n")
        self.assertEqual(self.files.metadata(path, path.stat(), bounded=True)["title"], "Agent One")

    def bridge_fixture(self):
        bridge = object.__new__(rc.Bridge)
        bridge.accounts = {"fixture": {"hidden": False, "label": "Fixture"}}
        bridge.default_account = "fixture"
        bridge.file_accounts = {"fixture": self.files}
        bridge.legacy_projects = True
        bridge.db = self.db
        self.db.executescript("CREATE TABLE IF NOT EXISTS sessions (id TEXT, value TEXT);"
                              "CREATE TABLE IF NOT EXISTS prompts (session TEXT);"
                              "CREATE TABLE IF NOT EXISTS messages (session TEXT,id TEXT,value TEXT);"
                              "CREATE TABLE IF NOT EXISTS agy_sessions (session TEXT, conversation TEXT);")
        bridge.lock = threading.RLock()
        bridge.closed = threading.Event()
        bridge.pending, bridge.runtimes, bridge.terminal_ids, bridge.helper_ids = {}, {}, set(), set()
        bridge.claude_signals = {"fixture": mock.Mock(live_sessions={})}
        bridge.session_links = mock.Mock(parents=lambda keys: {})
        bridge.refresh_snapshot = lambda *args: None
        bridge.refresh_recovery = lambda value: None
        bridge.classify_session = lambda *args, **kwargs: None
        bridge.apply_flags = lambda value: value.setdefault("archived", False)
        bridge.agy = mock.Mock(sessions=lambda **kwargs: {})
        return bridge

    def stored(self, path, title, auto):
        value = {"id": path.stem, "backend": "claude", "account": "fixture", "nativeId": path.stem,
                 "title": title, "directory": str(self.root / "plain"),
                 "createdAt": rc.timestamp(1), "updatedAt": rc.timestamp(9999), "status": "idle"}
        if auto:
            value["titleAuto"] = True
        self.db.execute("INSERT OR REPLACE INTO sessions VALUES (?,?)", (path.stem, json.dumps(value)))

    def test_app_first_message_title_yields_to_native_names(self):
        cwd = str(self.root / "plain")
        path = self.transcript([self.user("First message", cwd),
                                {"type": "agent-name", "agentName": "Native Name"},
                                self.assistant()])
        self.stored(path, "First message", auto=True)
        bridge = self.bridge_fixture()
        page, _ = bridge.session_page("claude", order="assistant_response")
        self.assertEqual(page[0]["title"], "Native Name")

    def test_user_chosen_app_title_is_kept(self):
        cwd = str(self.root / "plain")
        path = self.transcript([self.user("First message", cwd),
                                {"type": "agent-name", "agentName": "Native Name"},
                                self.assistant()])
        self.stored(path, "User Chosen", auto=False)
        bridge = self.bridge_fixture()
        page, _ = bridge.session_page("claude", order="assistant_response")
        self.assertEqual(page[0]["title"], "User Chosen")

    def test_legacy_first_message_title_yields_to_native_names(self):
        cwd = str(self.root / "plain")
        path = self.transcript([self.user("First message", cwd),
                                {"type": "agent-name", "agentName": "Native Name"},
                                self.assistant()])
        self.stored(path, "First message", auto=False)
        bridge = self.bridge_fixture()
        page, _ = bridge.session_page("claude", order="assistant_response")
        self.assertEqual(page[0]["title"], "Native Name")

    def test_legacy_first_message_title_yields_to_lane_name(self):
        cwd = str(self.root / "wcrm-cook2-S25")
        path = self.transcript([self.user("check s25", cwd), self.assistant()])
        self.stored(path, "check s25", auto=False)
        bridge = self.bridge_fixture()
        page, _ = bridge.session_page("claude", order="assistant_response")
        self.assertEqual(page[0]["title"], "wcrm-cook2-S25")

    def test_legacy_fallback_title_yields_to_native_names(self):
        cwd = str(self.root / "plain")
        path = self.transcript([self.user("First message", cwd),
                                {"type": "agent-name", "agentName": "Native Name"},
                                self.assistant()])
        self.stored(path, "Claude Code · plain", auto=False)
        bridge = self.bridge_fixture()
        page, _ = bridge.session_page("claude", order="assistant_response")
        self.assertEqual(page[0]["title"], "Native Name")

    def test_legacy_title_outside_the_head_window_yields_to_native_names(self):
        cwd = str(self.root / "wcrm-cook2-S25")
        preamble = {"type": "user", "uuid": "p", "cwd": cwd, "timestamp": rc.timestamp(1),
                    "message": {"content": "<command-name>/leader</command-name>" + "x" * 40000}}
        path = self.transcript([preamble, self.user("First message", cwd), self.assistant()])
        self.stored(path, "First message", auto=False)
        bridge = self.bridge_fixture()
        page, _ = bridge.session_page("claude", order="assistant_response")
        self.assertEqual(page[0]["title"], "wcrm-cook2-S25")


if __name__ == "__main__":
    unittest.main()
