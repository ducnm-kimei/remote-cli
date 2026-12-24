"""Measured Claude usage from the sanitized 2.1.337 captures; no live CLI calls."""
import copy
import json
import sqlite3
import threading
import unittest
from unittest import mock

from test_bridge import ROOT, rc


FIXTURES = ROOT / "bridge/tests/fixtures"
FIRST = "msg_011ChiPMEkKd7SisL5Kx7mWZ"
TOOL = "msg_011ChiPMLA1kGRHvvRyKEUSd"
LAST = "msg_011ChiPMTTYsBZpGrB12crL5"


class TokenTest(unittest.TestCase):
    def runtime(self, kind=rc.ClaudeProcess):
        process = object.__new__(kind)
        process.bridge = mock.Mock()
        process.bridge.clock.return_value = 1
        process.sid = "fixture"
        process.turn_done = threading.Event()
        stored, events = {}, []
        process.bridge.store_message.side_effect = lambda sid, row: stored.update({row["id"]: copy.deepcopy(row)})
        process.emit = lambda event, data: events.append((event, copy.deepcopy(data)))
        process.begin()
        return process, stored, events

    def test_real_stream_replaces_block_snapshots_and_ignores_result_totals_and_estimates(self):
        process, stored, events = self.runtime()
        for row in rc.json_rows(FIXTURES / "claude_stream.jsonl"):
            if process.status != "busy":
                process.begin()
            process.consume(row)
        self.assertEqual(set(stored), {FIRST, TOOL, LAST})
        self.assertEqual(stored[FIRST]["tokens"], {
            "input": 2, "output": 4, "reasoning": 0, "cache": {"read": 0, "write": 1960}})
        self.assertEqual(stored[TOOL]["tokens"], {
            "input": 2, "output": 99, "reasoning": 83, "cache": {"read": 1327, "write": 687}})
        self.assertEqual(stored[LAST]["tokens"], {
            "input": 2, "output": 8, "reasoning": 0, "cache": {"read": 2014, "write": 222}})
        updates = [row for kind, row in events if kind == "message.updated"]
        self.assertTrue(any(row["tokens"]["reasoning"] == 83 for row in updates))
        completed = [row for kind, row in events if kind == "message.completed"]
        self.assertEqual(completed[-1]["tokens"], stored[LAST]["tokens"])

    def test_native_terminal_history_merges_shared_request_blocks_without_summing(self):
        files = rc.ClaudeFiles(FIXTURES)
        messages = files.messages(FIXTURES / "claude_session.jsonl", 100)
        assistant = {row["id"]: row for row in messages if row["role"] == "assistant"}
        self.assertEqual(set(assistant), {FIRST, TOOL, LAST})
        self.assertEqual(assistant[TOOL]["tokens"], {
            "input": 2, "output": 2, "reasoning": 0, "cache": {"read": 1327, "write": 687}})
        self.assertEqual(len(assistant[TOOL]["parts"]), 2)
        self.assertEqual(sum(row["tokens"]["input"] for row in assistant.values()), 6)
        page = files.messages(FIXTURES / "claude_session.jsonl", 1, LAST)
        self.assertEqual(page[0]["id"], TOOL)
        self.assertEqual(page[0]["tokens"], assistant[TOOL]["tokens"])

    def test_history_with_stream_deltas_retains_final_usage(self):
        rows = rc.ClaudeFiles(FIXTURES).messages(FIXTURES / "claude_stream.jsonl", 100)
        usage = {row["id"]: row["tokens"] for row in rows if row["role"] == "assistant"}
        self.assertEqual(usage[TOOL]["output"], 99)
        self.assertEqual(usage[TOOL]["reasoning"], 83)

    def test_partial_updates_and_replayed_blocks_are_absolute(self):
        usage = {"input_tokens": 10, "output_tokens": 3, "cache_read_input_tokens": 20}
        tokens = rc.claude_tokens(usage)
        self.assertEqual(rc.claude_tokens(usage, tokens), tokens)
        final = rc.claude_tokens({"output_tokens": 100, "output_tokens_details": {"thinking_tokens": 30}}, tokens)
        self.assertEqual(final, {"input": 10, "output": 70, "reasoning": 30, "cache": {"read": 20, "write": 0}})
        self.assertEqual(rc.claude_tokens(usage, final), final)
        self.assertIsNone(rc.claude_tokens({"input_tokens": True, "output_tokens": -1}))
        self.assertIsNone(rc.claude_tokens({"estimated_tokens": 10000}))

    def test_missing_usage_and_child_frames_do_not_invent_tokens(self):
        process, stored, _ = self.runtime()
        row = {"type": "assistant", "message": {"id": "missing", "content": [{"type": "text", "text": "Done"}]}}
        process.consume(dict(row, parent_tool_use_id="child"))
        self.assertFalse(stored)
        process.consume(row)
        self.assertNotIn("tokens", stored["missing"])
        self.assertNotIn("tokens", rc.normal_message(row))
        self.assertEqual(rc.claude_message_usage({"type": "result", "usage": {"input_tokens": 100}}), (None, None))

    def test_antigravity_synthetic_usage_is_not_accepted_as_runtime_evidence(self):
        process, stored, events = self.runtime(rc.AntigravityProcess)
        process.turn_id = "agy-turn"
        for row in rc.json_rows(FIXTURES / "antigravity_stream.jsonl"):
            process.consume(row)
        self.assertTrue(stored)
        self.assertTrue(all("tokens" not in row for row in stored.values()))
        self.assertFalse(any("tokens" in row for _, row in events))
        history = rc.AgyHistory({"id": "agy", "createdAt": rc.timestamp(1)})
        for row in rc.json_rows(FIXTURES / "antigravity_history.jsonl"):
            history.consume(row["params"])
        self.assertTrue(history.rows)
        self.assertTrue(all("tokens" not in row for row in history.rows))

    def test_legacy_durable_overlay_cannot_erase_native_usage(self):
        bridge = object.__new__(rc.Bridge)
        bridge.lock = threading.RLock()
        bridge.worker_lock = threading.Lock()
        bridge.worker_watch = {}
        bridge.background_work = {}
        bridge._watch_worker_parent = lambda _: None
        bridge.db = sqlite3.connect(":memory:")
        self.addCleanup(bridge.db.close)
        for statement in ("CREATE TABLE prompts (session TEXT, uuid TEXT, id TEXT)",
                          "CREATE TABLE auth_rejections (session TEXT, uuid TEXT)",
                          "CREATE TABLE messages (session TEXT, id TEXT, value TEXT)"):
            bridge.db.execute(statement)
        session = {"id": "fixture", "backend": "claude"}
        bridge.session_id = lambda sid: sid
        bridge.session = lambda sid: session
        bridge.account_for = lambda value: "account"
        bridge.native_session = lambda *args: (session, FIXTURES / "claude_session.jsonl")
        bridge.file_accounts = {"account": rc.ClaudeFiles(FIXTURES)}
        original = bridge.file_accounts["account"].messages(FIXTURES / "claude_session.jsonl", 100)[-1]
        legacy = {key: value for key, value in original.items() if key != "tokens"}
        bridge.db.execute("INSERT INTO messages VALUES (?,?,?)", ("fixture", LAST, json.dumps(legacy)))
        self.assertEqual(bridge.messages("fixture", 100, None)[-1]["tokens"], original["tokens"])


if __name__ == "__main__":
    unittest.main()
