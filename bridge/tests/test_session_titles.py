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

    def test_lane_directory_code_outranks_agent_and_ai_titles(self):
        cwd = str(self.root / "wcrm-cook2-S25")
        path = self.transcript([self.user("check s25", cwd),
                                {"type": "agent-name", "agentName": "Agent Name"},
                                {"type": "ai-title", "aiTitle": "AI Title"}])
        self.assertEqual(self.title(path), "S25")

    def test_task_lane_code_keeps_its_phase_suffix(self):
        cwd = str(self.root / "wcrm-cook2-S25-11")
        path = self.transcript([self.user("check s25", cwd)])
        self.assertEqual(self.title(path), "S25-11")

    def test_lane_code_is_uppercase(self):
        cwd = str(self.root / "spamkt-cook2-s10")
        path = self.transcript([self.user("check s10", cwd)])
        self.assertEqual(self.title(path), "S10")

    def test_lane_code_pattern_is_configurable(self):
        policy = rc.AttachPolicy(policy="all", leader_pattern=r".*", task_pattern=r".*",
                                 lane_code_pattern=r"(?i)(k\d+)$")
        files = rc.ClaudeFiles(self.projects, self.db, policy)
        cwd = str(self.root / "team-k7")
        path = self.transcript([self.user("check k7", cwd)])
        self.assertEqual(files.metadata(path, path.stat())["title"], "K7")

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

    def test_legacy_title_matching_a_later_user_turn_yields_to_the_lane_code(self):
        cwd = str(self.root / "wcrm-cook2-S25-11")
        path = self.transcript([self.user("Previous conversation (reference only)", cwd),
                                self.user("check s25", cwd), self.assistant()])
        self.stored(path, "check s25", auto=False)
        bridge = self.bridge_fixture()
        page, _ = bridge.session_page("claude", order="assistant_response")
        self.assertEqual(page[0]["title"], "S25-11")

    def test_legacy_title_matching_an_app_message_yields_to_the_lane_code(self):
        cwd = str(self.root / "wcrm-cook2-S25-11")
        path = self.transcript([self.user("Previous conversation (reference only)", cwd),
                                self.assistant()])
        self.stored(path, "check s25", auto=False)
        bridge = self.bridge_fixture()
        self.db.execute("INSERT INTO messages VALUES (?,?,?)", (path.stem, "m", json.dumps({
            "id": "m", "role": "user", "parts": [{"type": "text", "text": "check s25"}]})))
        page, _ = bridge.session_page("claude", order="assistant_response")
        self.assertEqual(page[0]["title"], "S25-11")

    def test_unverifiable_legacy_title_in_a_lane_is_kept(self):
        cwd = str(self.root / "wcrm-cook2-S25-11")
        path = self.transcript([self.user("hello", cwd), self.assistant()])
        self.stored(path, "My Own Name", auto=False)
        bridge = self.bridge_fixture()
        page, _ = bridge.session_page("claude", order="assistant_response")
        self.assertEqual(page[0]["title"], "My Own Name")

    def test_each_cli_uses_the_lane_code(self):
        bridge = self.bridge_fixture()
        cwd = str(self.root / "project-cook2-s10")
        for backend in ("codex", "opencode", "antigravity"):
            with self.subTest(backend=backend):
                value = {"id": backend + ":native", "backend": backend, "directory": cwd,
                         "title": "Generated title", "titleAuto": True}
                self.assertEqual(bridge.apply_lane_title(value)["title"], "S10")

    def test_phase_child_of_a_task_lane_shows_the_lane_code_and_phase(self):
        cwd = str(self.root / "wcrm-cook2-S25-11")
        parent = self.transcript([self.user("task", cwd), self.assistant()])
        child = self.transcript([dict(self.user("phase", cwd), entrypoint="sdk-cli"), self.assistant()])
        reopened = self.transcript([dict(self.user("task", cwd), entrypoint="cli"), self.assistant()])
        bridge = self.bridge_fixture()
        bridge.session_links.parents = mock.Mock(
            return_value={bridge.relation_key("claude", row.stem): "claude:" + parent.stem
                          for row in (child, reopened)})
        page, _ = bridge.session_page("claude", order="assistant_response")
        titles = {row["id"]: row["title"] for row in page}
        self.assertEqual(titles[parent.stem], "S25-11")
        self.assertEqual(titles[child.stem], "S25-11 · phase")
        self.assertEqual(titles[reopened.stem], "S25-11")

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
        bridge.attach_policy = rc.DEFAULT_ATTACH_POLICY
        bridge.claude_signals = {"fixture": mock.Mock(live_sessions={})}
        bridge.session_links = mock.Mock(parents=lambda keys: {}, tree_parents=lambda keys: {})
        bridge.sync_derived_links = lambda values: None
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
        self.assertEqual(page[0]["title"], "S25")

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
        self.assertEqual(page[0]["title"], "S25")


if __name__ == "__main__":
    unittest.main()
