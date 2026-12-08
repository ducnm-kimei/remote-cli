"""122: manual force archive stops only the exact session process, then archives."""
import contextlib
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
from pathlib import Path
from unittest import mock

from test_bridge import ROOT, rc


class ForceArchiveTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="fa-", dir=ROOT / "bridge")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        (self.home / ".claude" / "projects").mkdir(parents=True)
        self.processes = {}
        patch = mock.patch.object(rc, "process_snapshot", side_effect=lambda: self.processes)
        patch.start()
        self.addCleanup(patch.stop)
        self.addCleanup(self.temp.cleanup)
        self.bridge = rc.Bridge("fixture", state=self.work / "state", home=self.home,
                                alias_output="", binary=False, agy_binary=False)
        self.addCleanup(self.bridge.close)

    def session(self, live=False, backend="claude"):
        native = str(uuid.uuid4())
        sid = native if backend == "opencode" else self.bridge.default_account + ":" + native
        value = {"id": sid, "backend": backend, "title": "Fixture", "directory": str(self.work),
                 "createdAt": rc.now(), "updatedAt": rc.now(), "nativeId": native,
                 "origin": "app", "status": "busy" if live else "idle",
                 "state": "running" if live else "finished"}
        if backend == "claude":
            value["account"] = self.bridge.default_account
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("INSERT OR REPLACE INTO sessions VALUES (?,?)", (sid, rc.encode(value)))
        if live:
            self.bridge.process_live[sid] = {"status": "active", "state": "running",
                                             "liveOnTerminal": True, "liveKind": "interactive",
                                             "backend": backend}
        return sid, native

    def registry(self, pid, session_id, started, account=None):
        root = Path(self.bridge.accounts[account or self.bridge.default_account]["configDir"]) / "sessions"
        root.mkdir(parents=True, exist_ok=True)
        (root / (str(pid) + ".json")).write_text(rc.encode(
            {"pid": pid, "sessionId": session_id, "procStart": started, "status": "idle"}))

    def add_account(self, aid):
        config = self.work / ("cfg-" + aid)
        (config / "sessions").mkdir(parents=True)
        self.bridge.accounts[aid] = {"id": aid, "label": aid, "configDir": str(config),
                                     "createdBy": "test", "hidden": False, "isDefault": False}
        return config

    def spawn(self):
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(30)"])

        def reap():
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)

        self.addCleanup(reap)
        deadline = time.monotonic() + 5
        while rc.process_started(child.pid) is None and time.monotonic() < deadline:
            time.sleep(0.01)
        return child

    def flag(self, sid):
        with self.bridge.lock:
            return self.bridge.flag(sid)

    def test_force_requires_only_archived_and_true(self):
        sid, _ = self.session()
        for body in ({"archived": True, "force": True, "reason": "bulk"},
                     {"archived": False, "force": True},
                     {"archived": True, "force": False},
                     {"archived": True, "force": True, "takeover": {}}):
            with self.subTest(body=body), self.assertRaises(rc.ApiError) as error:
                self.bridge.archive(sid, body)
            self.assertEqual(error.exception.code, "invalid_request")

    def test_force_stops_registered_process_without_id_in_command_line(self):
        sid, native = self.session(live=True)
        child = self.spawn()
        started = rc.process_started(child.pid)
        self.registry(child.pid, native, started)
        self.processes = {child.pid: {"ppid": 1, "started": started, "backend": "claude",
                                      "headless": False}}
        result = self.bridge.force_archive(sid)
        child.wait(timeout=5)
        self.assertIsNotNone(child.returncode)
        self.assertNotIn("warning", result)
        flag = self.flag(sid)
        self.assertTrue(flag["archived"])
        self.assertEqual(flag["archivedBy"], "manual")
        self.assertIsNotNone(flag["forceClosedAt"])
        self.processes = {}
        self.assertFalse(self.bridge.session(sid)["liveOnTerminal"])

    def test_reused_pid_is_not_stopped(self):
        sid, native = self.session(live=True)
        child = self.spawn()
        started = rc.process_started(child.pid)
        self.registry(child.pid, native, started - 100)
        self.processes = {child.pid: {"ppid": 1, "started": started, "backend": "claude",
                                      "headless": False}}
        result = self.bridge.force_archive(sid)
        self.assertEqual(result["warning"], "process_not_identified")
        self.assertIsNone(child.poll())
        self.assertTrue(self.flag(sid)["archived"])

    def test_shared_process_is_not_stopped(self):
        sid, native = self.session(live=True)
        child = self.spawn()
        started = rc.process_started(child.pid)
        self.registry(child.pid, native, started)
        self.processes = {child.pid: {"ppid": 1, "started": started, "backend": "claude",
                                      "nativeId": native, "headless": False, "shared": True}}
        result = self.bridge.force_archive(sid)
        self.assertEqual(result["warning"], "process_not_identified")
        self.assertIsNone(child.poll())
        self.assertTrue(self.flag(sid)["archived"])

    def test_registry_pointing_to_other_session_wins_over_command_line(self):
        sid, native = self.session(live=True)
        child = self.spawn()
        started = rc.process_started(child.pid)
        self.registry(child.pid, str(uuid.uuid4()), started)
        self.processes = {child.pid: {"ppid": 1, "started": started, "backend": "claude",
                                      "nativeId": native, "headless": False}}
        result = self.bridge.force_archive(sid)
        self.assertEqual(result["warning"], "process_not_identified")
        self.assertIsNone(child.poll())
        self.assertTrue(self.flag(sid)["archived"])

    def test_registry_of_another_account_is_ignored(self):
        sid, native = self.session(live=True)
        self.add_account("other")
        child = self.spawn()
        started = rc.process_started(child.pid)
        self.registry(child.pid, native, started, account="other")
        self.processes = {child.pid: {"ppid": 1, "started": started, "backend": "claude",
                                      "nativeId": native, "headless": False}}
        result = self.bridge.force_archive(sid)
        self.assertEqual(result["warning"], "process_not_identified")
        self.assertIsNone(child.poll())
        self.assertTrue(self.flag(sid)["archived"])

    def test_unidentified_process_still_archives_with_warning(self):
        sid, _ = self.session(live=True)
        self.processes = {}
        result = self.bridge.force_archive(sid)
        self.assertEqual(result["warning"], "process_not_identified")
        self.assertTrue(self.flag(sid)["archived"])

    def test_pending_permission_is_rejected_and_queue_cancelled(self):
        sid, _ = self.session()
        ready = threading.Event()
        with self.bridge.lock:
            self.bridge.pending["r1"] = {
                "request": {"id": "r1", "sessionId": sid, "backend": "claude",
                            "tool": "Bash", "input": {}, "createdAt": rc.now()},
                "ready": ready,
            }
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute(
                "INSERT INTO terminal_queue (id,session,text,state,created) VALUES (?,?,?,'queued',?)",
                ("q1", sid, "queued text", rc.now()))
        self.bridge.force_archive(sid)
        self.assertTrue(ready.is_set())
        self.assertNotIn("r1", self.bridge.pending)
        self.assertEqual(self.bridge.terminal_queue.rows(sid), [])

    def test_forced_session_is_not_live_from_stale_state_but_new_process_restores(self):
        sid, native = self.session(live=True)
        self.processes = {}
        self.bridge.force_archive(sid)
        session = self.bridge.session(sid)
        self.assertTrue(session["archived"])
        self.assertEqual(session["state"], "idle")
        self.assertFalse(session["liveOnTerminal"])
        self.bridge.process_live[sid] = {"status": "active", "state": "running",
                                         "liveOnTerminal": True, "liveKind": "interactive",
                                         "backend": "claude"}
        self.processes = {424242: {"ppid": 1, "started": rc.process_started(424242) or 0,
                                   "backend": "claude", "nativeId": native, "headless": False}}
        restored = self.bridge.session(sid)
        self.assertNotIn(sid, self.bridge.force_closed)
        self.assertTrue(restored["archived"])

    def test_codex_force_uses_adapter_without_killing_the_app_server(self):
        sid = "cdx:" + str(uuid.uuid4())
        value = {"id": sid, "backend": "codex", "title": "Codex", "directory": str(self.work),
                 "createdAt": rc.now(), "updatedAt": rc.now(), "nativeId": sid[4:],
                 "origin": "app", "status": "idle", "state": "finished", "account": "codex"}
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("INSERT OR REPLACE INTO sessions VALUES (?,?)", (sid, rc.encode(value)))
        self.processes = {777: {"ppid": 1, "started": 1, "backend": "codex",
                                "nativeId": sid[4:], "headless": False, "server": True}}
        with mock.patch.object(self.bridge.codex, "checked", return_value=contextlib.nullcontext()), \
                mock.patch.object(self.bridge.codex, "session", return_value=dict(value)), \
                mock.patch.object(self.bridge.codex, "force_archive") as force:
            result = self.bridge.force_archive(sid)
        force.assert_called_once_with(sid)
        self.assertTrue(self.flag(sid)["archived"])
        self.assertNotIn("warning", result)


if __name__ == "__main__":
    unittest.main()
