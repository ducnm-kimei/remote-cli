"""149: native Claude subagents are not sessions and never block archiving."""
import uuid

import test_auto_archive as archive_tests


class ArchiveSubagentTest(archive_tests.AutoArchiveTest):
    def node(self, native, age=0):
        scoped, _path = self.transcript(age=age, sid=native)
        return scoped

    def subagent(self, parent_id, name="sub1"):
        return "claude:" + parent_id + ":agent-" + name

    def test_manual_and_force_archive_ignore_native_subagent(self):
        root = str(uuid.uuid4())
        root_id = self.node(root)
        self.bridge.session_links.add("claude:" + root_id, self.subagent(root_id))
        manual = self.bridge.archive(root_id, {"archived": True})
        self.assertNotIn("errors", manual)
        self.assertTrue(self.flag(root_id)["archived"])

        other = str(uuid.uuid4())
        other_id = self.node(other)
        self.bridge.session_links.add("claude:" + other_id, self.subagent(other_id))
        forced = self.bridge.force_archive(other_id)
        self.assertNotIn("errors", forced)
        self.assertTrue(forced["archived"])
        self.assertTrue(self.flag(other_id)["archived"])

    def test_real_child_under_subagent_is_archived(self):
        root = str(uuid.uuid4())
        child = str(uuid.uuid4())
        root_id = self.node(root)
        child_id = self.node(child)
        agent = self.subagent(root_id)
        self.bridge.session_links.add("claude:" + root_id, agent)
        self.bridge.session_links.add(agent, "claude:" + child_id)
        result = self.bridge.archive(root_id, {"archived": True})
        self.assertNotIn("errors", result)
        self.assertTrue(self.flag(child_id)["archived"])
        self.assertTrue(self.flag(root_id)["archived"])

    def test_failed_child_blocks_parent_but_reports_stored_archive(self):
        root = str(uuid.uuid4())
        ghost = str(uuid.uuid4())
        root_id = self.node(root)
        self.bridge.session_links.add("claude:" + root_id,
                                      "claude:" + self.bridge.default_account + ":" + ghost)
        first = self.bridge.archive(root_id, {"archived": True})
        self.assertFalse(first["archived"])
        self.assertTrue(first["errors"])
        self.assertFalse(self.flag(root_id).get("archived", False))

        self.bridge._force_mark_archive(root_id)
        second = self.bridge.archive(root_id, {"archived": True})
        self.assertTrue(second["archived"])
        self.assertTrue(second["errors"])
        self.assertTrue(self.flag(root_id)["archived"])


if __name__ == "__main__":
    import unittest
    unittest.main()
