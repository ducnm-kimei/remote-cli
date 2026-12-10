"""147 addition C: measured list/session/realtime budgets on 700 sessions."""
import json
import os
from pathlib import Path
import queue
import statistics
import tempfile
import time
import unittest
import uuid
from unittest import mock

from test_bridge import ROOT, rc


class TreeSpeedTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="speed-", dir=ROOT / "bridge")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.projects = self.home / ".claude" / "projects" / "p-project"
        self.projects.mkdir(parents=True)
        (self.home / ".local/share/opencode/storage/session/p").mkdir(parents=True)
        self.leader_dir = self.work / "wcrm-cook2-S15"
        self.leader_dir.mkdir()
        self.leader = str(uuid.uuid4())
        self.epoch = time.time() - 30
        self.write(self.leader, self.leader_dir)
        self.tasks = []
        for index in range(699):
            native = str(uuid.uuid4())
            directory = self.work / ("wcrm-cook2-S15-%02d" % (index % 90 + 1))
            directory.mkdir(exist_ok=True)
            self.write(native, directory)
            self.tasks.append(native)
        patch = mock.patch.object(rc, "process_snapshot", return_value={})
        patch.start()
        self.addCleanup(self.temp.cleanup)
        self.addCleanup(patch.stop)
        self.bridge = rc.Bridge("pw", state=self.work / "state", home=self.home,
                                binary=False, agy_binary=False, heartbeat_seconds=0.05)
        self.addCleanup(self.bridge.close)
        self.bridge.live_watcher.interval = 0.2
        self.channel = self.bridge.bus.subscribe()
        self.addCleanup(self.bridge.bus.unsubscribe, self.channel)
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if self.bridge.live_watcher.state and all(
                    entry.get("primed") for entry in self.bridge.live_watcher.state.values()):
                break
            time.sleep(0.05)
        self.aid = self.bridge.default_account

    def write(self, native, directory, derived=None, recent=False):
        path = self.projects / (native + ".jsonl")
        lines = []
        if derived is not None:
            lines.append(json.dumps({"type": "derived-from", "sessionId": native, "v": 1,
                                     "sessions": derived}))
        lines.append(json.dumps({"type": "user", "cwd": str(directory), "entrypoint": "cli",
                                 "message": {"content": "hi"}}))
        lines.append(json.dumps({"type": "result"}))
        path.write_text("\n".join(lines) + "\n")
        moment = time.time() if recent else self.epoch
        os.utime(path, (moment, moment))

    def scoped(self, native):
        return self.aid + ":" + native

    def measure(self, action, runs):
        values = []
        for _ in range(runs):
            started = time.perf_counter()
            action()
            values.append(time.perf_counter() - started)
        return statistics.median(values), values

    def test_budgets_and_realtime_without_full_rescan(self):
        cold, _ = self.measure(lambda: self.bridge.session_page("claude", limit=700), 1)
        warm, warm_runs = self.measure(lambda: self.bridge.session_page("claude", limit=700), 5)
        sid = self.scoped(self.tasks[300])
        single, single_runs = self.measure(
            lambda: self.bridge.session(sid, check_recovery=False), 5)
        print("tree-speed cold=%.3fs warm=%.3fs median=%.3fs session=%.3fs median=%.3fs"
              % (cold, warm, warm, single, single))

        original = self.bridge.refresh_snapshot
        rescans = []

        def counted(*args, **kwargs):
            rescans.append(1)
            return original(*args, **kwargs)

        self.bridge.refresh_snapshot = counted
        child = str(uuid.uuid4())
        task_dir = self.work / "wcrm-cook2-S15-01"
        started = time.perf_counter()
        try:
            self.write(child, task_dir, [
                {"via": "launch", "id": self.leader, "type": "claude_code_session",
                 "started": child}], recent=True)
            deadline = time.monotonic() + 2
            event = None
            while time.monotonic() < deadline:
                try:
                    item = self.channel.get(timeout=0.1)
                except queue.Empty:
                    continue
                if (item["type"] == "session.created" and
                        item["sessionId"] == self.scoped(child)):
                    event = item
                    break
            self.assertIsNotNone(event)
            self.assertEqual(event["data"]["treeParentId"], self.scoped(self.leader))
            event_elapsed = time.perf_counter() - started
        finally:
            self.bridge.refresh_snapshot = original
        rows, _ = self.bridge.session_page("claude", limit=700)
        total = time.perf_counter() - started
        self.assertIn(self.scoped(child), {row["id"] for row in rows})
        print("tree-speed realtime event=%.3fs total=%.3fs rescans=%d"
              % (event_elapsed, total, len(rescans)))
        self.assertFalse(rescans)
        self.assertLessEqual(cold, 2.0, cold)
        self.assertLessEqual(warm, 1.0, warm_runs)
        self.assertLessEqual(single, 0.5, single_runs)
        self.assertLessEqual(total, 2.0, total)


if __name__ == "__main__":
    unittest.main()
