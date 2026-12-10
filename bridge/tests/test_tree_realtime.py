"""147: realtime tree edges, no false nulls, leaders are always roots."""
import json
import os
from pathlib import Path
import queue
import tempfile
import time
import unittest
import uuid

from test_bridge import rc


def wait_for(predicate, timeout=5):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError("timed out")


class TreeRealtimeTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="tree-rt-")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.projects = self.home / ".claude" / "projects"
        self.projects.mkdir(parents=True)
        (self.home / ".local/share/opencode/storage/session/p").mkdir(parents=True)
        self.bridge = rc.Bridge("pw", state=self.work / "state",
                                binary=False, agy_binary=False, home=self.home,
                                heartbeat_seconds=0.05)
        self.channel = self.bridge.bus.subscribe()
        wait_for(lambda: self.bridge.live_watcher.state and
                 all(entry.get("primed") for entry in self.bridge.live_watcher.state.values()))
        self.leader_dir = self.work / "proj-s10"
        self.task_dir = self.work / "proj-s10-01"
        self.plain_dir = self.work / "plain"
        for directory in (self.leader_dir, self.task_dir, self.plain_dir):
            directory.mkdir()
        self.epoch = time.time() - 60

    def tearDown(self):
        self.bridge.bus.unsubscribe(self.channel)
        self.bridge.close()
        self.temp.cleanup()

    def scoped(self, native):
        if self.bridge.legacy_projects:
            return native
        return self.bridge.default_account + ":" + native

    def transcript(self, native, directory, derived=None):
        path = self.projects / "p-project" / (native + ".jsonl")
        path.parent.mkdir(exist_ok=True)
        lines = []
        if derived is not None:
            lines.append(json.dumps({"type": "derived-from", "sessionId": native, "v": 1,
                                     "sessions": derived}))
        lines.append(json.dumps({"type": "user", "cwd": str(directory),
                                 "entrypoint": "sdk-cli", "message": {"content": "hi"}}))
        lines.append(json.dumps({"type": "result"}))
        path.write_text("\n".join(lines) + "\n")
        os.utime(path, (self.epoch, self.epoch))
        return path

    def wait_event(self, predicate, timeout=4):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                item = self.channel.get(timeout=0.1)
            except queue.Empty:
                continue
            if predicate(item):
                return item
        raise AssertionError("timed out waiting for event")

    @staticmethod
    def created(session):
        return lambda item: item["type"] == "session.created" and item["sessionId"].endswith(session)

    def page(self):
        rows, _ = self.bridge.session_page("claude")
        return {row["id"]: row for row in rows}

    def test_realtime_child_gets_parent_in_event_and_list_without_rescan(self):
        leader, child = str(uuid.uuid4()), str(uuid.uuid4())
        self.transcript(leader, self.leader_dir)
        self.wait_event(self.created(leader))
        # A real scan makes files.index non-None, so the list below can only see
        # the new child through the watcher's incremental update.
        self.bridge.refresh_snapshot(force=True)
        self.transcript(child, self.task_dir, [
            {"via": "launch", "id": leader, "type": "claude_code_session", "started": child}])
        started = time.monotonic()
        event = self.wait_event(self.created(child), timeout=3)
        self.assertLess(time.monotonic() - started, 3)
        self.assertEqual(event["data"]["treeParentId"], self.scoped(leader))
        self.assertEqual(self.page()[self.scoped(child)]["treeParentId"], self.scoped(leader))

    def test_session_immediately_after_file_appears_resolves_parent(self):
        leader, child = str(uuid.uuid4()), str(uuid.uuid4())
        self.transcript(leader, self.leader_dir)
        self.transcript(child, self.task_dir, [
            {"via": "launch", "id": leader, "type": "claude_code_session", "started": child}])
        value = self.bridge.session(self.scoped(child))
        self.assertIn("treeParentId", value)
        self.assertEqual(value["treeParentId"], self.scoped(leader))

    def test_leader_with_opener_is_root_everywhere_and_tasks_stay_children(self):
        opener, leader, task = (str(uuid.uuid4()) for _ in range(3))
        self.transcript(opener, self.plain_dir)
        self.transcript(leader, self.leader_dir, [
            {"via": "launch", "id": opener, "type": "claude_code_session", "started": leader}])
        event = self.wait_event(lambda item: item["type"] == "session.created"
                                and item["sessionId"].endswith(leader))
        self.assertIn("treeParentId", event["data"])
        self.assertIsNone(event["data"]["treeParentId"])
        self.transcript(task, self.task_dir, [
            {"via": "launch", "id": leader, "type": "claude_code_session", "started": task}])
        task_event = self.wait_event(self.created(task))
        self.assertEqual(task_event["data"]["treeParentId"], self.scoped(leader))
        self.bridge.refresh_snapshot(force=True)
        rows = self.page()
        self.assertIn("treeParentId", rows[self.scoped(leader)])
        self.assertIsNone(rows[self.scoped(leader)]["treeParentId"])
        self.assertIsNone(self.bridge.session(self.scoped(leader))["treeParentId"])
        self.assertEqual(rows[self.scoped(task)]["treeParentId"], self.scoped(leader))

    def test_leader_continuation_is_root(self):
        opener, leader, cont = (str(uuid.uuid4()) for _ in range(3))
        self.transcript(opener, self.plain_dir)
        self.transcript(leader, self.leader_dir, [
            {"via": "launch", "id": opener, "type": "claude_code_session", "started": leader}])
        self.wait_event(self.created(leader))
        self.transcript(cont, self.plain_dir, [
            {"via": "fork", "id": leader, "type": "claude_code_session"}])
        event = self.wait_event(self.created(cont))
        self.assertIsNone(event["data"].get("treeParentId"))
        self.bridge.refresh_snapshot(force=True)
        self.assertIsNone(self.page()[self.scoped(cont)]["treeParentId"])
        self.assertIsNone(self.bridge.session(self.scoped(cont))["treeParentId"])

    def test_unresolved_opener_omits_key_instead_of_false_null(self):
        child = str(uuid.uuid4())
        missing = str(uuid.uuid4())
        self.transcript(child, self.task_dir, [
            {"via": "launch", "id": missing, "type": "claude_code_session", "started": child}])
        value = self.bridge.session(self.scoped(child))
        self.assertNotIn("treeParentId", value)

    def test_true_root_stays_null(self):
        root = str(uuid.uuid4())
        self.transcript(root, self.plain_dir)
        value = self.bridge.session(self.scoped(root))
        self.assertIn("treeParentId", value)
        self.assertIsNone(value["treeParentId"])
        self.bridge.refresh_snapshot(force=True)
        self.assertIsNone(self.page()[self.scoped(root)]["treeParentId"])


if __name__ == "__main__":
    unittest.main()
