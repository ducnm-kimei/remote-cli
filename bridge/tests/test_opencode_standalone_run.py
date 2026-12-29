"""182: a live standalone `opencode run --title X` shows as running, without guessing."""
import sqlite3
import tempfile
import threading
import unittest
from pathlib import Path
from unittest import mock

from test_bridge import rc


STARTED = 1800000000
COMMAND = ("/opt/homebrew/bin/opencode run --format json --auto -m openai/gpt-6-luna --agent build "
           "--standalone --title cook2-S32-03 do the thing please")


class ProcessIdentityTest(unittest.TestCase):
    def test_standalone_run_keeps_only_the_title(self):
        row = rc.process_identity(COMMAND)
        self.assertEqual(row["backend"], "opencode")
        self.assertTrue(row["headless"])
        self.assertIsNone(row["nativeId"])
        self.assertEqual(row["runTitle"], "cook2-S32-03")
        self.assertNotIn("attached", row)
        self.assertNotIn("do the thing", repr(row))

    def test_session_flag_after_valued_options_is_the_identity(self):
        row = rc.process_identity("opencode run --format json -m openai/x --session ses_abc123 --title T hi")
        self.assertEqual(row["nativeId"], "ses_abc123")
        self.assertNotIn("runTitle", row)
        row = rc.process_identity("opencode run --format=json --session=ses_abc123 hi")
        self.assertEqual(row["nativeId"], "ses_abc123")

    def test_attached_run_is_marked(self):
        row = rc.process_identity("opencode run --attach http://127.0.0.1:4096 --title=T hi")
        self.assertEqual(row["runTitle"], "T")
        self.assertTrue(row["attached"])

    def test_server_and_tui_have_no_title(self):
        self.assertNotIn("runTitle", rc.process_identity("opencode serve --stdio --port 0"))
        self.assertNotIn("runTitle", rc.process_identity("opencode --title T"))


class StandaloneRunMatchTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(dir=Path(__file__).parent)
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name) / "project"
        self.work.mkdir()
        bridge = self.bridge = rc.Bridge.__new__(rc.Bridge)
        bridge.lock = threading.RLock()
        bridge.closed = threading.Event()
        bridge.db = sqlite3.connect(":memory:", check_same_thread=False)
        self.addCleanup(bridge.db.close)
        bridge.db.execute("CREATE TABLE sessions(id TEXT PRIMARY KEY, value TEXT)")
        bridge.db.execute("CREATE TABLE project_roots(directory TEXT PRIMARY KEY, root TEXT)")
        bridge.session_links = rc.SessionLinks(Path(self.temp.name))
        bridge.process_sessions = {}
        bridge.legacy_projects = False
        bridge.default_account = "fixture"
        bridge.accounts = {"fixture": {}}
        bridge._apply_background_work = mock.Mock()
        bridge.remember_session_provenance = mock.Mock()
        bridge.log = mock.Mock()
        bridge.home = Path(self.temp.name)
        bridge.data_home = Path(self.temp.name) / "data"
        bridge.process_live, bridge.runtimes, bridge.background_work, bridge.pending = {}, {}, {}, {}
        store = bridge.data_home / "opencode"
        store.mkdir(parents=True)
        self.opencode = sqlite3.connect(str(store / "opencode.db"))
        self.addCleanup(self.opencode.close)
        self.opencode.execute("CREATE TABLE session_v2(id TEXT PRIMARY KEY, directory TEXT NOT NULL, title TEXT,"
                              " parent_id TEXT, time_created INTEGER NOT NULL, time_updated INTEGER NOT NULL,"
                              " time_archived INTEGER)")
        self.opencode.execute("CREATE TABLE message(id TEXT)")
        self.ps = rc.ProcessSnapshot()

    def add_session(self, sid, title="cook2-S32-03", directory=None, updated=STARTED + 60):
        with self.opencode:
            self.opencode.execute("INSERT INTO session_v2 VALUES (?,?,?,NULL,?,?,NULL)",
                                  (sid, str(directory or self.work), title, updated * 1000 - 5000, updated * 1000))

    def add_run(self, pid=500, command=COMMAND):
        self.ps[pid] = dict(ppid=1, started=STARTED, **rc.process_identity(command))
        # The private server child of a standalone run identifies no session.
        self.ps[pid + 1] = dict(ppid=pid, started=STARTED, **rc.process_identity("opencode serve --stdio --port 0"))

    def signals(self):
        with mock.patch.object(rc, "_alive", return_value=True), \
                mock.patch.object(rc, "process_cwd", return_value=str(self.work)):
            live = self.bridge._process_signals(self.ps, set(), {"fixture": []}, {}, {}, environments={})
        self.bridge.process_live = live
        return live

    def test_live_standalone_run_is_headless_running_and_protected_until_exit(self):
        self.add_session("ses_standalone1")
        self.add_session("ses_otherproject", directory=Path(self.temp.name))
        self.add_session("ses_beforestart", title="other", updated=STARTED - 600)
        self.add_run()
        live = self.signals()
        self.assertEqual(set(live), {"ses_standalone1"})
        self.assertEqual(live["ses_standalone1"]["liveKind"], "headless")
        self.assertEqual(live["ses_standalone1"]["state"], "running")
        session = {"id": "ses_standalone1", "backend": "opencode"}
        self.assertTrue(self.bridge.own_archive_protected(session))
        self.assertEqual(self.bridge.inactivity_local_reason(session), "running")
        # Remembered per (pid, start): the database is not read again.
        with mock.patch.object(self.bridge, "_opencode_run_candidates") as read:
            self.assertIn("ses_standalone1", self.signals())
            read.assert_not_called()
        # The process exits: the session is no longer live and the cache drops it.
        self.ps.clear()
        self.assertEqual(self.signals(), {})
        self.assertFalse(self.bridge.own_archive_protected(session))
        self.assertIsNone(self.bridge.inactivity_local_reason(session))
        self.assertEqual(self.bridge.opencode_run_matches, {})

    def test_pid_reuse_is_not_the_remembered_run(self):
        self.add_session("ses_standalone1")
        self.add_run()
        self.assertIn("ses_standalone1", self.signals())
        self.ps[500]["started"] = STARTED + 3600
        self.ps[501]["started"] = STARTED + 3600
        self.assertEqual(self.signals(), {})

    def test_same_title_twice_is_ambiguous_and_not_guessed(self):
        self.add_session("ses_candidate1")
        self.add_session("ses_candidate2")
        self.add_run()
        self.assertEqual(self.signals(), {})
        self.assertEqual(self.bridge.opencode_run_counts, {"ambiguous": 1})
        logged = [call.args for call in self.bridge.log.info.call_args_list]
        self.assertTrue(any(args[1] == "ambiguous" and args[3] == 2 for args in logged), logged)
        # Re-scans within the retry window do not re-read nor re-count.
        with mock.patch.object(self.bridge, "_opencode_run_candidates") as read:
            self.assertEqual(self.signals(), {})
            read.assert_not_called()
        self.assertEqual(self.bridge.opencode_run_counts, {"ambiguous": 1})

    def test_session_created_later_is_matched_on_retry(self):
        self.add_run()
        self.assertEqual(self.signals(), {})
        self.add_session("ses_latecomer")
        with mock.patch.object(rc.time, "monotonic", return_value=rc.time.monotonic() + 60):
            self.assertIn("ses_latecomer", self.signals())

    def test_explicit_session_id_wins_without_reading_the_database(self):
        self.add_session("ses_candidate1")
        self.add_run(command="opencode run --format json --session ses_explicit1 --title cook2-S32-03 go")
        with mock.patch.object(self.bridge, "_opencode_run_candidates") as read:
            live = self.signals()
            read.assert_not_called()
        self.assertEqual(set(live), {"ses_explicit1"})
        self.assertEqual(live["ses_explicit1"]["liveKind"], "headless")

    def test_attached_run_keeps_shared_server_behavior(self):
        self.add_session("ses_standalone1")
        self.add_run(command="opencode run --attach http://127.0.0.1:4096 --title cook2-S32-03 go")
        with mock.patch.object(self.bridge, "_opencode_run_candidates") as read:
            self.assertEqual(self.signals(), {})
            read.assert_not_called()

    def test_session_without_live_process_is_not_running(self):
        self.add_session("ses_standalone1")
        self.assertEqual(self.signals(), {})
        self.assertFalse(self.bridge.own_archive_protected({"id": "ses_standalone1", "backend": "opencode"}))

    def test_missing_database_is_unreadable_not_guessed(self):
        self.opencode.close()
        (self.bridge.data_home / "opencode" / "opencode.db").unlink()
        self.add_run()
        self.assertEqual(self.signals(), {})
        self.assertEqual(self.bridge.opencode_run_counts, {"unreadable": 1})


if __name__ == "__main__":
    unittest.main()
