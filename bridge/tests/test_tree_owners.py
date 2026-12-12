"""147 additions: leader owners, nested tasks/phases, sprint-owner rule."""
import json
import os
from pathlib import Path
import queue
import tempfile
import time
import unittest
import uuid

from test_bridge import rc


def wait_for(predicate, timeout=6):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        value = predicate()
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError("timed out")


class TreeOwnersTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="tree-owners-")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        for name in (".claude", ".claude-other"):
            (self.home / name / "projects").mkdir(parents=True)
        (self.home / ".local/share/opencode/storage/session/p").mkdir(parents=True)
        self.bridge = rc.Bridge(
            "pw", state=self.work / "state", home=self.home,
            alias_output="alias other='CLAUDE_CONFIG_DIR=$HOME/.claude-other claude'",
            binary=False, agy_binary=False, heartbeat_seconds=0.05)
        self.channel = self.bridge.bus.subscribe()
        wait_for(lambda: self.bridge.live_watcher.state and
                 all(entry.get("primed") for entry in self.bridge.live_watcher.state.values()))
        self.addCleanup(self.temp.cleanup)
        self.addCleanup(self.bridge.close)
        self.addCleanup(self.bridge.bus.unsubscribe, self.channel)
        self.aid = self.bridge.default_account
        self.other = next(aid for aid in self.bridge.accounts if aid != self.aid)
        self.epoch = time.time() - 60

    def transcript(self, native, directory, derived=None, entrypoint="sdk-cli", aid=None):
        root = self.bridge.file_accounts[aid or self.aid].projects
        path = Path(root) / "p-project" / (native + ".jsonl")
        path.parent.mkdir(parents=True, exist_ok=True)
        lines = []
        if derived is not None:
            lines.append(json.dumps({"type": "derived-from", "sessionId": native, "v": 1,
                                     "sessions": derived}))
        lines.append(json.dumps({"type": "user", "cwd": str(directory), "entrypoint": entrypoint,
                                 "message": {"content": "hi"}}))
        lines.append(json.dumps({"type": "result"}))
        path.write_text("\n".join(lines) + "\n")
        os.utime(path, (self.epoch, self.epoch))
        return path

    def scoped(self, native, aid=None):
        return (aid or self.aid) + ":" + native

    def wait_event(self, predicate, timeout=6):
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            try:
                item = self.channel.get(timeout=0.1)
            except queue.Empty:
                continue
            if predicate(item):
                return item
        raise AssertionError("timed out waiting for event")

    def created(self, native, aid=None):
        scoped = self.scoped(native, aid)
        return lambda item: item["type"] == "session.created" and item["sessionId"] == scoped

    def updated(self, native, aid=None):
        scoped = self.scoped(native, aid)
        return lambda item: item["type"] == "session.updated" and item["sessionId"] == scoped

    def page(self):
        self.bridge.refresh_snapshot(force=True)
        rows, _ = self.bridge.session_page("claude")
        return {row["id"]: row for row in rows}

    def test_detached_opencode_sprint_uses_only_designated_project_leader_for_display(self):
        root = str(self.work)
        rows = [
            {"backend": "opencode", "id": "ses_active", "directory": root + "/spamkt-cook2-s15-22",
             "title": "S15-22"},
            {"backend": "opencode", "id": "ses_leader", "directory": root + "/spamkt-cook2-s15",
             "title": "S15"},
            {"backend": "opencode", "id": "ses_scratch", "directory": root + "/spamkt-cook2-s15",
             "title": "Scratch"},
            {"backend": "claude", "id": "other-leader", "directory": root + "/wcrm-cook2-S15",
             "title": "S15"},
        ]
        result = self.bridge.display_session_parents({"sessions": rows})
        self.assertEqual(result["parents"], [
            {"child": {"backend": "opencode", "id": "ses_active"},
             "parent": {"backend": "opencode", "id": "ses_leader"}},
        ])
        self.assertIsNone(self.bridge.session_links.parent("opencode:ses_active"))
        self.bridge.process_live["ses_active"] = dict(rows[0], status="active")
        self.assertEqual(self.bridge.relation_hold_detail(rows[1]), ("sprint", "child_running"))
        self.assertNotEqual(self.bridge.relation_hold_detail(rows[3]), ("sprint", "child_running"))
        rows[2]["title"] = "S15"
        self.assertEqual(self.bridge.display_session_parents({"sessions": rows})["parents"], [])

    def test_display_graph_and_wire_format_accept_each_backend_pair(self):
        backends = ("opencode", "claude", "codex", "antigravity")
        ids = {"opencode": "ses_opencode", "claude": self.scoped(str(uuid.uuid4())),
               "codex": str(uuid.uuid4()), "antigravity": "agy:fixture"}
        for child_backend in backends:
            for parent_backend in backends:
                with self.subTest(child=child_backend, parent=parent_backend):
                    child = ids[child_backend] + "-" + parent_backend
                    opener = ids[parent_backend]
                    self.bridge.session_links.add_many([(parent_backend + ":" + opener,
                                                             child_backend + ":" + child)])
                    rows = [{"backend": child_backend, "id": child, "directory": str(self.work)}]
                    result = self.bridge.display_session_parents({"sessions": rows})
                    self.assertEqual(result["parents"], [
                        {"child": {"backend": child_backend, "id": child},
                         "parent": {"backend": parent_backend, "id": opener}},
                    ])
                    values = {"id": child, "backend": child_backend, "directory": str(self.work)}
                    self.bridge.describe_session_tree(values)
                    expected = (("cdx:" if child_backend == "codex" else "") + opener
                                if child_backend == parent_backend else parent_backend + ":" + opener)
                    self.assertEqual(values["treeParentId"], expected)

    def test_leader_openers_never_become_display_parent(self):
        other_project = self.work / "other-proj"
        other_project.mkdir()
        cases = [
            ("cli-root", self.work, "cli", self.aid, None),
            ("task", other_project / "other-proj-S01-01", "sdk-cli", self.aid, None),
            ("other-leader", other_project / "other-proj-S01", "sdk-cli", self.aid, None),
            ("other-account", other_project / "other-acct-S02", "cli", self.other, None),
        ]
        for label, opener_dir, entrypoint, opener_account, _ in cases:
            for via in ("launch", "subprocess"):
                with self.subTest(label=label, via=via):
                    leader = str(uuid.uuid4())
                    opener = str(uuid.uuid4())
                    leader_dir = self.work / "proj-a-S15"
                    leader_dir.mkdir(exist_ok=True)
                    opener_dir.mkdir(parents=True, exist_ok=True)
                    self.transcript(opener, opener_dir, entrypoint=entrypoint, aid=opener_account)
                    # Drop earlier events for unrelated sessions.
                    while not self.channel.empty():
                        self.channel.get_nowait()
                    self.transcript(leader, leader_dir, [
                        {"via": via, "id": opener, "type": "claude_code_session",
                         "started": leader}])
                    event = self.wait_event(self.created(leader))
                    self.assertIn("treeParentId", event["data"])
                    self.assertIsNone(event["data"]["treeParentId"])
                    self.assertIsNone(self.bridge.session(self.scoped(leader))["treeParentId"])
                    rows = self.page()
                    self.assertIsNone(rows[self.scoped(leader)]["treeParentId"])
                    self.assertNotEqual(rows[self.scoped(opener, opener_account)]["treeParentId"],
                                        self.scoped(leader))

    def test_leader_fork_continuation_is_also_root(self):
        leader = str(uuid.uuid4())
        continuation = str(uuid.uuid4())
        leader_dir = self.work / "proj-a-S15"
        leader_dir.mkdir()
        self.transcript(leader, leader_dir)
        self.wait_event(self.created(leader))
        self.transcript(continuation, leader_dir, [
            {"via": "fork", "id": leader, "type": "claude_code_session"}])
        event = self.wait_event(self.created(continuation))
        self.assertIn("treeParentId", event["data"])
        self.assertIsNone(event["data"]["treeParentId"])
        self.assertIsNone(self.bridge.session(self.scoped(continuation))["treeParentId"])
        self.assertIsNone(self.page()[self.scoped(continuation)]["treeParentId"])

    def test_tasks_and_phases_use_newest_leader_generation(self):
        base = self.work / "wcrm-cook2-S15"
        base.mkdir()
        task_dir = self.work / "wcrm-cook2-S15-01"
        task_dir.mkdir()
        old_leader, new_leader = str(uuid.uuid4()), str(uuid.uuid4())
        task_old, task_new, phase = (str(uuid.uuid4()) for _ in range(3))
        self.transcript(old_leader, base)
        self.wait_event(self.created(old_leader))
        self.transcript(new_leader, base, [
            {"via": "fork", "id": old_leader, "type": "claude_code_session"}])
        self.wait_event(self.created(new_leader))
        self.transcript(task_old, task_dir, [
            {"via": "launch", "id": old_leader, "type": "claude_code_session",
             "started": task_old}])
        self.transcript(task_new, task_dir, [
            {"via": "launch", "id": new_leader, "type": "claude_code_session",
             "started": task_new}])
        self.transcript(phase, task_dir, [
            {"via": "subprocess", "id": task_old, "type": "claude_code_session",
             "started": phase}])
        newest = self.scoped(new_leader)
        wanted = {task_old, task_new, phase}
        seen = {}
        deadline = time.monotonic() + 8
        while len(seen) < len(wanted) and time.monotonic() < deadline:
            try:
                item = self.channel.get(timeout=0.1)
            except queue.Empty:
                continue
            if item["type"] == "session.created" and item["sessionId"].split(":")[-1] in wanted:
                seen[item["sessionId"].split(":")[-1]] = item["data"]
        self.assertEqual(set(seen), wanted)
        for native in (task_old, task_new):
            self.assertEqual(seen[native]["treeParentId"], newest)
        self.assertEqual(seen[phase]["treeParentId"], self.scoped(task_old))
        rows = self.page()
        self.assertEqual(rows[self.scoped(task_old)]["treeParentId"], newest)
        self.assertEqual(rows[self.scoped(task_new)]["treeParentId"], newest)
        # 157: a headless phase in its task's workspace is a progress card of the
        # task, no longer a list row; its opener edge is unchanged.
        self.assertNotIn(self.scoped(phase), rows)
        self.assertEqual(self.bridge.session(self.scoped(phase))["treeParentId"], self.scoped(task_old))
        self.assertEqual(self.bridge.session(self.scoped(task_old))["treeParentId"], newest)
        self.assertEqual(self.bridge.session(self.scoped(phase))["treeParentId"],
                         self.scoped(task_old))

    def test_multiple_leader_nodes_pick_most_recent_activity(self):
        base = self.work / "wcrm-cook2-S16"
        task_dir = self.work / "wcrm-cook2-S16-01"
        base.mkdir()
        task_dir.mkdir()
        older_leader, newer_leader, task = (str(uuid.uuid4()) for _ in range(3))
        self.transcript(older_leader, base)
        self.wait_event(self.created(older_leader))
        self.transcript(newer_leader, base)
        os.utime(self.bridge.file_accounts[self.aid].projects / "p-project" /
                 (newer_leader + ".jsonl"), None)
        self.wait_event(self.created(newer_leader))
        self.transcript(task, task_dir, [
            {"via": "launch", "id": older_leader, "type": "claude_code_session",
             "started": task}])
        event = self.wait_event(self.created(task))
        self.assertEqual(event["data"]["treeParentId"], self.scoped(newer_leader))
        rows = self.page()
        self.assertEqual(rows[self.scoped(task)]["treeParentId"], self.scoped(newer_leader))
        self.assertEqual(self.bridge.session(self.scoped(task))["treeParentId"],
                         self.scoped(newer_leader))

    def test_same_sprint_code_in_other_project_is_not_parent(self):
        coordinator, leader_a, leader_b, task = (str(uuid.uuid4()) for _ in range(4))
        coordinator_dir = self.work / "workshopman-crm"
        leader_a_dir = self.work / "spamkt-cook2-s11"
        leader_b_dir = self.work / "wcrm-cook2-S11"
        task_dir = self.work / "spamkt-cook2-s11-07"
        for directory in (coordinator_dir, leader_a_dir, leader_b_dir, task_dir):
            directory.mkdir()
        self.transcript(coordinator, coordinator_dir, entrypoint="cli")
        self.wait_event(self.created(coordinator))
        self.transcript(leader_a, leader_a_dir)
        self.wait_event(self.created(leader_a))
        self.transcript(leader_b, leader_b_dir)
        os.utime(self.bridge.file_accounts[self.aid].projects / "p-project" /
                 (leader_b + ".jsonl"), None)
        self.wait_event(self.created(leader_b))
        self.transcript(task, task_dir, [
            {"via": "launch", "id": coordinator, "type": "claude_code_session",
             "started": task}])
        event = self.wait_event(self.created(task))
        self.assertEqual(event["data"]["treeParentId"], self.scoped(leader_a))
        rows = self.page()
        self.assertEqual(rows[self.scoped(task)]["treeParentId"], self.scoped(leader_a))
        self.assertEqual(self.bridge.session(self.scoped(task))["treeParentId"],
                         self.scoped(leader_a))
        self.assertNotEqual(rows[self.scoped(task)]["treeParentId"], self.scoped(leader_b))

    def test_no_leader_in_the_task_project_keeps_the_opener(self):
        coordinator, leader_b, task = (str(uuid.uuid4()) for _ in range(3))
        coordinator_dir = self.work / "workshopman-crm"
        leader_b_dir = self.work / "wcrm-cook2-S11"
        task_dir = self.work / "spamkt-cook2-s11-07"
        for directory in (coordinator_dir, leader_b_dir, task_dir):
            directory.mkdir()
        self.transcript(coordinator, coordinator_dir, entrypoint="cli")
        self.wait_event(self.created(coordinator))
        self.transcript(leader_b, leader_b_dir)
        self.wait_event(self.created(leader_b))
        self.transcript(task, task_dir, [
            {"via": "launch", "id": coordinator, "type": "claude_code_session",
             "started": task}])
        event = self.wait_event(self.created(task))
        self.assertEqual(event["data"]["treeParentId"], self.scoped(coordinator))
        rows = self.page()
        self.assertEqual(rows[self.scoped(task)]["treeParentId"], self.scoped(coordinator))
        self.assertEqual(self.bridge.session(self.scoped(task))["treeParentId"],
                         self.scoped(coordinator))
        self.assertNotEqual(rows[self.scoped(task)]["treeParentId"], self.scoped(leader_b))

    def test_sprint_code_boundary_does_not_match_a_longer_code(self):
        coordinator, leader, task = (str(uuid.uuid4()) for _ in range(3))
        coordinator_dir = self.work / "workshopman-crm"
        leader_dir = self.work / "proj-S1"
        task_dir = self.work / "proj-S15-11"
        for directory in (coordinator_dir, leader_dir, task_dir):
            directory.mkdir()
        self.transcript(coordinator, coordinator_dir, entrypoint="cli")
        self.wait_event(self.created(coordinator))
        self.transcript(leader, leader_dir)
        self.wait_event(self.created(leader))
        self.transcript(task, task_dir, [
            {"via": "launch", "id": coordinator, "type": "claude_code_session",
             "started": task}])
        event = self.wait_event(self.created(task))
        self.assertEqual(event["data"]["treeParentId"], self.scoped(coordinator))
        self.assertNotEqual(event["data"]["treeParentId"], self.scoped(leader))

    def test_sprint_code_case_insensitive_within_same_project(self):
        coordinator, leader, task = (str(uuid.uuid4()) for _ in range(3))
        coordinator_dir = self.work / "workshopman-crm"
        leader_dir = self.work / "Proj-s11"
        task_dir = self.work / "Proj-S11-07"
        for directory in (coordinator_dir, leader_dir, task_dir):
            directory.mkdir()
        self.transcript(coordinator, coordinator_dir, entrypoint="cli")
        self.wait_event(self.created(coordinator))
        self.transcript(leader, leader_dir)
        self.wait_event(self.created(leader))
        self.transcript(task, task_dir, [
            {"via": "launch", "id": coordinator, "type": "claude_code_session",
             "started": task}])
        event = self.wait_event(self.created(task))
        self.assertEqual(event["data"]["treeParentId"], self.scoped(leader))
        rows = self.page()
        self.assertEqual(rows[self.scoped(task)]["treeParentId"], self.scoped(leader))
        self.assertEqual(self.bridge.session(self.scoped(task))["treeParentId"],
                         self.scoped(leader))

    def test_leader_content_writes_do_not_republish_tasks(self):
        self.bridge.live_watcher.interval = 0.2
        leader_dir = self.work / "wcrm-cook2-S15"
        leader_dir.mkdir()
        leader = str(uuid.uuid4())
        tasks = [str(uuid.uuid4()) for _ in range(3)]
        self.transcript(leader, leader_dir)
        self.wait_event(self.created(leader))
        for index, task in enumerate(tasks):
            task_dir = self.work / ("wcrm-cook2-S15-%02d" % (index + 1))
            task_dir.mkdir()
            self.transcript(task, task_dir, [
                {"via": "launch", "id": leader, "type": "claude_code_session",
                 "started": task}])
            self.wait_event(self.created(task))
        while True:
            try:
                self.channel.get_nowait()
            except queue.Empty:
                break
        task_ids = {self.scoped(task) for task in tasks}
        task_calls = []
        original = self.bridge.session

        def counted(sid, *args, **kwargs):
            if sid in task_ids:
                task_calls.append(sid)
            return original(sid, *args, **kwargs)

        self.bridge.session = counted
        leader_path = (self.bridge.file_accounts[self.aid].projects / "p-project" /
                       (leader + ".jsonl"))
        try:
            for index in range(3):
                with leader_path.open("a") as stream:
                    stream.write(json.dumps({"type": "custom-title",
                                             "customTitle": "append-%d" % index}) + "\n")
                self.wait_event(self.updated(leader), timeout=6)
        finally:
            self.bridge.session = original
        leaked = []
        while True:
            try:
                item = self.channel.get_nowait()
            except queue.Empty:
                break
            if item["type"] == "session.updated" and item["sessionId"] in task_ids:
                leaked.append(item)
        self.assertFalse(leaked)
        self.assertFalse(task_calls)

        newer = str(uuid.uuid4())
        self.transcript(newer, leader_dir, [
            {"via": "fork", "id": leader, "type": "claude_code_session"}])
        self.wait_event(self.created(newer))
        seen = {task: 0 for task in tasks}
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline and any(count == 0 for count in seen.values()):
            try:
                item = self.channel.get(timeout=0.1)
            except queue.Empty:
                continue
            native = item["sessionId"].split(":")[-1]
            if item["type"] == "session.updated" and native in seen:
                seen[native] += 1
                self.assertEqual(item["data"]["treeParentId"], self.scoped(newer))
        self.assertEqual(set(seen.values()), {1})
        extra_deadline = time.monotonic() + 0.8
        while time.monotonic() < extra_deadline:
            try:
                item = self.channel.get(timeout=0.1)
            except queue.Empty:
                continue
            native = item["sessionId"].split(":")[-1]
            if item["type"] == "session.updated" and native in seen:
                seen[native] += 1
        self.assertEqual(set(seen.values()), {1})

    def test_child_before_parent_resolves_and_republishes(self):
        child = str(uuid.uuid4())
        parent = str(uuid.uuid4())
        child_dir = self.work / "plain-child"
        parent_dir = self.work / "plain-parent"
        child_dir.mkdir()
        parent_dir.mkdir()
        self.transcript(child, child_dir, [
            {"via": "launch", "id": parent, "type": "claude_code_session", "started": child}])
        first = self.wait_event(self.created(child))
        self.assertNotIn("treeParentId", first["data"])
        self.transcript(parent, parent_dir)
        updated = self.wait_event(self.updated(child), timeout=8)
        self.assertEqual(updated["data"]["treeParentId"], self.scoped(parent))
        self.assertEqual(self.page()[self.scoped(child)]["treeParentId"], self.scoped(parent))
        self.assertEqual(self.bridge.session(self.scoped(child))["treeParentId"],
                         self.scoped(parent))

    def sprint_fixture(self, task_first):
        base = self.work / "wcrm-cook2-S15"
        coordinator_dir = self.work / "workshopman-crm"
        base.mkdir(exist_ok=True)
        coordinator_dir.mkdir(exist_ok=True)
        coordinator, old_leader, new_leader = (str(uuid.uuid4()) for _ in range(3))
        tasks = [str(uuid.uuid4()) for _ in range(5)]
        numbers = [1, 2, 10, 11, 13]
        task_dirs = {}
        for index, task in enumerate(tasks):
            task_dir = self.work / ("wcrm-cook2-S15-%02d" % numbers[index])
            task_dir.mkdir(exist_ok=True)
            task_dirs[task] = task_dir
        self.transcript(coordinator, coordinator_dir, entrypoint="cli")
        if task_first:
            self.wait_event(self.created(coordinator))
            for index, task in enumerate(tasks):
                opener = old_leader if index < 3 else coordinator
                self.transcript(task, task_dirs[task], [
                    {"via": "launch", "id": opener, "type": "claude_code_session",
                     "started": task}])
                self.wait_event(self.created(task))
            self.transcript(old_leader, base)
            self.wait_event(self.created(old_leader))
            self.transcript(new_leader, base, [
                {"via": "fork", "id": old_leader, "type": "claude_code_session"}])
            self.wait_event(self.created(new_leader))
            newest_id = self.scoped(new_leader)
            pending = set(tasks)
            deadline = time.monotonic() + 10
            while pending and time.monotonic() < deadline:
                try:
                    item = self.channel.get(timeout=0.1)
                except queue.Empty:
                    continue
                if item["type"] != "session.updated":
                    continue
                native = item["sessionId"].split(":")[-1]
                if native in pending and item["data"].get("treeParentId") == newest_id:
                    pending.discard(native)
            self.assertFalse(pending, "tasks not rehomed: %s" % sorted(pending))
        else:
            self.transcript(old_leader, base)
            self.wait_event(self.created(old_leader))
            self.transcript(new_leader, base, [
                {"via": "fork", "id": old_leader, "type": "claude_code_session"}])
            self.wait_event(self.created(new_leader))
            newest_id = self.scoped(new_leader)
            for index, task in enumerate(tasks):
                opener = old_leader if index < 3 else coordinator
                self.transcript(task, task_dirs[task], [
                    {"via": "launch", "id": opener, "type": "claude_code_session",
                     "started": task}])
                event = self.wait_event(self.created(task))
                self.assertEqual(event["data"]["treeParentId"], newest_id)
        return coordinator, old_leader, new_leader, tasks

    def test_sprint_owner_ignores_launching_process_in_list_session_and_events(self):
        coordinator, _, newest, tasks = self.sprint_fixture(task_first=False)
        newest_id = self.scoped(newest)
        rows = self.page()
        for task in tasks:
            self.assertEqual(rows[self.scoped(task)]["treeParentId"], newest_id)
            self.assertEqual(self.bridge.session(self.scoped(task))["treeParentId"], newest_id)
        self.assertIsNone(rows[self.scoped(coordinator)]["treeParentId"])
        self.assertFalse(any(row["treeParentId"] == self.scoped(coordinator)
                             for row in rows.values()))

    def test_late_leader_republishes_sprint_tasks(self):
        coordinator, _, newest, tasks = self.sprint_fixture(task_first=True)
        newest_id = self.scoped(newest)
        rows = self.page()
        for task in tasks:
            self.assertEqual(rows[self.scoped(task)]["treeParentId"], newest_id)
        self.assertIsNone(rows[self.scoped(coordinator)]["treeParentId"])
        self.assertFalse(any(row["treeParentId"] == self.scoped(coordinator)
                             for row in rows.values()))


if __name__ == "__main__":
    unittest.main()
