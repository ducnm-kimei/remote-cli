"""114: account windows select metadata before opening transcript content."""
import json
import os
from pathlib import Path
import tempfile
import time
import unittest
import uuid
from unittest import mock

from test_bridge import ROOT, rc


class SessionListPolicyTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="list-policy-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.configs = [self.home / name for name in (".claude", ".claude-other")]
        for config in self.configs:
            (config / "projects/fixture").mkdir(parents=True)
        probe = mock.patch.object(rc, "process_snapshot", return_value={})
        probe.start()
        self.addCleanup(probe.stop)
        self.bridge = rc.Bridge("fixture", state=self.work / "state", home=self.home,
            alias_output="alias other='CLAUDE_CONFIG_DIR=$HOME/.claude-other claude'",
            binary=False, agy_binary=False, auto_archive_minutes=0)
        self.addCleanup(self.bridge.close)
        self.clock = time.time() - 1000

    def transcripts(self, config, count=60):
        paths = []
        for index in range(count):
            path = config / "projects/fixture" / (str(uuid.UUID(int=index + 1)) + ".jsonl")
            path.write_text(json.dumps({"type": "user", "cwd": str(self.work),
                "message": {"content": "Request"}}) + '\n{"type":"result"}\n')
            os.utime(path, (self.clock + index, self.clock + index))
            paths.append(path)
        return paths

    def test_two_accounts_get_fifty_each_across_main_and_archive_without_extra_reads(self):
        paths = [self.transcripts(config) for config in self.configs]
        aids = [rc.account_id(config.resolve()) for config in self.configs]
        for aid in aids:
            for path in paths[0][35:]:
                self.bridge.set_archive(aid + ":" + path.stem, True, self.clock, manual=True)
        original, opened = Path.open, set()
        def bounded(path, *args, **kwargs):
            if path.suffix == ".jsonl":
                self.assertNotIn(path, {row for rows in paths for row in rows[:10]})
                opened.add(path)
            return original(path, *args, **kwargs)
        with mock.patch.object(Path, "open", bounded):
            main, cursor = self.bridge.session_page("claude", order="assistant_response")
            archived, archive_cursor = self.bridge.session_page("claude", archived=True, order="assistant_response")
        self.assertIsNone(cursor)
        self.assertIsNone(archive_cursor)
        self.assertEqual(len(opened), 100)
        for aid in aids:
            rows = [row for row in main + archived if row["account"] == aid]
            self.assertEqual(len(rows), 50)
            self.assertEqual({row["nativeId"] for row in rows}, {path.stem for path in paths[0][10:]})
        self.assertEqual([row["updatedAt"] for row in main], sorted((row["updatedAt"] for row in main), reverse=True))

    def test_old_running_and_waiting_sessions_are_always_added(self):
        paths = self.transcripts(self.configs[0])
        aid = self.bridge.default_account
        busy, waiting = (aid + ":" + path.stem for path in paths[:2])
        self.bridge.runtimes[busy] = mock.Mock(status="busy", process=None)
        self.bridge.pending["permission"] = {"request": {"sessionId": waiting}}
        self.addCleanup(self.bridge.runtimes.clear)
        self.addCleanup(self.bridge.pending.clear)
        rows, cursor = self.bridge.session_page("claude")
        self.assertIsNone(cursor)
        self.assertEqual(len(rows), 52)
        self.assertEqual({row["id"] for row in rows[-2:]}, {busy, waiting})

    def test_disk_keeps_pagination_past_the_list_window(self):
        self.transcripts(self.configs[0], 65)
        first = self.bridge.disk_page(limit=40)
        second = self.bridge.disk_page(limit=40, before=first["nextCursor"])
        self.assertEqual(len(first["sessions"]), 40)
        self.assertEqual(len(second["sessions"]), 25)
        self.assertIsNone(second["nextCursor"])

    def test_antigravity_uses_one_window_before_archive_filters(self):
        self.bridge.agy.native = [{"sessionId": str(index), "cwd": str(self.work),
            "updatedAt": rc.timestamp(self.clock + index), "state": "waiting" if index == 0 else "idle"}
            for index in range(60)]
        for index in range(35, 60):
            self.bridge.set_archive("agy:" + str(index), True, self.clock, manual=True)
        rows, cursor = self.bridge.session_page("antigravity", archived=None)
        self.assertIsNone(cursor)
        self.assertEqual(len(rows), 51)
        self.assertEqual({row["id"] for row in rows}, {"agy:" + str(index) for index in [0, *range(10, 60)]})

    def test_codex_only_reads_turns_for_combined_window_and_live_extras(self):
        bridge = self.bridge
        adapter = bridge.codex
        threads = [{"id": str(uuid.UUID(int=index + 1)), "cwd": str(self.work),
            "createdAt": int(self.clock), "updatedAt": int(self.clock) + index,
            "status": {"type": "active", "activeFlags": ["waitingOnApproval"]} if index == 0 else {"type": "idle"},
            "source": "cli"} for index in range(60)]
        def pages(method, params):
            self.assertEqual(method, "thread/list")
            return [threads[35:] if params["archived"] else threads[:35]]
        with mock.patch.object(adapter, "pages", side_effect=pages), mock.patch.object(
                adapter, "response_metadata") as history:
            rows, cursor = adapter.session_page(200, None, None, None)
        self.assertIsNone(cursor)
        self.assertEqual(len(rows), 51)
        self.assertEqual(history.call_count, 51)
        self.assertNotIn("cdx:" + threads[1]["id"], {call.args[0]["id"] for call in history.call_args_list})
