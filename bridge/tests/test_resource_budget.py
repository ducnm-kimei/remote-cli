import json
from pathlib import Path
import tempfile
import threading
import time
from types import SimpleNamespace
import unittest
from unittest import mock

from test_bridge import rc


class ResourceBudgetTest(unittest.TestCase):
    def test_detail_cache_is_invalidated_by_session_event(self):
        bridge = object.__new__(rc.Bridge)
        bridge.lock = threading.RLock()
        bridge.closed = threading.Event()
        bridge.bus = rc.EventBus()
        bridge.scan_at = time.monotonic()
        bridge.detail_cache = {}
        bridge.detail_seen = {}
        bridge.session_id = lambda sid: sid
        bridge.view_session = mock.Mock()
        bridge.refresh_snapshot = mock.Mock()
        bridge.inspect_session = mock.Mock()
        bridge._session = mock.Mock(side_effect=[{"status": "idle"}, {"status": "busy"}, {"status": "idle"}])

        self.assertEqual(bridge.session_detail("fixture"), {"status": "idle"})
        self.assertEqual(bridge.session_detail("fixture"), {"status": "idle"})
        bridge.inspect_session.assert_not_called()
        bridge.view_session.assert_called_once()
        bridge.bus.emit("session.status", "fixture", {"status": "busy"})
        self.assertEqual(bridge.session_detail("fixture"), {"status": "busy"})
        self.assertEqual(bridge.session_detail("fixture", refresh=True), {"status": "idle"})
        bridge.inspect_session.assert_called_once_with("fixture", force=True)

    def test_expired_watches_do_not_evict_hidden_workers(self):
        bridge = object.__new__(rc.Bridge)
        bridge.worker_lock = threading.RLock()
        bridge.worker_watch = {"old": 1, "fresh": 800, "hidden": 1}
        bridge.worker_cards_cache = {"old": ["old"], "hidden": ["hidden"]}
        bridge.background_work = {"hidden": {"count": 1}}
        bridge._prune_worker_watch(900)
        self.assertEqual(set(bridge.worker_watch), {"fresh", "hidden"})
        self.assertEqual(list(bridge.worker_cards_cache), ["hidden"])

    def test_new_worker_event_invalidates_an_empty_card_cache(self):
        with tempfile.TemporaryDirectory() as directory:
            bridge = object.__new__(rc.Bridge)
            bridge.lock = threading.RLock()
            bridge.worker_lock = threading.RLock()
            bridge.bus = rc.EventBus()
            bridge.worker_watch = {"fixture": time.monotonic()}
            bridge.worker_cards_cache = {}
            bridge.worker_fingerprints = {}
            bridge.session_links = SimpleNamespace(database=Path(directory) / "relations.sqlite3")
            bridge.worker_cards = mock.Mock(return_value=[])

            bridge.publish_workers()
            bridge.publish_workers()
            bridge.worker_cards.assert_called_once()
            bridge.bus.emit("session.created", "worker", {})
            bridge.publish_workers()
            self.assertEqual(bridge.worker_cards.call_count, 2)

    def test_watcher_keeps_new_transcripts_when_the_file_cache_is_full(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            old = root / "ses_old.json"
            old.write_text("{}")
            watcher = object.__new__(rc.LiveSessionWatcher)
            watcher.MAX_FILES = 1
            watcher.state = {}
            spec = {"kind": "opencode", "backend": "opencode", "match": watcher._opencode_match}
            watcher.known = {}
            watcher._visit(spec, root, 0, True, [])
            current = root / "ses_new.json"
            current.write_text("{}")
            changes = []
            watcher._visit(spec, root, 0, False, changes)
            self.assertIn(current, [path for path, _ in changes])
            self.assertEqual(list(watcher.state["opencode"]["files"]), [str(current)])

    def test_watchdog_stops_only_managed_turns_that_have_stalled(self):
        def runtime(sid, last_used):
            value = SimpleNamespace(sid=sid, backend="claude", status="busy", stopping=False,
                                    last_used=last_used, stop=mock.Mock())
            value.finish = mock.Mock(side_effect=lambda **_: setattr(value, "status", "idle"))
            return value

        bridge = object.__new__(rc.Bridge)
        bridge.lock = threading.RLock()
        bridge.bus = mock.Mock()
        bridge.log = mock.Mock()
        bridge.cli_stuck_seconds = 30
        bridge.watchdog_stopped = 0
        now = time.monotonic()
        old = runtime("old", now - 60)
        awaiting = runtime("waiting", now - 60)
        fresh = runtime("fresh", now)
        bridge.runtimes = {row.sid: row for row in (old, awaiting, fresh)}
        bridge.pending = {"permission": {"request": {"sessionId": awaiting.sid}}}

        bridge._stop_stuck_turns()

        old.stop.assert_called_once_with(interrupt=True)
        self.assertEqual(old.status, "idle")
        awaiting.stop.assert_not_called()
        fresh.stop.assert_not_called()
        self.assertEqual(bridge.watchdog_stopped, 1)

    def test_orphan_cleanup_requires_matching_pid_creation_time_and_parent(self):
        with tempfile.TemporaryDirectory() as directory:
            bridge = object.__new__(rc.Bridge)
            bridge.watchdog_path = Path(directory) / "cli-watchdog.json"
            bridge.watchdog_path.write_text(json.dumps({"bridgePid": 100, "children": {"101": 50, "102": 51, "103": 52}}))
            bridge.watchdog_stopped = 0
            bridge.log = mock.Mock()
            processes = {101: {"backend": "claude", "ppid": 1, "started": 50},
                         102: {"backend": "claude", "ppid": 1, "started": 90},
                         103: {"backend": "antigravity", "ppid": 42, "started": 52}}

            def signal_process(pid, signal):
                if pid == 100:
                    raise ProcessLookupError()

            with mock.patch.object(rc, "process_snapshot", return_value=processes), \
                    mock.patch.object(rc, "process_started", return_value=50), \
                    mock.patch.object(rc.os, "kill", side_effect=signal_process) as kill:
                bridge._recover_watchdog_children()
            self.assertEqual(kill.call_args_list, [mock.call(100, 0), mock.call(101, rc.signal.SIGTERM)])
            self.assertEqual(bridge.watchdog_stopped, 1)
