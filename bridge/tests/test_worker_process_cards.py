"""160: a workflow `claude -p` process in a task folder becomes a worker card."""
import io
import json
import logging
import os
from pathlib import Path
import tempfile
import time
import unittest
import uuid
from unittest import mock

from test_bridge import rc


class ProcessWorkerCardsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="process-worker-")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.projects = self.home / ".claude" / "projects"
        self.projects.mkdir(parents=True)
        (self.home / ".claude" / "sessions").mkdir(parents=True)
        (self.home / ".local/share/opencode/storage/session/p").mkdir(parents=True)
        self.bridge = rc.Bridge("pw", state=self.work / "state", binary=False, agy_binary=False,
                                home=self.home, heartbeat_seconds=0.05)
        self.task = self.work / "proj-s15-03"
        self.task.mkdir()
        self.started = int(time.time()) - 20
        self.parent_native = str(uuid.uuid4())
        self.child_native = str(uuid.uuid4())
        self.parent_pid = 42001
        self.child_pid = 42002
        self.parent_sid = self.scoped(self.parent_native)
        self.child_sid = self.scoped(self.child_native)
        self.epoch = time.time() - 600

    def tearDown(self):
        self.bridge.close()
        self.temp.cleanup()

    def scoped(self, native):
        return native if self.bridge.legacy_projects else self.bridge.default_account + ":" + native

    def transcript(self, native, directory=None):
        path = self.projects / "p-project" / (native + ".jsonl")
        path.parent.mkdir(exist_ok=True)
        row = {"type": "user", "cwd": str(directory or self.task),
               "timestamp": "2026-12-11T00:59:00Z", "message": {"content": "hi"}}
        path.write_text(json.dumps(row) + "\n")
        os.utime(path, (self.epoch, self.epoch))
        return path

    def registry(self, pid, native, kind="interactive", directory=None):
        path = self.home / ".claude" / "sessions" / (str(pid) + ".json")
        path.write_text(json.dumps({
            "pid": pid, "procStart": self.started, "sessionId": native, "status": "idle",
            "kind": kind, "cwd": str(directory or self.task), "entrypoint": "cli"}))

    def snapshot(self, child=True, interactive=1):
        rows = rc.ProcessSnapshot()
        rows[self.parent_pid] = {"ppid": 1, "started": self.started,
                                 "backend": "claude", "headless": False}
        for index in range(1, interactive):
            pid = self.parent_pid + index * 10
            rows[pid] = {"ppid": 1, "started": self.started,
                         "backend": "claude", "headless": False}
        if child:
            rows[self.child_pid] = {"ppid": 1, "started": self.started,
                                    "backend": "claude", "headless": True}
        return rows

    def scan(self, **kwargs):
        rows = self.snapshot(**kwargs)
        with mock.patch.object(rc, "process_snapshot", return_value=rows), \
                mock.patch.object(rc, "process_cwd", return_value=str(self.task)):
            self.bridge.refresh_snapshot(force=True)
        return rows

    def sessions(self):
        rows, _ = self.bridge.session_page("claude")
        return {row["id"]: row for row in rows}

    def cards(self, sid):
        # 158: request threads read the cache the background publisher fills.
        self.bridge.worker_cards_cache[sid] = self.bridge.worker_cards(sid)
        return [row for row in self.bridge.messages(sid, 100, None)
                if row.get("type") == "workerTask"]

    def fixture(self, child=True, interactive=1):
        self.transcript(self.parent_native)
        self.registry(self.parent_pid, self.parent_native, directory=self.task)
        for index in range(1, interactive):
            native = str(uuid.uuid4())
            self.transcript(native)
            self.registry(self.parent_pid + index * 10, native, directory=self.task)
        self.registry(self.child_pid, self.child_native, directory=self.task)
        self.scan(child=child, interactive=interactive)

    def test_headless_process_in_a_task_folder_becomes_a_card(self):
        self.fixture()
        rows = self.sessions()
        self.assertIn(self.parent_sid, rows)
        self.assertNotIn(self.child_sid, rows)
        (card,) = self.cards(self.parent_sid)
        self.assertEqual(card["backend"], "claude")
        self.assertEqual(card["status"], "running")
        self.assertIsNone(card["progress"])
        for key in ("id", "title", "startedAt", "updatedAt", "createdAt"):
            self.assertIn(key, card)
        self.assertNotIn(str(self.work), json.dumps(card))

    def test_opencode_run_beside_one_task_session_becomes_an_opencode_card(self):
        self.transcript(self.parent_native)
        self.registry(self.parent_pid, self.parent_native, directory=self.task)
        rows = rc.ProcessSnapshot()
        rows[self.parent_pid] = {"ppid": 1, "started": self.started,
                                 "backend": "claude", "headless": False}
        rows[self.child_pid] = {"ppid": 1, "started": self.started,
                                "backend": "opencode", "headless": True}
        with mock.patch.object(rc, "process_snapshot", return_value=rows), \
                mock.patch.object(rc, "process_cwd", return_value=str(self.task)):
            self.bridge.refresh_snapshot(force=True)
        self.assertIn(self.parent_sid, self.sessions())
        (card,) = self.cards(self.parent_sid)
        self.assertEqual(card["backend"], "opencode")
        self.assertEqual(card["status"], "running")
        self.assertIsNone(card["progress"])
        entry = next(value for value in self.bridge.process_workers.values()
                     if value.get("backend") == "opencode")
        self.assertEqual(entry["parent"], self.parent_sid)

    def test_opencode_prompt_mentioning_claude_does_not_change_its_backend(self):
        identity = rc.process_identity(
            'opencode run --dir /tmp/task --format json --auto -m model '
            '"You are the IMPLEMENTER and claude is the coordinator"')
        self.assertEqual(identity.get("backend"), "opencode")
        self.assertTrue(identity.get("headless"))

    def test_opencode_exit_code_zero_finishes_the_card(self):
        self.transcript(self.parent_native)
        self.registry(self.parent_pid, self.parent_native, directory=self.task)
        rows = rc.ProcessSnapshot()
        rows[self.parent_pid] = {"ppid": 1, "started": self.started,
                                 "backend": "claude", "headless": False}
        rows[self.child_pid] = {"ppid": 1, "started": self.started,
                                "backend": "opencode", "headless": True}
        with mock.patch.object(rc, "process_snapshot", return_value=rows), \
                mock.patch.object(rc, "process_cwd", return_value=str(self.task)):
            self.bridge.refresh_snapshot(force=True)
        (first,) = self.cards(self.parent_sid)
        sid = next(key for key, value in self.bridge.process_workers.items()
                   if value.get("backend") == "opencode")

        class Finished:
            pid = 999999

            @staticmethod
            def poll():
                return 0

        self.bridge.runtimes[sid] = type("Runtime", (), {"process": Finished()})()
        done = rc.ProcessSnapshot()
        done[self.parent_pid] = rows[self.parent_pid]
        with mock.patch.object(rc, "process_snapshot", return_value=done), \
                mock.patch.object(rc, "process_cwd", return_value=str(self.task)):
            self.bridge.refresh_snapshot(force=True)
        self.bridge.runtimes.pop(sid, None)
        (second,) = self.cards(self.parent_sid)
        self.assertEqual(second["id"], first["id"])
        self.assertEqual(second["status"], "finished")

    def test_opencode_session_of_the_process_is_hidden_from_the_list(self):
        self.transcript(self.parent_native)
        self.registry(self.parent_pid, self.parent_native, directory=self.task)
        sid = "ses_" + uuid.uuid4().hex[:12]
        storage = self.home / ".local/share/opencode/storage/session/p"
        storage.mkdir(parents=True, exist_ok=True)
        (storage / (sid + ".json")).write_text(json.dumps({
            "id": sid, "directory": str(self.task),
            "time": {"created": self.started * 1000, "updated": self.started * 1000}}))
        rows = rc.ProcessSnapshot()
        rows[self.parent_pid] = {"ppid": 1, "started": self.started,
                                 "backend": "claude", "headless": False}
        rows[self.child_pid] = {"ppid": 1, "started": self.started,
                                "backend": "opencode", "headless": True, "nativeId": sid}
        with mock.patch.object(rc, "process_snapshot", return_value=rows), \
                mock.patch.object(rc, "process_cwd", return_value=str(self.task)):
            self.bridge.refresh_snapshot(force=True)
        self.assertIn(self.parent_sid, self.sessions())
        listed, _ = self.bridge.session_page("opencode")
        self.assertNotIn(sid, {row["id"] for row in listed})
        (card,) = self.cards(self.parent_sid)
        self.assertEqual(card["backend"], "opencode")

    def test_process_exit_without_exit_code_stops_the_card_in_place(self):
        self.fixture()
        (first,) = self.cards(self.parent_sid)
        self.scan(child=False)
        (second,) = self.cards(self.parent_sid)
        self.assertEqual(second["id"], first["id"])
        self.assertEqual(second["status"], "stopped")

    def test_repeated_scans_do_not_rerun_find_or_lsof(self):
        task_b = self.work / "proj-s15-04"
        task_b.mkdir()
        rows = rc.ProcessSnapshot()
        rows[self.parent_pid] = {"ppid": 1, "started": self.started,
                                 "backend": "claude", "headless": False}
        registry_pids = {self.parent_pid: self.parent_sid}
        registry_dirs = {self.parent_sid: str(self.task)}
        for index in range(10):
            pid = 43001 + index
            native = str(uuid.uuid4())
            rows[pid] = {"ppid": 1, "started": self.started,
                         "backend": "claude", "headless": True}
            registry_pids[pid] = self.scoped(native)
            registry_dirs[self.scoped(native)] = str(self.task)
        for index in range(10):
            pid = 43101 + index
            native = str(uuid.uuid4())
            rows[pid] = {"ppid": 1, "started": self.started,
                         "backend": "claude", "headless": True}
            registry_pids[pid] = self.scoped(native)  # No directory: needs lsof.
        files = self.bridge.file_accounts[self.bridge.default_account]
        calls = {"find": 0, "cwd": 0}
        original_find = files.find

        def counting_find(sid):
            calls["find"] += 1
            return original_find(sid)

        def counting_cwd(pid):
            calls["cwd"] += 1
            return str(task_b)

        with mock.patch.object(files, "find", side_effect=counting_find), \
                mock.patch.object(rc, "process_cwd", side_effect=counting_cwd):
            self.bridge._refresh_process_workers(rows, registry_pids=registry_pids,
                                                 registry_dirs=registry_dirs)
            first = dict(calls)
            for _ in range(3):
                self.bridge._refresh_process_workers(rows, registry_pids=registry_pids,
                                                     registry_dirs=registry_dirs)
        self.assertEqual(first, {"find": 20, "cwd": 10})
        self.assertEqual(calls, first)

    def test_two_interactive_sessions_keep_the_process_visible(self):
        self.fixture(interactive=2)
        rows = self.sessions()
        for index in range(1, 2):
            self.assertIn(self.scoped(self.registry_native(self.parent_pid + index * 10)), rows)
        self.assertIn(self.child_sid, rows)
        self.assertEqual(self.cards(self.parent_sid), [])

    def registry_native(self, pid):
        path = self.home / ".claude" / "sessions" / (str(pid) + ".json")
        return json.loads(path.read_text())["sessionId"]

    def test_no_interactive_session_keeps_the_process_visible(self):
        self.registry(self.child_pid, self.child_native, directory=self.task)
        self.scan()
        rows = self.sessions()
        self.assertIn(self.child_sid, rows)
        self.assertEqual(self.cards(self.child_sid), [])

    def test_headless_outside_a_task_folder_stays_visible(self):
        outside = self.work / "plain-project"
        outside.mkdir()
        self.transcript(self.parent_native, directory=outside)
        self.registry(self.parent_pid, self.parent_native, directory=outside)
        self.registry(self.child_pid, self.child_native, directory=outside)
        self.scan()
        rows = self.sessions()
        self.assertIn(self.child_sid, rows)
        self.assertEqual(self.cards(self.parent_sid), [])

    def test_interactive_parent_without_directory_keeps_process_visible(self):
        self.transcript(self.parent_native)
        self.registry(self.parent_pid, self.parent_native, directory=self.task)
        other_pid = 42011
        other_native = str(uuid.uuid4())
        path = self.home / ".claude" / "sessions" / (str(other_pid) + ".json")
        path.write_text(json.dumps({
            "pid": other_pid, "procStart": self.started, "sessionId": other_native,
            "status": "idle", "kind": "interactive", "entrypoint": "cli"}))
        self.registry(self.child_pid, self.child_native, directory=self.task)
        rows = self.snapshot()
        rows[other_pid] = {"ppid": 1, "started": self.started,
                           "backend": "claude", "headless": False}
        with mock.patch.object(rc, "process_snapshot", return_value=rows), \
                mock.patch.object(rc, "process_cwd", return_value=str(self.task)):
            self.bridge.refresh_snapshot(force=True)
        result = self.sessions()
        self.assertIn(self.child_sid, result)
        self.assertEqual(self.cards(self.parent_sid), [])

    def test_pinned_process_session_stays_visible(self):
        self.fixture()
        self.bridge.session_links.protect("claude:" + self.child_sid, True, None)
        self.scan()
        rows = self.sessions()
        self.assertIn(self.child_sid, rows)
        self.assertEqual(self.cards(self.parent_sid), [])

    def test_pinned_after_confirmation_drops_the_card_without_a_scan(self):
        self.fixture()
        self.assertEqual(len(self.cards(self.parent_sid)), 1)
        self.bridge.session_links.protect("claude:" + self.child_sid, True, None)
        self.assertEqual(self.cards(self.parent_sid), [])
        self.assertNotIn(self.child_sid, self.bridge.process_workers)

    def test_interactive_session_is_never_a_worker(self):
        self.fixture()
        rows = self.sessions()
        self.assertIn(self.parent_sid, rows)
        self.assertNotIn("worker", rows[self.parent_sid])

    def test_logs_never_contain_the_command_or_full_path(self):
        stream = io.StringIO()
        handler = logging.StreamHandler(stream)
        logging.getLogger().addHandler(handler)
        logging.getLogger().setLevel(logging.DEBUG)
        self.addCleanup(logging.getLogger().removeHandler, handler)
        self.fixture()
        self.cards(self.parent_sid)
        self.assertNotIn("claude -p", stream.getvalue())
        self.assertNotIn(str(self.work), stream.getvalue())


if __name__ == "__main__":
    unittest.main()
