"""186: the real S32 shape — long unquoted prompt, ppid=1, two inherited session ids."""
import os
import threading
import unittest
from unittest import mock

from test_bridge import rc
import test_detached_opener as detached


def long_command(title, prompt_size=26000):
    # ps joins argv without quoting: an apostrophe makes the line unparsable for shlex.
    prompt = ("Bạn đang chạy trong OpenCode, không phải Claude Code. Đừng \"quên\" it's -c --session " +
              "x" * prompt_size)
    return ("opencode run --format json --auto -m openai/gpt-6-luna --agent build --standalone "
            "--title " + title + " " + prompt)


class RealShapeIdentityTest(unittest.TestCase):
    def test_unbalanced_quote_in_prompt_keeps_identity(self):
        identity = rc.process_identity(long_command("cook2-S32-07"))
        self.assertEqual(identity["backend"], "opencode")
        self.assertTrue(identity["headless"])
        self.assertEqual(identity["runTitle"], "cook2-S32-07")
        self.assertIsNone(identity["nativeId"])
        self.assertNotIn("shared", identity)

    def test_snapshot_does_not_mark_unparsable_prompt_as_resumed(self):
        line = "  64842 13276 Wed Dec 23 17:25:16 2026 " + long_command("cook2-S32-07")
        result = mock.Mock(returncode=0, stdout=line + "\n", stderr="")
        with mock.patch.object(rc.subprocess, "run", return_value=result):
            rows = rc._read_process_snapshot()
        row = rows[64842]
        self.assertEqual(row["backend"], "opencode")
        self.assertEqual(row["runTitle"], "cook2-S32-07")
        self.assertIs(row["resumed"], False)

    def test_explicit_session_flag_is_still_resumed(self):
        line = "  7 1 Wed Dec 23 17:25:16 2026 opencode run --session ses_abc123 it's here"
        result = mock.Mock(returncode=0, stdout=line + "\n", stderr="")
        with mock.patch.object(rc.subprocess, "run", return_value=result):
            row = rc._read_process_snapshot()[7]
        self.assertTrue(row["resumed"])
        self.assertEqual(row["nativeId"], "ses_abc123")


class RealShapeLinkTest(detached.DetachedOpenerTest):
    """Reuses the detached-opener fixtures; only the new cases run (see load_tests)."""

    def setUp(self):
        super().setUp()
        self.bridge.attach_policy = rc.AttachPolicy()
        self.bridge.tree_dirs = {}
        self.bridge.background_work = {}
        self.bridge.relation_context = threading.local()

    def store(self, sid, name):
        with self.bridge.lock, self.bridge.db:
            row = rc.json.loads(self.bridge.db.execute(
                'SELECT value FROM sessions WHERE id=?', (sid,)).fetchone()[0])
            row['directory'] = str(self.work / name)
            self.bridge.db.execute('UPDATE sessions SET value=? WHERE id=?', (rc.encode(row), sid))
            # Lane worktrees share the sprint's project root (the real S32 layout).
            self.bridge.db.execute('INSERT OR REPLACE INTO project_roots VALUES (?,?)',
                                   (row['directory'], str(self.work / 'spamkt')))

    def test_idle_sprint_leader_wins_over_active_stray_claude(self):
        leader, leader_key = self.opencode(active_at=self.clock - 2700)  # blocked in one long tool call
        stray, _ = self.claude(active_at=self.clock - 5)
        child, child_key = self.child(pid=64842, started=self.clock)
        self.store(leader, 'spamkt-cook2-s32')
        self.store(child, 'spamkt-cook2-s32-07')
        env = {64842: {'OPENCODE_SESSION_ID': leader, 'CLAUDE_CODE_SESSION_ID': stray}}
        self.signals(env)
        self.assertEqual(self.parent(child_key), leader_key)

    def test_without_sprint_evidence_recent_claude_activity_still_decides(self):
        leader, _ = self.opencode(active_at=self.clock - 2700)
        stray, stray_key = self.claude(active_at=self.clock - 5)
        child, child_key = self.child(pid=64843, started=self.clock)
        self.signals({64843: {'OPENCODE_SESSION_ID': leader, 'CLAUDE_CODE_SESSION_ID': stray}})
        self.assertEqual(self.parent(child_key), stray_key)


def load_tests(loader, tests, pattern):
    suite = unittest.TestSuite()
    suite.addTests(loader.loadTestsFromTestCase(RealShapeIdentityTest))
    for name in ("test_idle_sprint_leader_wins_over_active_stray_claude",
                 "test_without_sprint_evidence_recent_claude_activity_still_decides"):
        suite.addTest(RealShapeLinkTest(name))
    return suite


if __name__ == "__main__":
    unittest.main()
