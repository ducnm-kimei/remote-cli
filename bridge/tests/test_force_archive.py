"""122: manual force archive stops only the exact session process, then archives."""
import contextlib
import io
import itertools
import json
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
        # The new 167 worker must not discover a developer's native daemon from
        # these archive fixtures. Its HTTP/SSE contract has dedicated tests.
        patch = mock.patch.object(rc.OpenCodePermissions, "run", lambda worker: worker.bridge.closed.wait())
        patch.start()
        self.addCleanup(patch.stop)
        # Native API calls in this fixture must never reach a real daemon.
        patch = mock.patch.object(rc, "urlopen", side_effect=rc.HTTPError(
            "http://fixture", 404, "Fixture native session missing", {}, None))
        patch.start()
        self.addCleanup(patch.stop)
        self.addCleanup(self.temp.cleanup)
        # These unit tests exercise archive logic, not the permission socket API.
        # A local stand-in also lets them run in a sandbox without bind access.
        def permission_server(path, bridge):
            Path(path).touch(mode=0o600)
            return mock.Mock()
        patch = mock.patch.object(rc, "PermissionServer", side_effect=permission_server)
        patch.start()
        self.addCleanup(patch.stop)
        self.bridge = rc.Bridge("fixture", state=self.work / "state", home=self.home,
                                alias_output="", binary=False, agy_binary=False)
        self.addCleanup(self.bridge.close)

    def session(self, live=False, backend="claude"):
        native = str(uuid.uuid4())
        prefix = {"opencode": "ses_", "codex": "cdx:", "antigravity": "agy:",
                  "claude": self.bridge.default_account + ":"}[backend]
        sid = prefix + native
        if backend == "opencode":
            native = sid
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
        with self.bridge.lock:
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

    def test_force_cascades_across_backends_in_child_first_order(self):
        claude, _ = self.session()
        opencode, _ = self.session(backend="opencode")
        codex, _ = self.session(backend="codex")
        antigravity, _ = self.session(backend="antigravity")
        tree = (("claude", claude), ("opencode", opencode),
                ("codex", codex), ("antigravity", antigravity))
        for parent, child in zip(tree, tree[1:]):
            self.bridge.session_links.add(self.bridge.relation_key(*parent),
                                          self.bridge.relation_key(*child))
        with self.bridge.lock:
            codex_row = json.loads(self.bridge.db.execute("SELECT value FROM sessions WHERE id=?",
                                                          (codex,)).fetchone()[0])
        with mock.patch.object(self.bridge.codex, "session", return_value=codex_row), \
                mock.patch.object(self.bridge.codex, "force_archive") as close_codex, \
                mock.patch.object(self.bridge, "_force_archive_opencode", return_value=True) as close_opencode, \
                mock.patch.object(self.bridge, "_force_mark_archive", wraps=self.bridge._force_mark_archive) as mark:
            result = self.bridge.archive(claude, {"archived": True, "force": True})
        self.assertEqual([call.args[0] for call in mark.call_args_list],
                         [antigravity, codex, opencode, claude])
        close_codex.assert_called_once_with(codex)
        self.assertEqual(close_opencode.call_args.args[0]["id"], opencode)
        self.assertTrue(result["archived"])
        self.assertNotIn("errors", result)
        self.assertNotIn("warning", result)

    def test_force_archives_parent_with_missing_antigravity_descendant(self):
        parent, _ = self.session()
        children = ["agy:" + str(uuid.uuid4()) for _ in range(47)]
        self.bridge.session_links.add_many(
            (self.bridge.relation_key("claude", parent), self.bridge.relation_key("antigravity", child))
            for child in children)
        result = self.bridge.archive(parent, {"archived": True, "force": True})
        self.assertTrue(result["archived"])
        self.assertNotIn("errors", result)
        self.assertNotIn("warning", result)
        for child in children:
            self.assertTrue(self.flag(child)["archived"])
            with self.bridge.lock:
                self.assertIsNone(self.bridge.db.execute("SELECT 1 FROM sessions WHERE id=?", (child,)).fetchone())

    def test_force_continues_up_tree_when_native_child_cannot_be_stopped(self):
        parent, _ = self.session()
        child, _ = self.session(backend="antigravity")
        grandchild, _ = self.session(backend="codex")
        self.bridge.session_links.add(self.bridge.relation_key("claude", parent),
                                      self.bridge.relation_key("antigravity", child))
        self.bridge.session_links.add(self.bridge.relation_key("antigravity", child),
                                      self.bridge.relation_key("codex", grandchild))
        with mock.patch.object(self.bridge.codex, "session", side_effect=rc.codex_protocol_error()):
            result = self.bridge.archive(parent, {"archived": True, "force": True})
        self.assertTrue(result["archived"])
        self.assertEqual(result["errors"][0]["id"], grandchild)
        self.assertEqual(result["errors"][0]["code"], "codex_protocol_unsupported")
        self.assertEqual(result["warning"], "tree_close_incomplete")
        self.assertTrue(self.flag(child)["archived"])
        self.assertFalse(self.flag(grandchild).get("archived"))

    def test_force_archives_stale_codex_bridge_record_without_native_thread(self):
        sid, _ = self.session(backend="codex")
        missing = rc.ApiError(404, "session_not_found", "Missing native thread")
        with mock.patch.object(self.bridge.codex, "session", side_effect=missing), \
                mock.patch.object(self.bridge.codex, "force_archive") as close_codex:
            result = self.bridge.archive(sid, {"archived": True, "force": True})
        close_codex.assert_not_called()
        self.assertTrue(result["archived"])
        self.assertEqual(result["id"], sid)
        self.assertFalse(result["liveOnTerminal"])

    def test_manual_leaf_preserves_idle_terminal_and_runtime_for_each_backend(self):
        for backend in ("claude", "opencode", "codex", "antigravity"):
            with self.subTest(backend=backend):
                sid, native = self.session(backend=backend)
                child = self.spawn()
                runtime = mock.Mock(status="idle", stopping=False, process=None,
                                    turn_done=None, last_used=time.monotonic(), backend=backend)
                self.bridge.runtimes[sid] = runtime
                self.addCleanup(self.bridge.runtimes.pop, sid, None)
                with self.bridge.lock:
                    row = json.loads(self.bridge.db.execute(
                        "SELECT value FROM sessions WHERE id=?", (sid,)).fetchone()[0])
                with mock.patch.object(self.bridge.codex, "session", return_value=row), \
                        mock.patch.object(self.bridge.codex, "call", return_value={}), \
                        mock.patch.object(self.bridge, "_force_stop_external") as stop, \
                        mock.patch.object(self.bridge, "_stop_background_children") as background:
                    result = self.bridge.archive(sid, {"archived": True})
                self.assertTrue(result["archived"])
                self.assertNotIn("errors", result)
                self.assertIsNone(child.poll())
                runtime.stop.assert_not_called()
                stop.assert_not_called()
                background.assert_not_called()
                self.assertIsNone(self.flag(sid).get("forceClosedAt"))

    def test_manual_missing_leaf_is_archived_without_force_for_each_backend(self):
        for backend in ("claude", "opencode", "codex", "antigravity"):
            with self.subTest(backend=backend):
                sid, _ = self.session(backend=backend)
                self.bridge.session_links.observe(self.bridge.relation_key(backend, sid), False)
                with self.bridge.lock:
                    self.bridge.db.execute("DELETE FROM sessions WHERE id=?", (sid,))
                    self.bridge.db.commit()
                missing = rc.ApiError(404, "session_not_found", "Không tìm thấy phiên.")
                with mock.patch.object(self.bridge.codex, "session", side_effect=missing), \
                        mock.patch.object(self.bridge, "_force_stop_external") as stop:
                    result = self.bridge.archive(sid, {"archived": True})
                self.assertTrue(result["archived"])
                self.assertNotIn("errors", result)
                stop.assert_not_called()
                self.assertIsNone(self.flag(sid).get("forceClosedAt"))
                with mock.patch.object(self.bridge.codex, "session", side_effect=missing):
                    repeated = self.bridge.archive(sid, {"archived": True})
                self.assertTrue(repeated["archived"])

    def test_manual_archive_legacy_missing_children(self):
        # Real shape: two idle Claude roots retain 7 / 33 missing AGY edges.
        # IDs and titles are synthetic; no transcript content is retained.
        for count in (7, 33):
            with self.subTest(count=count):
                parent, _ = self.session()
                children = ["agy:" + str(uuid.uuid4()) for _ in range(count)]
                self.bridge.session_links.add_many(
                    (self.bridge.relation_key("claude", parent),
                     self.bridge.relation_key("antigravity", child)) for child in children)
                result = self.bridge.archive(parent, {"archived": True})
                self.assertTrue(result["archived"], result.get("errors"))
                self.assertNotIn("errors", result)
                for child in children:
                    self.assertTrue(self.flag(child)["archived"])

    def test_manual_tree_backend_matrix_including_terminal_and_waiting(self):
        backends = ("claude", "opencode", "codex", "antigravity")
        for kinds in itertools.product(backends, repeat=3):
            with self.subTest(backends=kinds):
                nodes = [self.session(backend=kind)[0] for kind in kinds]
                outside, _ = self.session()
                values = {}
                with self.bridge.lock:
                    for index, (kind, sid) in enumerate(zip(kinds, nodes)):
                        value = json.loads(self.bridge.db.execute(
                            "SELECT value FROM sessions WHERE id=?", (sid,)).fetchone()[0])
                        value["origin"] = "terminal"
                        if index:
                            value.update(state="waiting" if index == 2 else "running",
                                         status="active", liveOnTerminal=True)
                        values[sid] = value
                        self.bridge.db.execute("UPDATE sessions SET value=? WHERE id=?", (rc.encode(value), sid))
                    self.bridge.db.commit()
                for index in (0, 1):
                    self.bridge.session_links.add(self.bridge.relation_key(kinds[index], nodes[index]),
                                                  self.bridge.relation_key(kinds[index + 1], nodes[index + 1]))
                ready = threading.Event()
                self.bridge.pending["matrix"] = {"request": {"id": "matrix", "sessionId": nodes[2],
                    "backend": kinds[2], "tool": "Bash", "input": {}}, "ready": ready}
                def codex_session(sid, **kwargs):
                    return self.bridge.apply_flags(dict(values[sid]), restore=False)
                with mock.patch.object(self.bridge.codex, "session", side_effect=codex_session), \
                        mock.patch.object(self.bridge.codex, "force_archive"), \
                        mock.patch.object(self.bridge, "_force_archive_opencode", return_value=True), \
                        mock.patch.object(self.bridge, "_force_stop_external", return_value=False), \
                        mock.patch.object(self.bridge, "_force_mark_archive", wraps=self.bridge._force_mark_archive) as mark:
                    result = self.bridge.archive(nodes[0], {"archived": True})
                self.assertTrue(result["archived"], result.get("errors"))
                self.assertNotIn("errors", result)
                self.assertNotIn("warning", result)
                self.assertEqual([call.args[0] for call in mark.call_args_list], list(reversed(nodes)))
                self.assertTrue(ready.is_set())
                for sid in nodes:
                    self.assertTrue(self.flag(sid)["archived"])
                self.assertFalse(self.flag(outside).get("archived"))

    def test_manual_missing_descendant_for_each_backend(self):
        for backend in ("claude", "opencode", "codex", "antigravity"):
            with self.subTest(backend=backend):
                parent, _ = self.session()
                child, _ = self.session(backend=backend)
                with self.bridge.lock:
                    self.bridge.db.execute("DELETE FROM sessions WHERE id=?", (child,))
                    self.bridge.db.commit()
                self.bridge.session_links.add(self.bridge.relation_key("claude", parent),
                                              self.bridge.relation_key(backend, child))
                missing = rc.ApiError(404, "session_not_found", "Không tìm thấy phiên.")
                with mock.patch.object(self.bridge.codex, "session", side_effect=missing), \
                        mock.patch.object(self.bridge, "_force_archive_opencode", return_value=True):
                    result = self.bridge.archive(parent, {"archived": True})
                self.assertTrue(result["archived"], result.get("errors"))
                self.assertNotIn("errors", result)
                self.assertTrue(self.flag(child)["archived"])

    def test_cross_project_branch_and_unrelated_session_are_untouched(self):
        parent, _ = self.session()
        child, _ = self.session(backend="antigravity")
        grandchild, _ = self.session(backend="claude")
        unrelated, _ = self.session(backend="opencode")
        with self.bridge.lock:
            value = json.loads(self.bridge.db.execute("SELECT value FROM sessions WHERE id=?", (child,)).fetchone()[0])
            value["directory"] = "/fixture/project-b"
            # A sibling project rather than a directory within the parent's project.
            parent_value = json.loads(self.bridge.db.execute("SELECT value FROM sessions WHERE id=?", (parent,)).fetchone()[0])
            parent_value["directory"] = "/fixture/project-a"
            for sid, row in ((parent, parent_value), (child, value)):
                self.bridge.db.execute("UPDATE sessions SET value=? WHERE id=?", (rc.encode(row), sid))
            self.bridge.db.commit()
        self.bridge.session_links.add(self.bridge.relation_key("claude", parent),
                                      self.bridge.relation_key("antigravity", child))
        self.bridge.session_links.add(self.bridge.relation_key("antigravity", child),
                                      self.bridge.relation_key("claude", grandchild))
        result = self.bridge.archive(parent, {"archived": True})
        self.assertTrue(result["archived"])
        self.assertEqual({row["id"] for row in result["errors"]}, {child, grandchild})
        self.assertTrue(all(row["code"] == "child_outside_project" for row in result["errors"]))
        for sid in (child, grandchild, unrelated):
            self.assertFalse(self.flag(sid).get("archived"))

    def test_child_process_warning_keeps_archived_success_and_identity(self):
        parent, _ = self.session()
        child, _ = self.session(backend="antigravity")
        self.bridge.session_links.add(self.bridge.relation_key("claude", parent),
                                      self.bridge.relation_key("antigravity", child))
        with mock.patch.object(self.bridge, "_force_stop_external", side_effect=lambda row, **kwargs: row["id"] == child):
            result = self.bridge.archive(parent, {"archived": True})
        self.assertTrue(result["archived"])
        self.assertTrue(self.flag(child)["archived"])
        self.assertNotIn("errors", result)
        self.assertEqual(result["warnings"][0]["id"], child)
        self.assertEqual(result["warnings"][0]["code"], "process_not_identified")

    def test_archive_codex_does_not_require_conversation_history(self):
        sid, native = self.session(backend="codex")
        thread = {"id": native, "cwd": str(self.work), "createdAt": 1797000000,
                  "updatedAt": 1797000100, "status": {"type": "idle"}, "source": "vscode"}
        def call(method, params):
            if method == "thread/read":
                return {"thread": thread}
            if method == "thread/archive":
                return {}
            raise rc.codex_protocol_error()
        with mock.patch.object(self.bridge.codex, "call", side_effect=call) as rpc:
            result = self.bridge.archive(sid, {"archived": True})
        self.assertTrue(result["archived"])
        self.assertTrue(self.flag(sid)["archived"])
        self.assertEqual({call.args[0] for call in rpc.call_args_list}, {"thread/read", "thread/archive"})

    def test_force_child_failure_has_exact_identity_and_reason(self):
        parent, _ = self.session()
        child, _ = self.session(backend="codex")
        self.bridge.session_links.add(self.bridge.relation_key("claude", parent),
                                      self.bridge.relation_key("codex", child))
        with mock.patch.object(self.bridge.codex, "session", side_effect=rc.codex_protocol_error()):
            result = self.bridge.archive(parent, {"archived": True, "force": True})
        self.assertTrue(result["archived"])
        self.assertEqual(result["errors"][0]["id"], child)
        self.assertEqual(result["errors"][0]["backend"], "codex")
        self.assertEqual(result["errors"][0]["code"], "codex_protocol_unsupported")
        self.assertIn("Codex", result["errors"][0]["message"])
        self.assertFalse(self.flag(child).get("archived"))

    def test_force_archives_native_opencode_v1_and_v2(self):
        sid = "ses_" + uuid.uuid4().hex
        for v2 in (False, True):
            with self.subTest(v2=v2):
                calls = []
                archived = False

                def request(req, timeout):
                    nonlocal archived
                    calls.append(req)
                    if isinstance(req, str):
                        if v2 and "/api/" not in req:
                            raise rc.HTTPError(req, 404, "not found", {}, None)
                        row = {"id": sid, "directory": str(self.work)}
                        if v2:
                            row = {"data": dict(row, archived=archived)}
                        elif archived:
                            row["time"] = {"archived": 1}
                        return io.BytesIO(json.dumps(row).encode())
                    if req.get_method() == "PATCH":
                        body = json.loads(req.data)
                        archived = body.get("archived") is True if v2 else body["time"]["archived"] > 0
                    return io.BytesIO(b"{}")

                with mock.patch.object(rc, "urlopen", side_effect=request):
                    self.assertTrue(self.bridge._force_archive_opencode({"id": sid}))
                interrupt = calls[-3]
                self.assertEqual(interrupt.get_method(), "POST")
                self.assertIn("/interrupt?" if v2 else "/abort?", interrupt.full_url)

    def opencode_api(self, ids, v2):
        rows = {sid: {"id": sid, "directory": str(self.work), "archived": False,
                      "time": {"archived": 0}} for sid in ids}
        mutations = []

        def request(req, timeout):
            url = rc.urlsplit(req if isinstance(req, str) else req.full_url)
            method = "GET" if isinstance(req, str) else req.get_method()
            if v2 and not url.path.startswith("/api/"):
                raise rc.HTTPError(url.geturl(), 404, "Fixture v2 only", {}, None)
            prefix = "/api/session/" if v2 else "/session/"
            self.assertTrue(url.path.startswith(prefix), url.path)
            sid, *action = url.path[len(prefix):].split("/")
            self.assertIn(sid, rows)
            location = "location[directory]" if v2 else "directory"
            self.assertEqual(rc.parse_qs(url.query).get(location), [str(self.work)])
            if method == "PATCH":
                body = json.loads(req.data)
                if v2:
                    self.assertEqual(body, {"archived": True})
                    rows[sid]["archived"] = True
                else:
                    self.assertEqual(set(body), {"time"})
                    self.assertGreater(body["time"]["archived"], 0)
                    rows[sid]["time"] = body["time"]
                mutations.append((method, sid))
            elif method == "POST":
                self.assertEqual(action, ["interrupt" if v2 else "abort"])
                mutations.append((method, sid))
            else:
                self.assertEqual(method, "GET")
                self.assertEqual(action, [])
            return io.BytesIO(json.dumps({"data": rows[sid]} if v2 else rows[sid]).encode())

        return request, rows, mutations

    def test_manual_opencode_leaf_archives_native_once_and_survives_refresh(self):
        for v2 in (False, True):
            with self.subTest(v2=v2):
                sid, _ = self.session(backend="opencode")
                request, rows, mutations = self.opencode_api([sid], v2)
                with mock.patch.object(rc, "urlopen", side_effect=request):
                    result = self.bridge.archive(sid, {"archived": True})
                    self.assertTrue(result["archived"])
                    self.assertNotIn("warning", result)
                    self.assertEqual(mutations, [("PATCH", sid)])
                    self.assertTrue(rows[sid]["archived"] if v2 else rows[sid]["time"]["archived"])
                    prefix = "/api" if v2 else ""
                    location = "location[directory]" if v2 else "directory"
                    url = "http://fixture" + prefix + "/session/" + sid + "?" + rc.urlencode({
                        location: str(self.work)})
                    with rc.urlopen(url, timeout=2) as response:
                        native = json.load(response)
                    native = native.get("data", native)
                    self.assertTrue(native["archived"] if v2 else native["time"]["archived"])
                    self.bridge.remember_opencode_session(native)
                    self.bridge.refresh_snapshot(force=True)
                    self.assertTrue(self.flag(sid)["archived"])
                    self.assertTrue(self.bridge.archive(sid, {"archived": True})["archived"])
                    self.assertEqual(mutations, [("PATCH", sid)])
                    self.assertEqual(self.flag(sid)["archivedBy"], "manual")
                    self.assertIsNone(self.flag(sid).get("forceClosedAt"))
                    restored = self.bridge.archive(sid, {"archived": False})
                    self.assertFalse(restored["archived"])
                    self.assertIsNotNone(self.flag(sid)["restoreHold"])
                    self.assertEqual(mutations, [("PATCH", sid)])

    def test_manual_opencode_tree_archives_native_nodes_once_without_touching_unrelated(self):
        for v2 in (False, True):
            with self.subTest(v2=v2):
                parent, child, outside = [self.session(backend="opencode")[0] for _ in range(3)]
                self.bridge.session_links.add("opencode:" + parent, "opencode:" + child)
                request, rows, mutations = self.opencode_api([parent, child, outside], v2)
                with mock.patch.object(rc, "urlopen", side_effect=request):
                    result = self.bridge.archive(parent, {"archived": True})
                self.assertTrue(result["archived"])
                self.assertNotIn("warning", result)
                self.assertEqual(mutations, [("POST", child), ("PATCH", child),
                                             ("POST", parent), ("PATCH", parent)])
                for sid in (parent, child):
                    self.assertTrue(self.flag(sid)["archived"])
                    self.assertIsNotNone(self.flag(sid)["forceClosedAt"])
                self.assertFalse(self.flag(outside).get("archived"))
                self.assertFalse(rows[outside]["archived"])
                self.assertEqual(rows[outside]["time"]["archived"], 0)

    def test_manual_opencode_leaf_native_unavailable_preserves_local_fallback_and_restore(self):
        sid, _ = self.session(backend="opencode")
        result = self.bridge.archive(sid, {"archived": True})
        self.assertTrue(result["archived"])
        self.assertEqual(result["warning"], "native_archive_unconfirmed")
        self.assertEqual(result["warnings"][0]["id"], sid)
        self.assertEqual(self.flag(sid)["archivedBy"], "manual")
        self.assertIsNone(self.flag(sid).get("forceClosedAt"))
        self.assertFalse(self.bridge.archive(sid, {"archived": False})["archived"])


if __name__ == "__main__":
    unittest.main()
