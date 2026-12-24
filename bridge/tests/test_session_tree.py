"""140: derived-from lineage, display tree parents, cascading user close."""
import json
import os
import uuid
from pathlib import Path
from unittest import mock

from test_bridge import rc
import test_auto_archive as archive_tests


class SessionTreeTest(archive_tests.AutoArchiveTest):
    def transcript_with(self, native, derived=None, age=600, automated=True):
        path = self.project / (native + ".jsonl")
        lines = []
        if derived is not None:
            lines.append(json.dumps({"type": "derived-from", "sessionId": native, "v": 1,
                                     "sessions": derived}))
        lines.append(json.dumps({"type": "user", "cwd": str(self.work),
                                 "entrypoint": "sdk-cli" if automated else "cli",
                                 "message": {"content": "PRIVATE TITLE"}}))
        lines.append(json.dumps({"type": "result"}))
        path.write_text("\n".join(lines) + "\n")
        os.utime(path, (self.clock - age, self.clock - age))
        scoped = self.bridge.default_account + ":" + native
        self.value(scoped)
        return scoped, path

    def rows(self):
        return {row["id"]: row for row in self.bridge.sessions(archived=None)}

    def test_launch_and_subprocess_openers_become_tree_parents_across_restart(self):
        leader, subprocess_parent, child, other = (str(uuid.uuid4()) for _ in range(4))
        self.transcript_with(leader)
        self.transcript_with(subprocess_parent)
        # 157: headless children of the same workspace are cards, so the tree
        # derivation is checked with interactive children.
        self.transcript_with(child, [
            {"via": "launch", "id": leader, "type": "claude_code_session", "started": child}],
            automated=False)
        self.transcript_with(other, [
            {"via": "subprocess", "id": subprocess_parent, "type": "claude_code_session",
             "started": other}], automated=False)
        self.scan()
        rows = self.rows()
        scoped = lambda native: self.bridge.default_account + ":" + native
        self.assertEqual(rows[scoped(child)]["treeParentId"], scoped(leader))
        self.assertEqual(rows[scoped(other)]["treeParentId"], scoped(subprocess_parent))
        self.assertIsNone(rows[scoped(leader)]["treeParentId"])
        self.bridge.close()
        self.open()
        self.assertEqual(self.bridge.session_links.parent(self.bridge.relation_key("claude", child)),
                         self.bridge.relation_key("claude", leader))

    def test_fork_and_compact_collapse_to_newest_node_and_keep_children_there(self):
        leader, previous, newest, child = (str(uuid.uuid4()) for _ in range(4))
        self.transcript_with(leader)
        self.transcript_with(previous, [
            {"via": "launch", "id": leader, "type": "claude_code_session", "started": previous}],
            automated=False)
        self.transcript_with(newest, [
            {"via": "launch", "id": leader, "type": "claude_code_session", "started": newest},
            {"via": "fork", "id": previous, "type": "claude_code_session"}], automated=False)
        self.transcript_with(child, [
            {"via": "subprocess", "id": previous, "type": "claude_code_session", "started": child}],
            automated=False)
        self.scan()
        rows = self.rows()
        scoped = self.bridge.default_account + ":"
        self.assertEqual(rows[scoped + newest]["treeParentId"], scoped + leader)
        self.assertEqual(rows[scoped + previous]["treeParentId"], scoped + leader)
        # The child of the old generation is rendered under the newest generation.
        self.assertEqual(rows[scoped + child]["treeParentId"], scoped + newest)
        self.assertEqual(rows[scoped + child]["parentSessionId"], scoped + previous)

    def test_null_ids_unknown_types_and_broken_lines_do_not_error(self):
        native = str(uuid.uuid4())
        path = self.project / (native + ".jsonl")
        path.write_text("\n".join([
            "{not json",
            json.dumps({"type": "derived-from", "sessionId": native, "v": 1, "sessions": [
                {"via": "launch", "id": None, "type": "claude_code_session", "started": native},
                {"via": "fork", "id": str(uuid.uuid4()), "type": "unknown"},
                {"via": "fork", "id": str(uuid.uuid4()), "type": "claude_code_session"}]}),
            json.dumps({"type": "user", "cwd": str(self.work), "entrypoint": "sdk-cli",
                        "message": {"content": "title"}}),
        ]) + "\n")
        self.scan()
        rows = self.rows()
        self.assertIsNone(rows[self.bridge.default_account + ":" + native]["treeParentId"])

    def test_manual_close_three_levels_marks_markers_and_restore_clears_parent(self):
        root, middle, leaf = (str(uuid.uuid4()) for _ in range(3))
        root_id, middle_id, leaf_id = (self.bridge.default_account + ":" + value
                                       for value in (root, middle, leaf))
        for native in (root, middle, leaf):
            self.transcript_with(native, age=0)
        self.bridge.session_links.add("claude:" + root_id, "claude:" + middle_id)
        self.bridge.session_links.add("claude:" + middle_id, "claude:" + leaf_id)
        self.scan()
        self.bridge.archive(root_id, {"archived": True})
        for sid in (middle_id, leaf_id, root_id):
            self.assertTrue(self.flag(sid)["archived"])
            self.assertEqual(self.flag(sid)["archivedBy"], "manual")
        closed = self.work / "state" / "closed"
        self.assertEqual(closed.stat().st_mode & 0o777, 0o700)
        for native in (root, middle, leaf):
            marker = closed / native
            self.assertTrue(marker.is_file())
            self.assertEqual(marker.stat().st_size, 0)
            self.assertEqual(marker.stat().st_mode & 0o777, 0o600)
        self.bridge.archive(root_id, {"archived": False})
        self.assertFalse((closed / root).exists())
        self.assertTrue((closed / middle).exists())
        self.assertTrue((closed / leaf).exists())

    def test_one_failed_child_is_reported_but_parent_and_other_children_close(self):
        root, child, ghost = (str(uuid.uuid4()) for _ in range(3))
        root_id, child_id = self.bridge.default_account + ":" + root, self.bridge.default_account + ":" + child
        self.transcript_with(root)
        self.transcript_with(child)
        self.bridge.session_links.add("claude:" + root_id, "claude:" + child_id)
        self.bridge.session_links.add("claude:" + root_id, "claude:" + self.bridge.default_account + ":" + ghost)
        self.scan()
        ghost_id = self.bridge.default_account + ":" + ghost
        original = self.bridge._force_session
        def fail_child(sid, allow_missing):
            if sid == ghost_id:
                raise rc.ApiError(503, "child_close_failed", "Không đóng được phiên con.")
            return original(sid, allow_missing)
        with mock.patch.object(self.bridge, "_force_session", side_effect=fail_child):
            result = self.bridge.archive(root_id, {"archived": True})
        self.assertTrue(self.flag(root_id)["archived"])
        self.assertTrue(self.flag(child_id)["archived"])
        self.assertFalse(self.flag(ghost_id).get("archived", False))
        self.assertEqual(result["errors"], [{"backend": "claude", "id": ghost_id,
            "code": "child_close_failed", "message": "Không đóng được phiên con."}])

    def lineage_tree(self):
        old, new, old_child, new_child = (str(uuid.uuid4()) for _ in range(4))
        for native in (old, new, old_child, new_child):
            self.transcript_with(native, age=0)
        scope = self.bridge.default_account + ":"
        links = self.bridge.session_links
        links.add("claude:" + scope + old, "claude:" + scope + old_child)
        links.add_lineage("claude:" + scope + old, "claude:" + scope + new)
        links.add("claude:" + scope + new, "claude:" + scope + new_child)
        self.scan()
        return {"old": scope + old, "new": scope + new,
                "old_child": scope + old_child, "new_child": scope + new_child}

    def test_manual_close_old_generation_spares_continuation_and_children(self):
        tree = self.lineage_tree()
        self.bridge.archive(tree["old"], {"archived": True})
        self.assertTrue(self.flag(tree["old"])["archived"])
        for name in ("new", "old_child", "new_child"):
            self.assertFalse(self.flag(tree[name]).get("archived", False), name)

    def test_force_close_old_generation_spares_continuation_and_children(self):
        tree = self.lineage_tree()
        self.bridge.archive(tree["old"], {"archived": True, "force": True})
        self.assertTrue(self.flag(tree["old"])["archived"])
        for name in ("new", "old_child", "new_child"):
            self.assertFalse(self.flag(tree[name]).get("archived", False), name)

    def test_manual_close_newest_generation_closes_children_of_old(self):
        tree = self.lineage_tree()
        self.bridge.archive(tree["new"], {"archived": True})
        for name in ("new", "old_child", "new_child"):
            self.assertTrue(self.flag(tree[name])["archived"], name)

    def test_force_close_newest_generation_closes_children_of_old(self):
        tree = self.lineage_tree()
        self.bridge.archive(tree["new"], {"archived": True, "force": True})
        for name in ("new", "old_child", "new_child"):
            self.assertTrue(self.flag(tree[name])["archived"], name)

    def test_automatic_bulk_does_not_close_parent_while_child_has_queued_work(self):
        root, child = (str(uuid.uuid4()) for _ in range(2))
        root_id, child_id = self.bridge.default_account + ":" + root, self.bridge.default_account + ":" + child
        self.transcript_with(root, age=1000)
        self.transcript_with(child, age=1000)
        self.bridge.session_links.add("claude:" + root_id, "claude:" + child_id)
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute(
                "INSERT INTO terminal_queue (id,session,text,state,created) VALUES (?,?,?,'queued',?)",
                ("tree-q1", child_id, "queued", rc.now()))
        self.scan()
        with self.assertRaises(rc.ApiError) as error:
            self.bridge.archive(root_id, {"archived": True, "reason": "bulk"})
        self.assertEqual(error.exception.code, "session_children_open")
        self.assertFalse(self.flag(root_id).get("archived", False))


if __name__ == "__main__":
    import unittest
    unittest.main()
