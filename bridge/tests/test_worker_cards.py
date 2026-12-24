"""157: coding workers appear as progress cards in the parent's messages, not as sessions."""
import io
import json
import logging
import os
from pathlib import Path
import queue
import tempfile
import threading
import time
import unittest
import uuid

from test_bridge import rc


def todo_row(todos, tool="TodoWrite"):
    return {"type": "assistant", "timestamp": "2026-12-11T01:00:00Z", "message": {"content": [
        {"type": "tool_use", "id": "t" + str(uuid.uuid4())[:6], "name": tool, "input": {"todos": todos}}]}}


def todos(done, total):
    return [{"content": "step " + str(index), "status": "completed" if index < done else "pending"}
            for index in range(total)]


class WorkerCardsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="worker-cards-")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.projects = self.home / ".claude" / "projects"
        self.projects.mkdir(parents=True)
        (self.home / ".local/share/opencode/storage/session/p").mkdir(parents=True)
        self.bridge = rc.Bridge("pw", state=self.work / "state", binary=False, agy_binary=False,
                                home=self.home, heartbeat_seconds=0.05)
        self.channel = self.bridge.bus.subscribe()
        self.directory = self.work / "proj"
        self.directory.mkdir()
        self.epoch = time.time() - 600

    def tearDown(self):
        self.bridge.bus.unsubscribe(self.channel)
        self.bridge.close()
        self.temp.cleanup()

    def scoped(self, native):
        return native if self.bridge.legacy_projects else self.bridge.default_account + ":" + native

    def transcript(self, native, rows=(), entrypoint="cli"):
        path = self.projects / "p-project" / (native + ".jsonl")
        path.parent.mkdir(exist_ok=True)
        lines = [json.dumps({"type": "user", "cwd": str(self.directory), "entrypoint": entrypoint,
                             "timestamp": "2026-12-11T00:59:00Z", "message": {"content": "hi"}})]
        lines += [json.dumps(row) for row in rows]
        lines.append(json.dumps({"type": "result"}))
        path.write_text("\n".join(lines) + "\n")
        os.utime(path, (self.epoch, self.epoch))
        return path

    def parent(self):
        native = str(uuid.uuid4())
        self.transcript(native)
        return self.scoped(native), native

    def native_agent(self, parent_sid, parent_native, name, rows, finished=True):
        folder = self.projects / "p-project" / parent_native / "subagents"
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / ("agent-" + name + ".jsonl")
        lines = [json.dumps(row) for row in rows]
        if finished:
            lines.append(json.dumps({"type": "result"}))
        path.write_text("\n".join(lines) + "\n")
        os.utime(path, (self.epoch, self.epoch))
        key = "claude:" + parent_sid + ":agent-" + name
        self.bridge.session_links.merge_native_children([("claude:" + parent_sid, key, str(path))])
        return key

    def headless_child(self, parent_sid, rows=()):
        native = str(uuid.uuid4())
        self.transcript(native, rows, entrypoint="sdk-cli")
        sid = self.scoped(native)
        self.bridge.session_links.add("claude:" + parent_sid, "claude:" + sid)
        self.bridge.remember_session_provenance(sid, True)
        return sid

    def sessions(self):
        self.bridge.refresh_snapshot(force=True)
        rows, _ = self.bridge.session_page("claude")
        return {row["id"]: row for row in rows}

    def cards(self, sid):
        # 158: request threads read the cache the background publisher fills.
        self.bridge.worker_cards_cache[sid] = self.bridge.worker_cards(sid)
        return [row for row in self.bridge.messages(sid, 100, None) if row.get("type") == "workerTask"]

    def test_workers_leave_the_list_and_become_cards(self):
        parent, native = self.parent()
        agent = self.native_agent(parent, native, "aa11", [todo_row(todos(3, 8))])
        child = self.headless_child(parent, [todo_row(todos(1, 2))])
        rows = self.sessions()
        self.assertIn(parent, rows)
        self.assertNotIn(child, rows)
        cards = self.cards(parent)
        self.assertEqual(len(cards), 2)
        self.assertEqual({card["backend"] for card in cards}, {"claude"})
        self.assertEqual({(item["progress"]["done"], item["progress"]["total"]) for item in cards},
                         {(3, 8), (1, 2)})
        for card in cards:
            self.assertIn(card["status"], ("running", "waiting", "finished", "failed", "stopped"))
            for key in ("id", "title", "startedAt", "updatedAt"):
                self.assertIn(key, card)
        self.assertIn(agent.split(":", 1)[1], "".join(card["id"] for card in cards))

    def test_cards_are_capped_with_one_aggregate_line(self):
        parent, native = self.parent()
        for index in range(5):
            self.native_agent(parent, native, "m%d%d" % (index, index), [todo_row(todos(index % 2 + 3, 4))])
        cards = self.bridge.worker_cards(parent, limit=3)
        self.assertEqual(len(cards), 4)
        self.assertEqual(3, len([card for card in cards if card["id"].startswith("worker:")]))
        (more,) = [card for card in cards if card["id"].startswith("workers-more:")]
        self.assertEqual(more["title"], "+2 tiến trình khác")
        self.assertEqual(more["workers"]["total"], 2)

    def test_workers_without_steps_have_no_progress(self):
        parent, native = self.parent()
        for index in range(3):
            self.native_agent(parent, native, "n%d%d" % (index, index), [{"type": "user", "message": {"content": "w"}}])
        cards = self.cards(parent)
        self.assertEqual(len(cards), 3)
        self.assertTrue(all(card["progress"] is None for card in cards))

    def test_opener_from_environment_resolves_before_the_transcript_index_exists(self):
        # First scan after a restart: the index is still empty, the transcript is on disk.
        parent, native = self.parent()
        files = next(iter(self.bridge.file_accounts.values()))
        files.index, files.paths = [], {}
        key = self.bridge._environment_key("claude", native)
        self.assertEqual(self.bridge.relation_key("claude", parent), key)
        self.assertIsNone(self.bridge._environment_key("claude", str(uuid.uuid4())))

    def test_progress_mixes_reporting_and_silent_workers(self):
        parent, native = self.parent()
        self.native_agent(parent, native, "q11", [todo_row(todos(2, 5))])
        for tag in ("q22", "q33"):
            self.native_agent(parent, native, tag, [{"type": "user", "message": {"content": "w"}}])
        cards = self.cards(parent)
        self.assertEqual(len(cards), 3)
        self.assertEqual([{"done": 2, "total": 5}],
                         [card["progress"] for card in cards if card["progress"]])

    def test_messages_never_compute_cards_when_the_cache_is_empty(self):
        parent, _ = self.parent()
        original = self.bridge.worker_cards
        self.bridge.worker_cards = lambda *a, **k: (_ for _ in ()).throw(AssertionError("computed on request"))
        try:
            rows = self.bridge.messages(parent, 100, None)
        finally:
            self.bridge.worker_cards = original
        self.assertFalse(any(row.get("type") == "workerTask" for row in rows))

    def test_prompt_returns_immediately_while_the_card_pass_is_blocked(self):
        parent, _ = self.parent()
        self.headless_child(parent, [todo_row(todos(1, 2))])
        self.sessions()
        entered, release = threading.Event(), threading.Event()
        original = self.bridge.worker_cards

        def slow(*args, **kwargs):
            entered.set()
            release.wait(5)
            return original(*args, **kwargs)

        self.bridge.worker_cards = slow
        thread = threading.Thread(target=self.bridge.publish_workers)
        thread.start()
        try:
            self.assertTrue(entered.wait(2))
            self.bridge.inspect_session = lambda *a, **k: None
            self.bridge._prompt = lambda *a, **k: {"accepted": True}
            started = time.monotonic()
            receipt = self.bridge.prompt(parent, {"id": "p", "text": "hi"})
            self.assertLess(time.monotonic() - started, 1.0)
            self.assertTrue(receipt["accepted"])
        finally:
            release.set()
            thread.join(5)
            self.bridge.worker_cards = original

    def test_budget_limited_pass_saves_cursor_without_waking_again(self):
        self.bridge.worker_watch.update({"p%d" % index: time.monotonic() for index in range(4)})
        original = self.bridge.worker_cards
        self.bridge.worker_cards = lambda sid, *a, **k: (time.sleep(0.06), [])[1]
        self.bridge.worker_wake.clear()
        self.bridge.publish_workers(budget=0.1)
        self.assertNotEqual(0, self.bridge.worker_cursor)
        self.assertFalse(self.bridge.worker_wake.is_set())
        self.bridge.publish_workers(budget=5)
        self.assertEqual(0, self.bridge.worker_cursor)
        self.bridge.worker_cards = original
        self.bridge.worker_watch.clear()

    def test_card_id_is_stable_while_workers_come_and_go(self):
        parent, native = self.parent()
        self.native_agent(parent, native, "p11", [todo_row(todos(1, 2))])
        (first,) = self.cards(parent)
        self.native_agent(parent, native, "p22", [todo_row(todos(2, 2))])
        second = self.cards(parent)
        self.assertEqual(len(second), 2)
        self.assertIn(first["id"], [card["id"] for card in second])

    def test_no_todo_list_means_no_progress(self):
        parent, native = self.parent()
        self.native_agent(parent, native, "bb22", [{"type": "user", "message": {"content": "work"}}])
        (card,) = self.cards(parent)
        self.assertIsNone(card["progress"])

    def test_latest_todo_list_replaces_older_one(self):
        parent, native = self.parent()
        self.native_agent(parent, native, "cc33",
                          [todo_row(todos(1, 5)), todo_row(todos(4, 4))])
        (card,) = self.cards(parent)
        self.assertEqual(card["progress"], {"done": 4, "total": 4})
        self.assertEqual(card["status"], "finished")

    def test_empty_todo_list_has_no_progress(self):
        parent, native = self.parent()
        self.native_agent(parent, native, "dd44", [todo_row(todos(1, 3)), todo_row([])])
        (card,) = self.cards(parent)
        self.assertIsNone(card["progress"])

    def test_card_updates_in_place_without_new_entry(self):
        parent, native = self.parent()
        path = self.projects / "p-project" / native / "subagents" / "agent-ee55.jsonl"
        self.native_agent(parent, native, "ee55", [todo_row(todos(1, 4))], finished=False)
        (first,) = self.cards(parent)
        self.assertEqual(first["status"], "running")
        with path.open("a") as stream:
            stream.write(json.dumps(todo_row(todos(3, 4))) + "\n")
        (second,) = self.cards(parent)
        self.assertEqual(second["id"], first["id"])
        self.assertEqual(second["progress"], {"done": 3, "total": 4})

    def test_card_is_inserted_by_time_among_messages(self):
        parent, native = self.parent()
        self.native_agent(parent, native, "ff66", [todo_row(todos(1, 2))])
        self.bridge.worker_cards_cache[parent] = self.bridge.worker_cards(parent)
        rows = self.bridge.messages(parent, 100, None)
        times = [row["createdAt"] for row in rows]
        self.assertEqual(times, sorted(times))
        self.assertTrue(any(row.get("type") == "workerTask" for row in rows))

    def test_user_created_pinned_or_interactive_children_stay_sessions(self):
        parent, _ = self.parent()
        pinned = self.headless_child(parent)
        self.bridge.session_links.protect("claude:" + pinned, True, None)
        interactive = self.headless_child(parent)
        self.bridge.remember_session_provenance(interactive, False)
        app_native = str(uuid.uuid4())
        self.transcript(app_native, entrypoint="sdk-cli")
        app_child = self.scoped(app_native)
        self.bridge.session_links.add("claude:" + parent, "claude:" + app_child)
        self.bridge.remember_session_provenance(app_child, True)
        with self.bridge.lock:
            self.bridge.db.execute("INSERT INTO sessions VALUES (?,?)", (app_child, json.dumps({
                "id": app_child, "backend": "claude", "origin": "app", "title": "mine",
                "directory": str(self.directory), "createdAt": rc.now(), "updatedAt": rc.now(),
                "account": self.bridge.default_account, "nativeId": app_native,
                "status": "idle", "state": "idle"})))
            self.bridge.db.commit()
        rows = self.sessions()
        for sid in (pinned, interactive, app_child):
            self.assertIn(sid, rows)
        self.assertEqual(self.cards(parent), [])

    def test_unknown_relationship_keeps_session_visible(self):
        native = str(uuid.uuid4())
        self.transcript(native, entrypoint="sdk-cli")
        sid = self.scoped(native)
        self.bridge.remember_session_provenance(sid, True)
        self.assertIn(sid, self.sessions())

    def test_grandchild_of_hidden_worker_attaches_to_visible_ancestor(self):
        parent, _ = self.parent()
        worker = self.headless_child(parent)
        grand_native = str(uuid.uuid4())
        self.transcript(grand_native, entrypoint="cli")
        grand = self.scoped(grand_native)
        self.bridge.session_links.add("claude:" + worker, "claude:" + grand)
        rows = self.sessions()
        self.assertNotIn(worker, rows)
        self.assertEqual(rows[grand]["treeParentId"], parent)

    def test_hidden_worker_emits_session_update_and_card_event(self):
        parent, native = self.parent()
        child = self.headless_child(parent, [todo_row(todos(1, 2))])
        # Discovery can publish a normal update before worker classification.
        self.bridge.bus.emit("session.updated", child, {"id": child}, "claude")
        self.sessions()
        events = []
        deadline = time.monotonic() + 3
        self.bridge.publish_workers()
        while time.monotonic() < deadline:
            try:
                events.append(self.channel.get(timeout=0.1))
            except queue.Empty:
                if any(item and item["type"] == "worker.updated" for item in events):
                    break
        kinds = {(item["type"], item["sessionId"]) for item in events if item}
        self.assertIn(("worker.updated", parent), kinds)
        update = next(item for item in events if item and item["type"] == "session.updated"
                       and item["sessionId"] == child and item["data"].get("worker") is True)
        self.assertIs(update["data"]["worker"], True)
        self.assertEqual(update["data"]["id"], child)
        card = next(item for item in events if item and item["type"] == "worker.updated"
                    and item["sessionId"] == parent and item["data"]["sessionId"] == child)
        self.assertEqual(card["data"]["progress"], {"done": 1, "total": 2})

    def test_requests_never_compute_cards_a_single_background_thread_does(self):
        # 158: every request used to run publish_workers on its own thread; under the app's
        # request burst that starved the bridge. Request threads only wake one publisher.
        parent, native = self.parent()
        self.headless_child(parent, [todo_row(todos(1, 2))])
        self.sessions()
        threads, original = [], self.bridge.worker_cards

        def spy(sid, *args, **kwargs):
            threads.append(threading.current_thread().name)
            return original(sid, *args, **kwargs)
        self.bridge.worker_cards = spy
        for _ in range(5):
            self.bridge.request_worker_publish()
            self.bridge._publish_background()
        self.assertEqual([], threads, "request threads must not compute worker cards")
        self.bridge.worker_cards_seen.clear()
        events = []
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and not any(item and item["type"] == "worker.updated" for item in events):
            try:
                events.append(self.channel.get(timeout=0.1))
            except queue.Empty:
                pass
        self.assertTrue(any(item and item["type"] == "worker.updated" for item in events))
        self.assertTrue(threads and len(set(threads)) == 1 and threads[0] != threading.current_thread().name)

    def test_publish_pass_with_a_budget_resumes_where_it_stopped(self):
        self.bridge.worker_watch.update({"p%d" % index: time.monotonic() for index in range(6)})
        seen = []
        original = self.bridge.worker_cards

        def slow(sid, *args, **kwargs):
            seen.append(sid)
            time.sleep(0.06)
            return []
        self.bridge.worker_cards = slow
        self.bridge.publish_workers(budget=0.1)
        first = list(seen)
        self.assertTrue(0 < len(first) < 6)
        self.bridge.publish_workers(budget=0.1)
        self.assertEqual(first[-1:] and seen[len(first)], "p%d" % len(first))
        self.bridge.worker_cards = original
        self.bridge.worker_watch.clear()

    def test_slow_transcript_read_does_not_hold_the_bridge_lock(self):
        # M2 (review vòng 2): _worker_card used to scan transcripts under Bridge.lock,
        # so 50 cards per parent blocked every request. A slow read must not hold it.
        parent, _ = self.parent()
        self.headless_child(parent, [todo_row(todos(1, 2))])
        files = next(iter(self.bridge.file_accounts.values()))
        entered, release = threading.Event(), threading.Event()
        original = files.metadata

        def slow(*args, **kwargs):
            entered.set()
            release.wait(5)
            return original(*args, **kwargs)

        files.metadata = slow
        result = {}
        try:
            thread = threading.Thread(
                target=lambda: result.setdefault("cards", self.bridge.worker_cards(parent)))
            thread.start()
            self.assertTrue(entered.wait(2), "worker card never read the transcript")
            started = time.monotonic()
            acquired = self.bridge.lock.acquire(timeout=0.5)
            elapsed = time.monotonic() - started
            if acquired:
                self.bridge.lock.release()
            self.assertTrue(acquired, "Bridge.lock stayed held during transcript IO")
            self.assertLess(elapsed, 0.5)
        finally:
            release.set()
            thread.join(5)
            files.metadata = original

    def test_cap_keeps_the_newest_cards_and_only_counts_workers(self):
        parent, native = self.parent()
        keys = []
        for index in range(4):
            key = self.native_agent(parent, native, "t%d%d" % (index, index), [todo_row(todos(1, 2))])
            keys.append(key)
            path = Path(self.bridge.session_links.native_path(key))
            os.utime(path, (self.epoch + index, self.epoch + index))
        pinned = self.headless_child(parent)
        self.bridge.session_links.protect("claude:" + pinned, True, None)
        cards = self.bridge.worker_cards(parent, limit=2)
        kept = [card for card in cards if card["id"].startswith("worker:")]
        self.assertEqual({"worker:" + key for key in keys[-2:]}, {card["id"] for card in kept})
        (more,) = [card for card in cards if card["id"].startswith("workers-more:")]
        self.assertEqual(2, more["workers"]["total"])

    def test_more_card_shape_is_stable_between_passes(self):
        # M2 (review vòng 3): now() in the aggregate card re-sent worker.updated every pass.
        parent, native = self.parent()
        for index in range(5):
            self.native_agent(parent, native, "u%d%d" % (index, index), [todo_row(todos(1, 2))])
        first = self.bridge.worker_cards(parent, limit=3)
        time.sleep(0.05)
        second = self.bridge.worker_cards(parent, limit=3)
        self.assertTrue(any(card["id"].startswith("workers-more:") for card in first))
        self.assertEqual(json.dumps(first, sort_keys=True), json.dumps(second, sort_keys=True))

    def test_full_cycle_with_more_than_twenty_parents_stops_requesting(self):
        # M1 (review vòng 3): 21+ watched parents used to wake the publisher forever.
        self.bridge.worker_watch.update({"p%d" % index: time.monotonic() for index in range(30)})
        requests = []
        original_cards, original_request = (
            self.bridge.worker_cards, self.bridge.request_worker_publish)
        self.bridge.worker_cards = lambda sid, *a, **k: []
        self.bridge.request_worker_publish = lambda: requests.append(1)
        try:
            for _ in range(10):
                self.bridge.publish_workers()
                if self.bridge.worker_cursor == 0:
                    break
            self.assertEqual(0, self.bridge.worker_cursor)
            self.assertEqual([], requests)
        finally:
            self.bridge.worker_cards = original_cards
            self.bridge.request_worker_publish = original_request
            self.bridge.worker_watch.clear()

    def test_partial_deadline_keeps_the_previous_cache(self):
        self.bridge.worker_watch["p0"] = time.monotonic()
        self.bridge.worker_cards_cache["p0"] = ["old"]
        original = self.bridge.worker_cards

        def partial(sid, *args, **kwargs):
            if kwargs.get("state") is not None:
                kwargs["state"]["partial"] = True
            return []
        self.bridge.worker_cards = partial
        try:
            self.bridge.publish_workers(budget=5)
            self.assertEqual(["old"], self.bridge.worker_cards_cache.get("p0"))
        finally:
            self.bridge.worker_cards = original
            self.bridge.worker_watch.clear()
            self.bridge.worker_cards_cache.pop("p0", None)

    def test_evicting_a_watched_parent_drops_its_card_cache(self):
        self.bridge.worker_watch.update({"p%d" % index: time.monotonic() for index in range(rc.WORKER_PARENT_LIMIT)})
        evicted = next(iter(self.bridge.worker_watch))
        self.bridge.worker_cards_cache[evicted] = ["old"]
        self.bridge._watch_worker_parent("claude:new")
        self.assertNotIn(evicted, self.bridge.worker_watch)
        self.assertNotIn(evicted, self.bridge.worker_cards_cache)
        self.assertLessEqual(len(self.bridge.worker_watch), rc.WORKER_PARENT_LIMIT)
        self.bridge.worker_watch.clear()

    def test_log_never_contains_todo_text(self):
        stream = io.StringIO()
        handler = logging.StreamHandler(stream)
        logging.getLogger().addHandler(handler)
        logging.getLogger().setLevel(logging.DEBUG)
        self.addCleanup(logging.getLogger().removeHandler, handler)
        parent, native = self.parent()
        self.native_agent(parent, native, "gg77", [todo_row([
            {"content": "SECRET-TODO-TEXT", "status": "completed"}])])
        self.cards(parent)
        self.sessions()
        self.assertNotIn("SECRET-TODO-TEXT", stream.getvalue())
        for card in self.cards(parent):
            self.assertNotIn("SECRET-TODO-TEXT", json.dumps(card))
            self.assertNotIn(str(self.work), json.dumps(card))


class OpenCodeWorkerCardsTest(unittest.TestCase):
    """161: an OpenCode child session (parentID) is a card in its opener's chat."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="ow-")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.storage = self.home / ".local/share/opencode/storage"
        (self.storage / "session" / "p").mkdir(parents=True)
        (self.storage / "todo").mkdir(parents=True)
        self.bridge = rc.Bridge("pw", state=self.work / "s", binary=False, agy_binary=False,
                                home=self.home, heartbeat_seconds=0.05)
        self.directory = self.work / "proj-S15-09"
        self.directory.mkdir()
        self.epoch = int(time.time()) - 600
        # Serve the last complete snapshot instead of running a real process scan.
        self.bridge.scan_at = time.monotonic()
        self.bridge._snapshot_scan_ok = True
        self.bridge.scanned_at = rc.timestamp(time.time())

    def tearDown(self):
        self.bridge.close()
        self.temp.cleanup()

    def native(self):
        return "ses_" + uuid.uuid4().hex[:12]

    def session_file(self, sid, parent=None, created=None):
        path = self.storage / "session" / "p" / (sid + ".json")
        created = created or self.epoch
        value = {"id": sid, "directory": str(self.directory),
                 "time": {"created": created * 1000, "updated": (created + 1) * 1000}}
        if parent:
            value["parentID"] = parent
        path.write_text(json.dumps(value))
        return path

    def todo_file(self, sid, items):
        (self.storage / "todo" / (sid + ".json")).write_text(json.dumps(items))

    def child(self, parent, todos=None):
        sid = self.native()
        self.session_file(sid, parent=parent)
        self.bridge.opencode_native_parents = getattr(self.bridge, "opencode_native_parents", {})
        self.bridge.opencode_native_parents[sid] = parent
        self.bridge.session_links.add("opencode:" + parent, "opencode:" + sid)
        self.bridge.remember_session_provenance(sid, True)
        if todos is not None:
            self.todo_file(sid, todos)
        return sid

    def parent(self):
        sid = self.native()
        self.session_file(sid)
        self.bridge.remember_session_provenance(sid, True)
        return sid

    def sessions(self):
        self.bridge.scan_at = time.monotonic()
        rows, _ = self.bridge.session_page("opencode")
        return {row["id"]: row for row in rows}

    def cards(self, sid):
        self.bridge.worker_cards_cache[sid] = self.bridge.worker_cards(sid)
        return [row for row in self.bridge.messages(sid, 100, None) if row.get("type") == "workerTask"]

    @staticmethod
    def steps(done, total):
        return [{"content": "step " + str(index),
                 "status": "completed" if index < done else "pending"} for index in range(total)]

    def test_the_session_file_parent_id_is_recorded_as_a_worker_edge(self):
        parent = self.parent()
        sid = self.native()
        path = self.session_file(sid, parent=parent)
        self.bridge.live_watcher._opencode_file(path, path.stat())
        self.assertEqual(self.bridge.opencode_native_parents.get(sid), parent)
        self.assertEqual(self.bridge.session_links.parent("opencode:" + sid),
                         "opencode:" + parent)

    def test_nested_opencode_worker_stays_hidden_but_sibling_worktree_does_not(self):
        opener = "opencode:ses_parent"
        known = {"ses_parent": str(self.directory)}
        row = {"backend": "opencode", "directory": str(self.directory / "nested")}
        self.assertTrue(self.bridge._worker_confirmed(row, opener, False, known))
        sibling = self.directory.with_name(self.directory.name + "-s15-22")
        self.assertFalse(self.bridge._worker_confirmed(
            dict(row, directory=str(sibling)), opener, False, known))

    def test_opencode_children_become_cards_not_sessions(self):
        parent = self.parent()
        first = self.child(parent, self.steps(2, 5))
        second = self.child(parent)
        with self.bridge.lock:
            self.bridge.process_live[first] = {"status": "active", "state": "running",
                                               "liveOnTerminal": False, "liveKind": "headless",
                                               "backend": "opencode"}
        rows = self.sessions()
        self.assertIn(parent, rows)
        self.assertNotIn(first, rows)
        self.assertNotIn(second, rows)
        cards = self.cards(parent)
        self.assertEqual(len(cards), 2)
        self.assertEqual({card["backend"] for card in cards}, {"opencode"})
        by_session = {card["sessionId"]: card for card in cards}
        self.assertEqual(by_session[first]["progress"], {"done": 2, "total": 5})
        self.assertEqual(by_session[first]["status"], "running")
        self.assertIsNone(by_session[second]["progress"])
        self.assertEqual(by_session[second]["status"], "finished")
        for card in cards:
            for key in ("id", "title", "startedAt", "updatedAt", "createdAt"):
                self.assertIn(key, card)
            self.assertNotIn(str(self.work), json.dumps(card))

    def test_pinned_and_app_opened_children_stay_visible(self):
        parent = self.parent()
        pinned = self.child(parent)
        self.bridge.session_links.protect("opencode:" + pinned, True, None)
        app = self.child(parent)
        with self.bridge.lock:
            self.bridge.db.execute("INSERT OR REPLACE INTO sessions VALUES (?,?)", (app, json.dumps({
                "id": app, "backend": "opencode", "origin": "app", "title": "mine",
                "directory": str(self.directory), "parentSessionId": parent})))
            self.bridge.db.commit()
        rows = self.sessions()
        self.assertIn(pinned, rows)
        self.assertIn(app, rows)
        self.assertEqual(self.cards(parent), [])

    def test_more_than_the_card_limit_folds_into_one_line(self):
        parent = self.parent()
        for index in range(5):
            self.child(parent, self.steps(index % 2, 4))
        cards = self.bridge.worker_cards(parent, limit=3)
        self.assertEqual(len(cards), 4)
        self.assertEqual(3, len([card for card in cards if card["id"].startswith("worker:")]))
        (more,) = [card for card in cards if card["id"].startswith("workers-more:")]
        self.assertEqual(more["title"], "+2 tiến trình khác")
        self.assertEqual(more["backend"], "opencode")

    def test_log_never_contains_todo_text(self):
        stream = io.StringIO()
        handler = logging.StreamHandler(stream)
        logging.getLogger().addHandler(handler)
        logging.getLogger().setLevel(logging.DEBUG)
        self.addCleanup(logging.getLogger().removeHandler, handler)
        parent = self.parent()
        self.child(parent, [{"content": "SECRET-OPENCODE-TODO", "status": "completed"}])
        self.cards(parent)
        self.assertNotIn("SECRET-OPENCODE-TODO", stream.getvalue())
        self.assertNotIn(str(self.work), stream.getvalue())


class AntigravityWorkerCardsTest(unittest.TestCase):
    """161 survey: agy exposes no trustworthy parent->child relation, so hide nothing."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="agy-workers-")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        (self.home / ".local/share/opencode/storage/session/p").mkdir(parents=True)
        self.bridge = rc.Bridge("pw", state=self.work / "state", binary=False, agy_binary=False,
                                home=self.home, heartbeat_seconds=0.05)

    def tearDown(self):
        self.bridge.close()
        self.temp.cleanup()

    def test_a_session_without_a_trusted_parent_is_never_hidden(self):
        row = {"id": "agy:" + str(uuid.uuid4()), "backend": "antigravity",
               "directory": str(self.work), "origin": "terminal",
               "autoArchiveEligible": True, "status": "idle", "state": "idle"}
        self.assertEqual(self.bridge.hide_workers([row]), [row])
        self.assertEqual(self.bridge.worker_cards(row["id"]), [])


class CodexWorkerCardsTest(unittest.TestCase):
    """A Codex worker (exec thread) reports its plan through update_plan in the rollout."""
    request = None

    def setUp(self):
        import test_codex_sessions as codex_tests
        self.codex_tests = codex_tests
        self.fixture = codex_tests.CodexSessionsTest()
        self.fixture.setUp()
        self.addCleanup(self.fixture.tearDown)

    def rollout(self, sid, plan):
        native = sid[4:]
        home = self.fixture.bridge.codex.codex_home or self.fixture.bridge.home / ".codex"
        folder = Path(home) / "sessions" / "2026" / "12" / "11"
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / ("rollout-2026-12-11T00-00-00-" + native + ".jsonl")
        rows = [{"type": "session_meta", "payload": {"id": native}},
                {"type": "response_item", "payload": {"type": "function_call", "name": "update_plan",
                 "arguments": json.dumps({"plan": plan}), "call_id": "c1"}}]
        path.write_text("\n".join(json.dumps(row) for row in rows) + "\n")

    def test_codex_worker_is_card_with_plan_progress(self):
        fixture = self.fixture
        parent = fixture.native_thread(source="cli")
        worker = fixture.native_thread(source="exec")
        fixture.bridge.session_links.add("codex:" + parent[4:], "codex:" + worker[4:])
        code, rows = fixture.request("GET", "/sessions?backend=codex")
        self.assertEqual(code, 200)
        self.rollout(worker, [{"step": "a", "status": "completed"}, {"step": "b", "status": "in_progress"},
                              {"step": "c", "status": "pending"}])
        fixture.bridge.publish_workers()
        ids = {row["id"] for row in rows}
        self.assertIn(parent, ids)
        self.assertNotIn(worker, ids)
        code, messages = fixture.request("GET", "/sessions/" + parent + "/messages")
        self.assertEqual(code, 200)
        (card,) = [row for row in messages if row.get("type") == "workerTask"]
        self.assertEqual(card["backend"], "codex")
        self.assertEqual(card["progress"], {"done": 1, "total": 3})
        self.assertEqual(card["sessionId"], worker)


if __name__ == "__main__":
    unittest.main()


if __name__ == "__main__":
    unittest.main()
