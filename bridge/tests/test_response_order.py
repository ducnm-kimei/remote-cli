import json
import os
from pathlib import Path
import sqlite3
import threading
import tempfile
import unittest
from unittest import mock

from test_bridge import ROOT, rc


class ResponseOrderTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="response-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.projects = self.root / "projects"
        self.project = self.projects / "fixture"
        self.project.mkdir(parents=True)
        self.db = sqlite3.connect(":memory:")
        self.addCleanup(self.db.close)
        self.db.execute("CREATE TABLE claude_metadata (path TEXT PRIMARY KEY, mtime INTEGER, size INTEGER, directory TEXT, value TEXT)")
        self.files = rc.ClaudeFiles(self.projects, self.db)

    def transcript(self, number, response=10, reason="end_turn", text="Done"):
        path = self.project / ("00000000-0000-4000-8000-%012d.jsonl" % number)
        rows = [{"type": "user", "uuid": "u", "cwd": str(self.root), "timestamp": rc.timestamp(1),
                 "message": {"content": "Request"}},
                {"type": "assistant", "timestamp": rc.timestamp(response),
                 "message": {"id": "answer-%d" % number, "stop_reason": reason,
                             "content": [{"type": "text", "text": text}]}}]
        path.write_text("".join(json.dumps(row) + "\n" for row in rows))
        return path

    def test_native_response_does_not_follow_mtime_and_survives_warm_cache(self):
        path = self.transcript(1)
        first = self.files.metadata(path, path.stat())
        self.assertEqual(first.get("lastAssistantResponseAt"), rc.timestamp(10))
        self.assertEqual(first.get("lastAssistantResponseId"), "answer-1")
        os.utime(path, (1000, 1000))
        second = self.files.metadata(path, path.stat())
        self.assertEqual(second["lastAssistantResponseAt"], first["lastAssistantResponseAt"])
        restarted = rc.ClaudeFiles(self.projects, self.db)
        with mock.patch.object(Path, "open", side_effect=AssertionError("warm cache read transcript")):
            self.assertEqual(restarted.metadata(path, path.stat())["lastAssistantResponseAt"], rc.timestamp(10))

    def test_intermediate_empty_and_failed_turns_have_no_response(self):
        for number, reason, text in [(1, "tool_use", "I will inspect"), (2, "max_tokens", "Partial"),
                                     (3, "end_turn", " \n "), (4, None, "Unverified")]:
            path = self.transcript(number, reason=reason, text=text)
            self.assertIsNone(self.files.metadata(path, path.stat()).get("lastAssistantResponseAt"))

    def test_result_confirms_text_with_original_timestamp_and_rejects_interrupt(self):
        for number, error in [(1, False), (2, True)]:
            path = self.transcript(number, reason=None)
            with path.open("a") as stream:
                stream.write(json.dumps({"type": "result", "subtype": "success", "is_error": error,
                                         "stop_reason": "end_turn", "timestamp": rc.timestamp(50)}) + "\n")
            value = self.files.metadata(path, path.stat())
            self.assertEqual(value.get("lastAssistantResponseAt"), None if error else rc.timestamp(10))

    def bridge_fixture(self):
        # No Bridge constructor: no processes, discovery, accounts or real data.
        bridge = object.__new__(rc.Bridge)
        bridge.accounts = {"fixture": {"hidden": False, "label": "Fixture"}}
        bridge.default_account = "fixture"
        bridge.file_accounts = {"fixture": self.files}
        bridge.legacy_projects = True
        bridge.db = self.db
        self.db.executescript("CREATE TABLE sessions (id TEXT, value TEXT); CREATE TABLE prompts (session TEXT); CREATE TABLE messages (session TEXT,id TEXT,value TEXT); CREATE TABLE agy_sessions (session TEXT, conversation TEXT);")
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

    def test_all_pages_select_by_response_before_limiting_and_ignore_metadata_churn(self):
        paths = [self.transcript(i, response=100 - i) for i in range(1, 8)]
        for index, path in enumerate(paths):
            os.utime(path, (1000 + index, 1000 + index))  # Activity order is reversed.
        bridge = self.bridge_fixture()
        seen, cursor, pages = [], None, 0
        while True:
            rows, cursor = bridge.session_page("claude", limit=2, before=cursor, order="assistant_response")
            seen.extend(row["id"] for row in rows)
            pages += 1
            if not cursor:
                break
        self.assertEqual(seen, [path.stem for path in paths])
        self.assertEqual(pages, 4)
        os.utime(paths[-1], (9999, 9999))
        self.assertEqual(bridge.session_page("claude", limit=2, order="assistant_response")[0][0]["id"], paths[0].stem)
        with mock.patch.object(Path, "open", side_effect=AssertionError("warm list scanned transcript")):
            bridge.session_page("claude", limit=2, order="assistant_response")

    def test_new_response_persists_once_and_antigravity_history_never_fabricates_time(self):
        bridge = self.bridge_fixture()
        sid = "agy:fixture"
        bridge.record_activity = lambda sid: None
        self.db.execute("INSERT INTO sessions VALUES (?,?)", (sid, json.dumps({"id": sid})))
        message = {"id": "final", "role": "assistant", "completedAt": rc.timestamp(20), "turnComplete": True,
                   "parts": [{"type": "text", "text": "Done"}]}
        bridge.store_message(sid, message)
        bridge.store_message(sid, dict(message, completedAt=rc.timestamp(200)))
        stored = json.loads(self.db.execute("SELECT value FROM sessions").fetchone()[0])
        self.assertEqual(stored["lastAssistantResponseAt"], rc.timestamp(20))
        bridge.store_message(sid, dict(message, id="next", completedAt=rc.timestamp(30)))
        bridge.store_message(sid, dict(message, completedAt=rc.timestamp(300)))
        stored = json.loads(self.db.execute("SELECT value FROM sessions").fetchone()[0])
        self.assertEqual(stored["lastAssistantResponseId"], "next")
        adapter = object.__new__(rc.AntigravityAdapter)
        adapter.bridge, adapter.native = bridge, [{"sessionId": "old", "cwd": str(self.root), "updatedAt": rc.timestamp(999)}]
        value = adapter.sessions(discover=False)["agy:old"]
        self.assertEqual(value["createdAt"], rc.timestamp(0))
        self.assertNotIn("lastAssistantResponseAt", value)
        history = rc.AgyHistory(value)
        history.consume({"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Old answer"}}})
        self.assertNotIn("completedAt", history.rows[0])

    def test_large_transcript_uses_only_head_tail_and_preserves_cached_answer_outside_window(self):
        path = self.transcript(1)
        with path.open("a") as stream:
            stream.write(json.dumps({"type": "progress", "padding": "x" * 100000}) + "\n")
            stream.write(json.dumps({"type": "assistant", "timestamp": rc.timestamp(50), "message": {
                "id": "latest", "stop_reason": "end_turn", "content": "Final"}}) + "\n")
        original_open, reads = Path.open, []
        class Budget:
            def __init__(self, stream): self.stream = stream
            def __enter__(self): return self
            def __exit__(self, *args): self.stream.close()
            def read(self, size=-1):
                reads.append(size)
                if size < 0 or size > 16384: raise AssertionError("unbounded transcript read")
                return self.stream.read(size)
            def seek(self, *args): return self.stream.seek(*args)
        with mock.patch.object(Path, "open", lambda path, *args, **kwargs: Budget(original_open(path, *args, **kwargs))), \
                mock.patch.object(rc, "json_rows", side_effect=AssertionError("full transcript scan")):
            value = self.files.metadata(path, path.stat(), bounded=True)
        self.assertEqual(reads, [16384, 16384])
        self.assertEqual(value["lastAssistantResponseId"], "latest")
        with path.open("a") as stream:
            stream.write(json.dumps({"type": "custom-title", "customTitle": "x" * 40000}) + "\n")
        value = self.files.metadata(path, path.stat(), bounded=True)
        self.assertEqual(value["lastAssistantResponseId"], "latest")
        self.assertEqual(value["lastAssistantResponseAt"], rc.timestamp(50))

    def test_bounded_listing_does_not_cache_a_missing_title_as_complete(self):
        path = self.project / "00000000-0000-4000-8000-000000000001.jsonl"
        rows = [{"type": "progress", "cwd": str(self.root)}, {"type": "progress", "padding": "x" * 40000},
                {"type": "user", "message": {"content": "Real request"}},
                {"type": "progress", "padding": "x" * 40000}]
        path.write_text("".join(json.dumps(row) + "\n" for row in rows))
        self.files.metadata(path, path.stat(), bounded=True)
        self.assertEqual(self.files.metadata(path, path.stat())["title"], "Real request")
        self.db.execute("DELETE FROM claude_metadata")
        self.files.cache.clear()
        bridge = self.bridge_fixture()
        page = bridge.session_page("claude", order="assistant_response")[0]
        self.assertEqual(page[0]["title"], "Real request")
        with path.open("a") as stream:
            stream.write(json.dumps({"type": "progress"}) + "\n")
        with mock.patch.object(rc, "json_rows", side_effect=AssertionError("title rescanned")):
            self.assertEqual(bridge.session_page("claude", order="assistant_response")[0][0]["title"], "Real request")

    def test_first_page_keeps_old_live_sessions_without_duplicates_or_gaps(self):
        paths = [self.transcript(i, response=100 - i) for i in range(1, 8)]
        for path in paths:
            os.utime(path, (1000, 1000))  # A recent mtime alone would count as active.
        busy, waiting = paths[-1].stem, paths[-2].stem
        bridge = self.bridge_fixture()
        bridge.runtimes = {busy: mock.Mock(status="busy")}
        bridge.pending = {"p": {"request": {"sessionId": waiting}}}
        first, cursor = bridge.session_page("claude", limit=2, order="assistant_response")
        self.assertEqual([row["id"] for row in first], [paths[0].stem, paths[1].stem, waiting, busy])
        bridge.runtimes, bridge.pending = {}, {}  # State changes must not repeat or drop rows.
        seen = [row["id"] for row in first]
        while cursor:
            rows, cursor = bridge.session_page("claude", limit=2, before=cursor, order="assistant_response")
            seen.extend(row["id"] for row in rows)
        self.assertCountEqual(seen, [path.stem for path in paths])

    def test_owned_claude_and_agy_complete_only_the_final_visible_success(self):
        bridge = self.bridge_fixture()
        bridge.record_activity = lambda sid: None
        bridge.reject_permissions = lambda *args: None
        bridge.save_turn_state = lambda *args: None
        for process_type in (rc.ClaudeProcess, rc.AntigravityACPProcess, rc.AntigravityProcess):
            for mode in ("success", "interrupt", "empty", "reasoning", "intro-tool"):
                sid = process_type.__name__ + mode
                self.db.execute("INSERT INTO sessions VALUES (?,?)", (sid, json.dumps({"id": sid})))
                process = object.__new__(process_type)
                process.bridge, process.sid, process.status = bridge, sid, "busy"
                process.turn_done, process.completed, process.tools = threading.Event(), set(), {}
                events = []
                process.emit = lambda kind, data: events.append((kind, data))
                process.current = {"id": "intro", "role": "assistant", "parts": [{"id": "intro-text", "type": "text", "text": "I will inspect"}]}
                process.complete_message(process.current)
                value = json.loads(self.db.execute("SELECT value FROM sessions WHERE id=?", (sid,)).fetchone()[0])
                self.assertNotIn("lastAssistantResponseAt", value)
                parts = [{"id": "text", "type": "text", "text": "Done" if mode != "empty" else " \n "}]
                if mode == "reasoning": parts[0]["type"] = "reasoning"
                if mode == "intro-tool": parts.append({"id": "tool", "type": "tool", "status": "completed"})
                process.current = {"id": "final", "role": "assistant", "parts": parts}
                with mock.patch.object(rc, "now", return_value=rc.timestamp(20)):
                    process.finish(interrupted=mode == "interrupt")
                value = json.loads(self.db.execute("SELECT value FROM sessions WHERE id=?", (sid,)).fetchone()[0])
                self.assertEqual(value.get("lastAssistantResponseAt"), rc.timestamp(20) if mode == "success" else None)
                completions = [data for kind, data in events if kind == "message.completed"]
                self.assertFalse(completions[0]["turnComplete"])
                self.assertEqual(completions[-1]["turnComplete"], mode == "success")


if __name__ == "__main__":
    unittest.main()
