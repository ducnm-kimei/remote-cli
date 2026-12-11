"""154: one row per session across resume chains and fresh replacements."""
import json
import os
import time
import uuid
from unittest import mock

from test_bridge import rc
import test_auto_archive as archive_tests


class SupersededLineageTest(archive_tests.AutoArchiveTest):
    def setUp(self):
        super().setUp()
        # The background watcher must not archive between deliberate ticks.
        self.bridge.live_watcher.supersede_at = time.monotonic() + 3600
        self.bridge.signals_at = time.monotonic()
        self.scope = self.bridge.default_account + ":"

    def transcript_with_title(self, native, title, age):
        path = self.project / (native + ".jsonl")
        path.write_text("\n".join([
            json.dumps({"type": "custom-title", "customTitle": title}),
            json.dumps({"type": "user", "cwd": str(self.work), "entrypoint": "sdk-cli",
                        "message": {"content": title}}),
            json.dumps({"type": "result"}),
        ]) + "\n")
        os.utime(path, (self.clock - age, self.clock - age))
        scoped = self.scope + native
        self.value(scoped)
        return scoped, path

    def chain(self, ages=(250, 150, 60)):
        ids = []
        for age in ages:
            scoped, _ = self.transcript(age=age, sid=str(uuid.uuid4()))
            ids.append(scoped)
        return ids

    def child_transcript(self, age=150):
        native = str(uuid.uuid4())
        path = self.project / (native + ".jsonl")
        path.write_text("\n".join([
            json.dumps({"type": "user", "cwd": str(self.work / "child"), "entrypoint": "sdk-cli",
                        "message": {"content": "PRIVATE TITLE"}}),
            json.dumps({"type": "result"}),
        ]) + "\n")
        os.utime(path, (self.clock - age, self.clock - age))
        scoped = self.scope + native
        self.value(scoped)
        return scoped, path

    def transcript_at(self, directory, age, title="PRIVATE TITLE"):
        native = str(uuid.uuid4())
        path = self.project / (native + ".jsonl")
        path.write_text("\n".join([
            json.dumps({"type": "user", "cwd": directory, "entrypoint": "sdk-cli",
                        "message": {"content": title}}),
            json.dumps({"type": "result"}),
        ]) + "\n")
        os.utime(path, (self.clock - age, self.clock - age))
        scoped = self.scope + native
        self.value(scoped)
        return scoped, path

    def tick_connections(self):
        counted = [0]
        original = self.bridge.session_links.connect

        def wrapped(*args, **kwargs):
            counted[0] += 1
            return original(*args, **kwargs)

        self.bridge.session_links.connect = wrapped
        try:
            self.bridge.supersede_sessions()
        finally:
            self.bridge.session_links.connect = original
        return counted[0]

    def store(self, sid):
        value = self.value(sid)
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("INSERT OR REPLACE INTO sessions VALUES (?,?)",
                                   (sid, rc.encode(value)))
        return value

    def link(self, opener, opened):
        self.bridge.session_links.add("claude:" + opener, "claude:" + opened)

    def newest(self, sid):
        return self.bridge.session_links.newest("claude:" + sid)

    def test_terminal_resume_chain_keeps_only_newest_and_moves_child(self):
        b, c, d = self.chain()
        child, _ = self.child_transcript(age=60)
        self.link(c, child)
        self.bridge.session_links.add_lineage("claude:" + b, "claude:" + c)
        self.bridge.session_links.add_lineage("claude:" + c, "claude:" + d)
        self.scan()

        self.assertEqual(self.bridge.supersede_sessions(), 2)

        for sid in (b, c):
            flag = self.flag(sid)
            self.assertTrue(flag["archived"], sid)
            self.assertEqual(flag["archiveReason"], "superseded")
        self.assertFalse(self.flag(d).get("archived", False))
        self.assertEqual(self.bridge.session_links.tree_parent("claude:" + child),
                         "claude:" + d)
        rows = {row["id"]: row for row in self.bridge.sessions(archived=False)}
        self.assertNotIn(b, rows)
        self.assertNotIn(c, rows)
        self.assertIn(d, rows)
        self.assertEqual(rows[child]["treeParentId"], d)

    def test_live_old_generation_stays_visible(self):
        b, c, d = self.chain()
        self.bridge.session_links.add_lineage("claude:" + b, "claude:" + c)
        self.bridge.session_links.add_lineage("claude:" + c, "claude:" + d)
        self.scan()
        account = self.bridge.default_account
        self.bridge.signal_snapshots[account] = (
            True, {c.split(":")[-1]: {"status": "idle", "state": "idle"}}, {})

        self.assertEqual(self.bridge.supersede_sessions(), 1)

        self.assertTrue(self.flag(b).get("archived"))
        self.assertFalse(self.flag(c).get("archived", False))
        self.assertIn(c, [row["id"] for row in self.bridge.sessions(archived=False)])

    def test_fresh_terminal_session_replaces_stored_one_and_moves_child(self):
        opener = str(uuid.uuid4())
        a, _ = self.transcript(age=250, sid=str(uuid.uuid4()))
        self.store(a)
        b, _ = self.transcript(age=60, sid=str(uuid.uuid4()))
        child, _ = self.child_transcript(age=150)
        self.link(self.scope + opener, a)
        self.link(self.scope + opener, b)
        self.link(a, child)
        self.scan()

        self.assertEqual(self.bridge.supersede_sessions(), 1)

        flag = self.flag(a)
        self.assertTrue(flag["archived"])
        self.assertEqual(flag["archiveReason"], "superseded")
        self.assertFalse(self.flag(b).get("archived", False))
        self.assertEqual(self.newest(b), "claude:" + b)
        self.assertEqual(self.bridge.session_links.tree_parent("claude:" + child),
                         "claude:" + b)

    def test_different_opener_or_title_is_not_chained(self):
        opener_a, opener_b = str(uuid.uuid4()), str(uuid.uuid4())
        for label, separate_title, separate_opener in (
                ("opener", False, True), ("title", True, False)):
            with self.subTest(label):
                a, _ = self.transcript_with_title(str(uuid.uuid4()), "Lane A", 250)
                b_title = "Lane B" if separate_title else "Lane A"
                b, _ = self.transcript_with_title(str(uuid.uuid4()), b_title, 60)
                child, _ = self.child_transcript(age=150)
                self.link(self.scope + opener_a, a)
                self.link(self.scope + (opener_b if separate_opener else opener_a), b)
                self.link(a, child)
                self.scan()

                self.bridge.supersede_sessions()

                self.assertEqual(self.newest(a), "claude:" + a)
                self.assertFalse(self.flag(a).get("archived", False))
                self.assertEqual(self.bridge.session_links.tree_parent("claude:" + child),
                                 "claude:" + a)

    def test_lineage_archive_keeps_every_protection(self):
        cases = ("live", "pending", "queued", "view", "restore", "pinned", "manual", "force", "busy")
        for label in cases:
            with self.subTest(label):
                b, _ = self.transcript(age=250, sid=str(uuid.uuid4()))
                c, _ = self.transcript(age=60, sid=str(uuid.uuid4()))
                self.bridge.session_links.add_lineage("claude:" + b, "claude:" + c)
                self.scan()
                account = self.bridge.default_account
                if label == "live":
                    self.bridge.signal_snapshots[account] = (
                        True, {b.split(":")[-1]: {"status": "idle", "state": "idle"}}, {})
                elif label == "pending":
                    self.bridge.pending["p:" + b] = {
                        "request": {"id": "p:" + b, "backend": "claude", "sessionId": b}}
                elif label == "queued":
                    with self.bridge.lock, self.bridge.db:
                        self.bridge.db.execute(
                            "INSERT INTO terminal_queue (id,session,text,state,created)"
                            " VALUES (?,?,?,'queued',?)", (b, b, "queued", rc.now()))
                elif label == "view":
                    with self.bridge.lock, self.bridge.db:
                        self.bridge.db.execute(
                            "INSERT OR IGNORE INTO session_flags(id) VALUES (?)", (b,))
                        self.bridge.db.execute(
                            "UPDATE session_flags SET viewed_at=? WHERE id=?", (self.clock - 30, b))
                elif label == "restore":
                    with self.bridge.lock, self.bridge.db:
                        self.bridge.db.execute(
                            "INSERT OR IGNORE INTO session_flags(id) VALUES (?)", (b,))
                        self.bridge.db.execute(
                            "UPDATE session_flags SET restore_hold=? WHERE id=?", (self.clock - 30, b))
                elif label == "pinned":
                    self.bridge.session_links.protect("claude:" + b, True, None)
                elif label == "manual":
                    self.bridge.set_archive(b, True, self.clock - 250, manual=True, reason="manual")
                elif label == "force":
                    with self.bridge.lock, self.bridge.db:
                        self.bridge.db.execute(
                            "INSERT OR IGNORE INTO session_flags(id) VALUES (?)", (b,))
                        self.bridge.db.execute(
                            "UPDATE session_flags SET force_closed_at=? WHERE id=?", (self.clock - 30, b))
                elif label == "busy":
                    runtime = mock.Mock(status="busy", stopping=False, process=None,
                                        turn_done=mock.Mock())
                    runtime.turn_done.is_set.return_value = False
                    self.bridge.runtimes[b] = runtime

                self.bridge.supersede_sessions()

                flag = self.flag(b)
                if label == "manual":
                    self.assertEqual(flag["archivedBy"], "manual")
                else:
                    self.assertFalse(flag.get("archived", False), label)
                self.bridge.pending.pop("p:" + b, None)
                self.bridge.signal_snapshots.pop(account, None)
                self.bridge.runtimes.pop(b, None)

    def test_archived_generations_do_not_starve_a_new_chain(self):
        for index in range(30):
            directory = str(self.work / ("old-%d" % index))
            previous, _ = self.transcript_at(directory, 250)
            newer, _ = self.transcript_at(directory, 60)
            self.bridge.session_links.add_lineage("claude:" + previous, "claude:" + newer)
            self.bridge.set_archive(previous, True, self.clock - 250, manual=False, reason="superseded")
        b, c = self.chain((250, 60))
        self.bridge.session_links.add_lineage("claude:" + b, "claude:" + c)
        self.scan()

        self.bridge.supersede_sessions()

        self.assertTrue(self.flag(b).get("archived"))
        self.assertEqual(self.flag(b)["archiveReason"], "superseded")

    def test_no_successor_sessions_do_not_starve_chain_or_replacement(self):
        for index in range(30):
            directory = str(self.work / ("noop-%d" % index))
            self.transcript_at(directory, 240)
            self.transcript_at(directory, 60)
        chain_old, chain_new = self.chain((245, 60))
        self.bridge.session_links.add_lineage("claude:" + chain_old, "claude:" + chain_new)
        opener = str(uuid.uuid4())
        replacement_old, _ = self.transcript_at(str(self.work / "replacement"), 250, title="Replace")
        replacement_new, _ = self.transcript_at(str(self.work / "replacement"), 60, title="Replace")
        self.link(self.scope + opener, replacement_old)
        self.link(self.scope + opener, replacement_new)
        self.scan()

        for _ in range(6):
            self.bridge.supersede_sessions()

        self.assertTrue(self.flag(chain_old).get("archived"))
        self.assertEqual(self.flag(chain_old)["archiveReason"], "superseded")
        self.assertEqual(self.newest(replacement_old), "claude:" + replacement_new)
        self.assertTrue(self.flag(replacement_old).get("archived"))

    def test_tick_session_link_connections_do_not_scale_with_unrelated_sessions(self):
        for index in range(50):
            self.transcript_at(str(self.work / ("unrelated-a-%d" % index)), 250)
        self.scan()
        first = self.tick_connections()
        for index in range(250):
            self.transcript_at(str(self.work / ("unrelated-b-%d" % index)), 250)
        self.scan()
        second = self.tick_connections()
        self.assertLessEqual(second, first + 2)
        self.assertLessEqual(second, 20)

    def test_restored_old_generation_is_not_archived_again_immediately(self):
        b, c, d = self.chain()
        self.bridge.session_links.add_lineage("claude:" + b, "claude:" + c)
        self.bridge.session_links.add_lineage("claude:" + c, "claude:" + d)
        self.scan()
        self.assertEqual(self.bridge.supersede_sessions(), 2)
        self.assertTrue(self.flag(b).get("archived"))

        self.bridge.record_activity(b)
        self.assertFalse(self.value(b)["archived"])
        self.bridge.supersede_sessions()
        self.assertFalse(self.flag(b).get("archived", False))


if __name__ == "__main__":
    import unittest
    unittest.main()
