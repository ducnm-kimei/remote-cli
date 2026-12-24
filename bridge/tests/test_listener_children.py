"""112: stopping the bridge listener must not leave its Claude runtimes or MCP helpers running.

Real child processes are started here; nothing touches processes that the bridge does not own."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

import test_bridge as shared

rc = shared.rc


class DescendantsTest(unittest.TestCase):
    def test_descendants_come_from_a_single_snapshot_of_the_tree(self):
        table = "100 1\n101 100\n102 101\n200 1\n201 200\n"
        probe = subprocess.CompletedProcess([], 0, table, "")
        with mock.patch.object(rc.subprocess, "run", return_value=probe):
            self.assertEqual(sorted(rc.descendant_pids([100])), [101, 102])
            self.assertEqual(sorted(rc.descendant_pids([100, 200])), [101, 102, 201])
            self.assertEqual(rc.descendant_pids([999]), [])

    def test_owned_command_patterns_match_only_bridge_runtimes(self):
        owned = [
            "/Users/me/.local/bin/claude -p --input-format stream-json --output-format stream-json",
            "/usr/bin/python3 /Users/me/.local/share/remote-cli/bridge/rc_bridge.py --mcp-stdio --socket /s",
            "/opt/bin/claude",
        ]
        foreign = [
            "/Applications/Claude.app/Contents/MacOS/Claude",
            "/usr/bin/python3 /home/me/tool.py --mcp-stdio",
            "/usr/bin/claude-tool --version",
            "sleep 60",
        ]
        for command in owned:
            self.assertTrue(rc.BRIDGE_OWNED_CHILD.search(command), command)
        for command in foreign:
            self.assertFalse(rc.BRIDGE_OWNED_CHILD.search(command), command)


class StopOwnedChildrenTest(unittest.TestCase):
    def test_owned_helper_is_terminated_and_foreign_process_is_left_alone(self):
        tmp = Path(tempfile.mkdtemp(prefix="listener-children-"))
        # The script name carries the marker the bridge uses to recognise its own MCP helper.
        helper_script = tmp / "rc_bridge.py"
        helper_script.write_text("import time\ntime.sleep(120)\n")
        owned = subprocess.Popen([sys.executable, str(helper_script), "--mcp-stdio"], start_new_session=True)
        foreign_script = tmp / "other_tool.py"
        foreign_script.write_text("import time\ntime.sleep(120)\n")
        foreign = subprocess.Popen([sys.executable, str(foreign_script), "--mcp-stdio"], start_new_session=True)
        try:
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline and not rc.owned_child(owned.pid):
                time.sleep(0.05)
            self.assertTrue(rc.owned_child(owned.pid))
            self.assertFalse(rc.owned_child(foreign.pid))

            stopped = rc.stop_owned_children([owned.pid, foreign.pid], grace=3)

            self.assertEqual(stopped, [owned.pid])
            owned.wait(timeout=5)  # terminated by the bridge
            self.assertIsNotNone(owned.returncode)
            self.assertIsNone(foreign.poll())  # not ours: still running
        finally:
            for proc in (owned, foreign):
                if proc.poll() is None:
                    proc.kill()
                    proc.wait(timeout=5)


if __name__ == "__main__":
    unittest.main()
