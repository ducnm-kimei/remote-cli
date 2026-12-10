"""146: unreadable one-shot child processes become parent background work."""
import json
import os
import queue
import uuid
from pathlib import Path

from test_bridge import rc
import test_auto_archive as archive_tests


def drain(channel):
    found = []
    while True:
        try:
            found.append(channel.get_nowait())
        except queue.Empty:
            return found


class BackgroundWorkTest(archive_tests.AutoArchiveTest):
    def entry(self, path):
        info = Path(path).stat()
        return (info.st_mtime_ns, str(path), info)

    def account(self):
        return self.bridge.default_account

    def scoped(self, native):
        return native if self.bridge.legacy_projects else self.account() + ":" + native

    def run_signals(self, processes, indexes, registry=None, links=None):
        return self.bridge._process_signals(processes, set(), indexes,
                                            registry or {}, links or {})

    def parent_process(self, pid, native):
        return {"ppid": 1, "started": 100, "backend": "claude", "nativeId": native}

    def child(self, pid, parent, backend, native=None):
        row = {"ppid": parent, "started": 100, "backend": backend, "headless": True}
        if native is not None:
            row["nativeId"] = native
        return row

    def claude_parent(self):
        sid, path = self.transcript(age=0, automated=False)
        return sid, sid.split(":")[-1], path

    def test_claude_child_without_transcript_is_background(self):
        parent, native, path = self.claude_parent()
        phantom = str(uuid.uuid4())
        processes = {500: self.parent_process(500, native),
                     501: self.child(501, 500, "claude")}
        registry = {501: self.scoped(phantom)}
        matches = self.run_signals(processes, {self.account(): [self.entry(path)]}, registry)
        self.assertNotIn(self.scoped(phantom), matches)
        self.assertEqual(self.bridge.background_work[parent]["count"], 1)
        self.assertIn(self.scoped(phantom), self.bridge.background_suppressed)
        self.assertEqual(self.bridge._session(parent)["backgroundWork"]["count"], 1)

    def test_codex_opencode_and_antigravity_children_without_sessions_are_background(self):
        parent, native, path = self.claude_parent()
        indexes = {self.account(): [self.entry(path)]}
        ids = {"codex": str(uuid.uuid4()), "opencode": "ses_" + uuid.uuid4().hex[:12],
               "antigravity": str(uuid.uuid4())}
        processes = {500: self.parent_process(500, native)}
        for offset, backend in enumerate(("codex", "opencode", "antigravity"), start=1):
            processes[500 + offset] = self.child(500 + offset, 500, backend, ids[backend])
        matches = self.run_signals(processes, indexes)
        expected = {"codex": "cdx:" + ids["codex"], "opencode": ids["opencode"],
                    "antigravity": "agy:" + ids["antigravity"]}
        for sid in expected.values():
            self.assertNotIn(sid, matches)
            self.assertIn(sid, self.bridge.background_suppressed)
        self.assertEqual(self.bridge.background_work[parent]["count"], 3)

    def test_each_backend_with_a_readable_session_stays_a_normal_session(self):
        parent, native, path = self.claude_parent()
        claude_sid, claude_path = self.transcript(age=0, automated=False)
        codex_native = str(uuid.uuid4())
        rollout = self.home / ".codex" / "sessions" / "2026"
        rollout.mkdir(parents=True)
        (rollout / ("rollout-x-" + codex_native + ".jsonl")).write_text("{}\n")
        opencode = "ses_" + uuid.uuid4().hex[:12]
        storage = self.home / ".local/share/opencode/storage/session/p"
        storage.mkdir(parents=True)
        (storage / (opencode + ".json")).write_text("{}")
        agy_native = str(uuid.uuid4())
        self.bridge.agy.native = [{"sessionId": agy_native, "cwd": str(self.work)}]
        indexes = {self.account(): [self.entry(path), self.entry(claude_path)]}
        processes = {500: self.parent_process(500, native),
                     501: self.child(501, 500, "claude", claude_sid.split(":")[-1]),
                     502: self.child(502, 500, "codex", codex_native),
                     503: self.child(503, 500, "opencode", opencode),
                     504: self.child(504, 500, "antigravity", agy_native)}
        matches = self.run_signals(processes, indexes)
        for sid in (claude_sid, "cdx:" + codex_native, opencode, "agy:" + agy_native):
            self.assertIn(sid, matches, sid)
        self.assertEqual(self.bridge.background_work, {})

    def test_child_without_a_known_parent_keeps_the_old_listing(self):
        phantom = str(uuid.uuid4())
        processes = {501: {"ppid": 1, "started": 100, "backend": "claude", "headless": True}}
        registry = {501: self.scoped(phantom)}
        matches = self.run_signals(processes, {}, registry)
        self.assertIn(self.scoped(phantom), matches)
        self.assertEqual(self.bridge.background_work, {})

    def test_two_children_count_together(self):
        parent, native, path = self.claude_parent()
        first, second = str(uuid.uuid4()), "ses_" + uuid.uuid4().hex[:12]
        processes = {500: self.parent_process(500, native),
                     501: self.child(501, 500, "claude"),
                     502: self.child(502, 500, "opencode", second)}
        registry = {501: self.scoped(first)}
        self.run_signals(processes, {self.account(): [self.entry(path)]}, registry)
        self.assertEqual(self.bridge.background_work[parent]["count"], 2)

    def test_opencode_task_can_be_the_parent_of_a_claude_run(self):
        parent = "ses_" + uuid.uuid4().hex[:12]
        phantom = str(uuid.uuid4())
        processes = {700: {"ppid": 1, "started": 100, "backend": "opencode", "nativeId": parent},
                     701: self.child(701, 700, "claude")}
        registry = {701: self.scoped(phantom)}
        self.run_signals(processes, {}, registry)
        self.assertEqual(self.bridge.background_work[parent]["count"], 1)
        self.assertIn(self.scoped(phantom), self.bridge.background_suppressed)

    def test_count_change_publishes_parent_updates_and_removes_the_row(self):
        parent, native, path = self.claude_parent()
        phantom = str(uuid.uuid4())
        channel = self.bridge.bus.subscribe()
        self.addCleanup(lambda: self.bridge.bus.unsubscribe(channel))
        processes = {500: self.parent_process(500, native),
                     501: self.child(501, 500, "claude")}
        registry = {501: self.scoped(phantom)}
        self.run_signals(processes, {self.account(): [self.entry(path)]}, registry)
        self.bridge._publish_background()
        started = [event for event in drain(channel)
                   if event and event["type"] == "session.updated" and event["sessionId"] == parent]
        self.assertTrue(started)
        self.assertEqual(started[-1]["data"]["backgroundWork"]["count"], 1)
        self.run_signals({500: self.parent_process(500, native)},
                         {self.account(): [self.entry(path)]})
        self.bridge._publish_background()
        stopped = [event for event in drain(channel)
                   if event and event["type"] == "session.updated" and event["sessionId"] == parent]
        self.assertTrue(stopped)
        self.assertEqual(stopped[-1]["data"]["backgroundWork"]["count"], 0)
        self.assertEqual(self.bridge.background_work, {})

    def test_full_scan_hides_registry_phantom_and_still_protects_parent(self):
        parent, native, path = self.claude_parent()
        phantom = str(uuid.uuid4())
        sessions = self.config / "sessions"
        sessions.mkdir(exist_ok=True)
        (sessions / "501.json").write_text(json.dumps({
            "pid": 501, "sessionId": phantom, "procStart": 100, "status": "busy",
            "kind": "sdk-cli", "cwd": str(self.work), "entrypoint": "sdk-cli"}))
        self.ps = {500: self.parent_process(500, native),
                   501: self.child(501, 500, "claude")}
        self.scan()
        rows = {row["id"]: row for row in self.bridge.sessions(archived=None)}
        self.assertNotIn(self.scoped(phantom), rows)
        self.assertEqual(rows[parent]["backgroundWork"]["count"], 1)
        plain = {"id": parent, "state": "idle", "status": "idle"}
        with self.bridge.lock:
            saved = self.bridge.process_live.pop(parent, None)
        try:
            self.assertTrue(self.bridge.own_archive_protected(plain))
        finally:
            if saved is not None:
                self.bridge.process_live[parent] = saved
        self.ps = {500: self.parent_process(500, native)}
        self.scan()
        rows = {row["id"]: row for row in self.bridge.sessions(archived=None)}
        self.assertEqual(rows[parent]["backgroundWork"]["count"], 0)
        with self.bridge.lock:
            saved = self.bridge.process_live.pop(parent, None)
        try:
            self.assertFalse(self.bridge.own_archive_protected(plain))
        finally:
            if saved is not None:
                self.bridge.process_live[parent] = saved
