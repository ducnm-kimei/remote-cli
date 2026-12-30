"""098/099 contracts: fake native API, no credentials or real transcripts."""
import base64
import hashlib
import json
import os
from pathlib import Path
import sys
import time
import threading
import unittest
import uuid
from unittest import mock

import test_bridge as shared

rc = shared.rc
SCHEMA = b'{"fixture":"codex-v2-0.161.0"}\n'


class CodexSessionsTest(unittest.TestCase):
    request = shared.BridgeTest.request

    def setUp(self):
        # Reuse the existing hermetic HTTP/SQLite fixture; no actual CLI is probed.
        shared.BridgeTest.setUp(self)
        fake = self.work / "codex"
        fake.write_text((shared.ROOT / "bridge/tests/fake_codex.py").read_text().replace(
            "#!/usr/bin/env python3", "#!" + sys.executable, 1))
        fake.chmod(0o700)
        self.bridge.codex_binary = str(fake)
        self.surveyed_protocols = dict(rc.CODEX_PROTOCOLS)
        self.schema = mock.patch.object(rc, "CODEX_PROTOCOLS", {
            hashlib.sha256(SCHEMA).hexdigest(): rc.CODEX_PROTOCOL})
        self.schema.start()
        # Sanitize ownership discovery rather than inspecting the developer's processes.
        self.processes = rc.ProcessSnapshot({123: {"ppid": 1, "started": 1}})
        self.process_patch = mock.patch.object(rc, "process_snapshot", side_effect=lambda: self.processes)
        self.process_patch.start()
        self.channel = self.bridge.bus.subscribe()

    def tearDown(self):
        shared.BridgeTest.tearDown(self)
        self.process_patch.stop()
        self.schema.stop()

    def create(self):
        code, value = self.request("POST", "/sessions", {"backend": "codex", "directory": str(self.work)})
        self.assertEqual(code, 201, value)
        return value["id"]

    def native_thread(self, source="exec", turns=None, cwd=None, age_seconds=600):
        self.assertIsNone(self.bridge.codex.rpc, "Seed native threads before starting the fixture server")
        native = str(uuid.uuid4())
        at = int(time.time()) - age_seconds
        path = self.state / "codex-fixture.json"
        threads = json.loads(path.read_text()) if path.exists() else {}
        threads[native] = {"id": native, "cwd": cwd or str(self.work), "createdAt": at, "updatedAt": at,
            "status": {"type": "idle"}, "preview": "Generated fixture", "name": None, "source": source,
            "model": "fixture-model", "archived": False, "turns": turns if turns is not None else [
                {"id": "native-turn", "status": "completed", "startedAt": at - 1, "completedAt": at,
                 "items": [{"id": "native-answer", "type": "agentMessage", "text": "Fixture answer", "phase": "final_answer"}]}]}
        path.write_text(json.dumps(threads))
        return "cdx:" + native

    def test_relation_reads_native_metadata_without_history_or_local_cache_assumptions(self):
        idle = self.native_thread()
        active = self.native_thread()
        fixture_path = self.state / "codex-fixture.json"
        threads = json.loads(fixture_path.read_text())
        threads[active[4:]]["status"] = {"type": "active", "activeFlags": []}
        fixture_path.write_text(json.dumps(threads))
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("INSERT INTO sessions VALUES (?,?)", (active, json.dumps({
                "id": active, "nativeId": active[4:], "backend": "codex", "state": "finished", "status": "idle"})))
            self.bridge.db.execute("INSERT INTO session_flags(id,archived) VALUES (?,1)", (active,))
        with mock.patch.object(self.bridge, "inspect_session", side_effect=AssertionError("inspect")), \
                mock.patch.object(rc, "process_snapshot", side_effect=AssertionError("ps")) as ps:
            self.assertIs(self.bridge.relation_closed(self.bridge.relation_key("codex", idle), seen=True), False)
            self.assertIs(self.bridge.relation_closed(self.bridge.relation_key("codex", active), seen=True), False)
            missing = self.bridge.relation_key("codex", "cdx:" + str(uuid.uuid4()))
            self.assertIs(self.bridge.relation_closed(missing, seen=True), True)
            self.assertIsNone(self.bridge.relation_closed(missing, seen=False))
            ps.assert_not_called()
        reads = [row for row in self.audit() if row.get("method") == "thread/read"]
        self.assertEqual(len(reads), 4)
        self.assertTrue(all(row["params"]["includeTurns"] is False for row in reads))
        self.assertFalse(any(row.get("method") in ("thread/resume", "thread/turns/list", "thread/items/list", "turn/start")
                             for row in self.audit()))
        with self.bridge.lock:
            self.assertIsNone(self.bridge.db.execute("SELECT 1 FROM sessions WHERE id=?", (idle,)).fetchone())

    def prompt(self, sid, text="answer", pid=None, **extra):
        return self.request("POST", "/sessions/" + sid + "/prompt", {"id": pid or str(uuid.uuid4()), "text": text, **extra})

    def done(self, sid):
        return shared.wait_for(lambda: self.bridge.runtimes[sid].turn_done.is_set(), timeout=5,
                               description="fake Codex turn completion")

    def audit(self):
        path = self.state / "codex-audit.jsonl"
        if not path.exists():
            return []
        lines = path.read_text().splitlines(keepends=True)
        return [json.loads(line) for line in lines if line.endswith("\n")]

    def test_http_force_codex_idle_leaf_archives_native_and_bridge(self):
        sid = self.native_thread(source="cli", age_seconds=0)
        code, value = self.request("PATCH", "/sessions/" + sid, {"archived": True, "force": True})
        self.assertEqual(code, 200, value)
        self.assertTrue(value["archived"])
        self.assertNotIn("warning", value)
        with self.bridge.lock:
            flag = self.bridge.flag(sid)
        self.assertEqual(flag["archivedBy"], "manual")
        self.assertIsNotNone(flag["forceClosedAt"])
        archives = [row for row in self.audit() if row.get("method") == "thread/archive"]
        self.assertEqual([row["params"]["threadId"] for row in archives], [sid[4:]])

    def test_http_archive_parent_cascades_into_real_codex_adapter(self):
        child = self.native_thread(source="cli", age_seconds=0)
        parent = self.bridge.create({"backend": "claude", "directory": str(self.work)})["id"]
        self.bridge.session_links.add(self.bridge.relation_key("claude", parent),
                                      self.bridge.relation_key("codex", child))
        # Ordinary manual archive of a recorded tree also closes its children.
        code, value = self.request("PATCH", "/sessions/" + parent, {"archived": True})
        self.assertEqual(code, 200, value)
        self.assertTrue(value["archived"])
        self.assertNotIn("warning", value)
        self.assertNotIn("errors", value)
        with self.bridge.lock:
            self.assertTrue(self.bridge.flag(child)["archived"])
            self.assertIsNotNone(self.bridge.flag(child)["forceClosedAt"])
        self.assertEqual([row["params"]["threadId"] for row in self.audit()
                          if row.get("method") == "thread/archive"], [child[4:]])

    def test_http_force_codex_busy_interrupt_and_wait_are_outside_database_lock(self):
        sid = self.create()
        self.assertEqual(self.prompt(sid, "hold")[0], 202)
        shared.wait_for(lambda: self.bridge.runtimes[sid].items, description="busy Codex turn")
        code, error = self.request("PATCH", "/sessions/" + sid, {"archived": True})
        self.assertEqual((code, error["error"]["code"]), (409, "session_busy"))
        runtime = self.bridge.runtimes[sid]
        original_call, original_wait = self.bridge.codex.call, runtime.turn_done.wait

        def call(method, *args, **kwargs):
            if method in ("turn/interrupt", "thread/archive"):
                self.assertFalse(self.bridge.lock._is_owned(), method)
            return original_call(method, *args, **kwargs)

        def wait(*args, **kwargs):
            self.assertFalse(self.bridge.lock._is_owned(), "turn completion wait")
            return original_wait(*args, **kwargs)

        with mock.patch.object(self.bridge.codex, "call", side_effect=call), mock.patch.object(
                runtime.turn_done, "wait", side_effect=wait):
            code, value = self.request("PATCH", "/sessions/" + sid, {"archived": True, "force": True})
        self.assertEqual(code, 200, value)
        self.assertTrue(value["archived"])
        self.assertNotIn(sid, self.bridge.runtimes)
        self.assertEqual(sum(row.get("method") == "turn/interrupt" for row in self.audit()), 1)

    def test_http_force_codex_pending_permission_is_cancelled_exactly_once(self):
        sid = self.create()
        self.assertEqual(self.prompt(sid, "approval")[0], 202)
        shared.wait_for(self.bridge.permissions, description="Codex permission before archive")
        request = self.bridge.permissions()[0]
        code, error = self.request("PATCH", "/sessions/" + sid, {"archived": True})
        self.assertEqual((code, error["error"]["code"]), (409, "session_busy"))
        self.assertEqual(self.bridge.permissions(), [request])
        code, value = self.request("PATCH", "/sessions/" + sid, {"archived": True, "force": True})
        self.assertEqual(code, 200, value)
        self.assertTrue(value["archived"])
        self.assertEqual(self.bridge.permissions(), [])
        replies = [row for row in self.audit() if row.get("id") == "server-approval"]
        self.assertEqual([row["result"] for row in replies], [{"decision": "cancel"}])

    def test_http_codex_foreign_writer_requires_force_and_only_stops_exact_session(self):
        sid = self.native_thread(source="cli", age_seconds=0)
        self.processes[777] = {"ppid": 1, "started": 10, "backend": "codex", "nativeId": sid[4:],
                               "headless": False, "cwd": str(self.work)}
        self.processes[778] = dict(self.processes[777], nativeId=str(uuid.uuid4()))
        with mock.patch.object(rc, "stop_session_cli_process", return_value=False) as stop:
            code, error = self.request("PATCH", "/sessions/" + sid, {"archived": True})
            self.assertEqual((code, error["error"]["code"]), (409, "session_busy"))
            stop.assert_not_called()
            self.assertFalse(any(row.get("method") == "thread/archive" for row in self.audit()))
            code, value = self.request("PATCH", "/sessions/" + sid, {"archived": True, "force": True})
        self.assertEqual(code, 200, value)
        self.assertTrue(value["archived"])
        self.assertEqual(value["warning"], "process_not_identified")
        stop.assert_called_once_with(777, 10)

    def test_http_force_codex_rpc_allows_database_reads_and_keeps_upgrade_busy(self):
        # This barrier tests manual close, not the independent inactivity timer.
        sid = self.native_thread(source="cli", age_seconds=0)
        entered, release = threading.Event(), threading.Event()
        result, failures = [], []
        original_call = self.bridge.codex.call

        def call(method, *args, **kwargs):
            if method == "thread/archive":
                self.assertFalse(self.bridge.lock._is_owned())
                entered.set()
                if not release.wait(3):
                    raise AssertionError("Archive RPC barrier was not released")
            return original_call(method, *args, **kwargs)

        def archive():
            try:
                result.append(self.request("PATCH", "/sessions/" + sid, {"archived": True, "force": True}))
            except BaseException as error:
                failures.append(error)

        with mock.patch.object(self.bridge.codex, "call", side_effect=call):
            thread = threading.Thread(target=archive)
            thread.start()
            try:
                self.assertTrue(entered.wait(2))
                acquired = self.bridge.lock.acquire(timeout=1)
                self.assertTrue(acquired, "Archive RPC blocked Bridge.lock")
                if acquired:
                    try:
                        self.assertEqual(self.bridge.db.execute("SELECT 1").fetchone(), (1,))
                        self.assertFalse(self.bridge.prepare_upgrade())
                    finally:
                        self.bridge.lock.release()
            finally:
                release.set()
                thread.join(5)
            self.assertFalse(thread.is_alive())
        self.assertEqual(failures, [])
        self.assertEqual(result[0][0], 200, result)
        self.assertEqual(self.bridge.mutations_in_flight, 0)
        self.assertTrue(self.bridge.prepare_upgrade())

    def test_discovery_handshake_schema_and_capability_gates(self):
        info = self.bridge.codex.info(False)
        self.assertFalse(info["setupOnly"])
        caps = info["capabilities"]
        for key in ("sessions", "history", "prompt", "interrupt", "resume", "stream", "permissions", "models",
                    "rename", "delete", "imageInput", "archive", "complete"):
            self.assertTrue(caps[key])
        for key in ("agents", "handoff", "diskCleanup"):
            self.assertFalse(caps[key])
        self.assertEqual(caps["permissionMode"], "interactive")
        self.assertTrue(caps["permissionAutomation"])
        shared.wait_for(lambda: len(self.audit()) >= 2, description="initialized notification persisted by fake")
        frames = self.audit()
        self.assertEqual([row["method"] for row in frames[:2]], ["initialize", "initialized"])
        self.assertFalse(frames[0]["params"]["capabilities"]["experimentalApi"])
        self.assertNotIn("codexHome", json.dumps(info))

    def test_paginated_list_and_history_completion_order_is_stable(self):
        ids = [self.create() for _ in range(5)]
        for sid in ids[:3]:
            self.assertEqual(self.prompt(sid)[0], 202)
            self.done(sid)
        rows, cursor = self.bridge.session_page("codex", limit=2, order="assistant_response")
        seen = [row["id"] for row in rows]
        while cursor:
            rows, cursor = self.bridge.session_page("codex", limit=2, before=cursor, order="assistant_response")
            seen += [row["id"] for row in rows]
        self.assertTrue(set(seen).issubset(ids))
        self.assertEqual(len(seen), 2)
        self.assertIsNone(cursor)
        sid = ids[0]
        before = self.request("GET", "/sessions/" + sid)[1]["lastAssistantResponseAt"]
        self.assertEqual(self.prompt(sid, "hold")[0], 202)
        shared.wait_for(lambda: len(self.bridge.runtimes[sid].items) == 2)
        midturn = self.request("GET", "/sessions/" + sid)[1]
        self.assertEqual(midturn["lastAssistantResponseAt"], before)
        self.assertFalse(self.bridge.runtimes[sid].turn_done.is_set())
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/interrupt", {})[0], 200)
        code, history = self.request("GET", "/sessions/" + sid + "/messages?limit=2")
        self.assertEqual(code, 200)
        self.assertEqual(len(history), 2)
        self.assertTrue(history[-1]["interrupted"])
        older = self.request("GET", "/sessions/" + sid + "/messages?limit=2&before=" + history[0]["id"])[1]
        self.assertEqual(len(older), 2)
        self.assertTrue(set(row["id"] for row in older).isdisjoint(row["id"] for row in history))
        self.assertTrue(any(row["method"] == "thread/items/list" and row["params"]["cursor"] for row in self.audit() if "method" in row))
        self.assertTrue(all("exec" in row["params"]["sourceKinds"] for row in self.audit() if row.get("method") == "thread/list"))

    def test_compact_completion_keeps_streamed_answer_and_status_available(self):
        sid = self.create()
        for view in ("summary", "notLoaded"):
            with self.subTest(view=view):
                self.assertEqual(self.prompt(sid, view)[0], 202)
                self.done(sid)
                self.assertFalse(self.bridge.codex.unsupported)
                runtime = self.bridge.runtimes[sid]
                self.assertTrue(runtime.successful_completion)
                messages = [message for _, message in runtime.items.values()]
                self.assertFalse(any(message["interrupted"] for message in messages))
                self.assertEqual(sum(message["turnComplete"] for message in messages), 1)
                self.assertEqual(self.request("GET", "/sessions?backend=codex")[0], 200)

    def test_stream_tool_deltas_idempotency_interrupt_and_exact_resume(self):
        sid = self.create()
        pid = str(uuid.uuid4())
        self.assertEqual(self.prompt(sid, "hold", pid)[0], 202)
        shared.wait_for(lambda: len(self.bridge.runtimes[sid].items) == 2)
        with self.bridge.lock:
            self.assertFalse(self.bridge.runtimes[sid].turn_done.is_set())
        duplicate = self.prompt(sid, "hold", pid)[1]
        self.assertTrue(duplicate["duplicate"])
        self.assertEqual(self.prompt(sid, "different", pid)[0], 409)
        self.assertEqual(self.prompt(sid)[0], 409)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/interrupt", {})[0], 200)
        frames = []
        while not self.channel.empty():
            frames.append(self.channel.get_nowait())
        self.assertTrue(any(frame["type"] == "part.delta" for frame in frames))
        self.assertTrue(any(frame["type"] == "part.updated" and frame["data"]["part"].get("output") == "fixture output" for frame in frames))
        self.assertFalse(any(frame["type"] == "message.completed" and frame["data"].get("turnComplete") for frame in frames))
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)
        native = sid[4:]
        self.assertTrue(all(row["params"]["threadId"] == native for row in self.audit() if row.get("method") in ("thread/resume", "turn/start", "turn/interrupt")))
        starts = [row for row in self.audit() if row.get("method") == "turn/start"]
        self.assertEqual(len(starts), 2)
        for row in starts:
            self.assertEqual(row["params"]["approvalPolicy"], "untrusted")
            self.assertEqual(row["params"]["approvalsReviewer"], "user")
            self.assertEqual(row["params"]["sandboxPolicy"], {
                "type": "workspaceWrite", "networkAccess": False, "writableRoots": [],
                "excludeTmpdirEnvVar": True, "excludeSlashTmp": True})

    def test_created_and_resumed_threads_can_write_inside_their_workspace(self):
        sid = self.create()
        marker = self.work / "codex-workspace-fixture"
        for _ in range(2):
            self.assertEqual(self.prompt(sid, "write-workspace")[0], 202)
            self.done(sid)
            self.assertEqual(marker.read_text(), "written by fixture")
            marker.unlink()
        frames = [r for r in self.audit() if r.get("method") in ("thread/start", "thread/resume")]
        self.assertEqual([r["method"] for r in frames], ["thread/start", "thread/resume", "thread/resume"])
        for frame in frames:
            self.assertEqual(frame["params"]["cwd"], str(self.work))
            self.assertEqual(frame["params"]["sandbox"], "workspace-write")

    def test_missing_thread_does_not_block_a_new_session_before_its_first_turn(self):
        (self.state / "codex-mode.txt").write_text("lazy-rollout")
        missing = "cdx:" + str(uuid.uuid4())
        status, error = self.request("GET", "/sessions/" + missing + "/messages")
        self.assertEqual(status, 404)
        self.assertEqual(error["error"]["code"], "session_not_found")
        self.assertFalse(self.bridge.codex.unsupported)

        sid = self.create()
        self.processes[456] = {"ppid": 1, "backend": "codex", "nativeId": None, "cwd": str(self.work)}
        self.assertEqual(self.request("GET", "/sessions/" + sid)[0], 200)
        self.assertEqual(self.request("GET", "/sessions/" + sid + "/messages"), (200, []))
        for _ in range(2):
            self.assertEqual(self.prompt(sid)[0], 202)
            self.done(sid)
        self.assertFalse(any(row.get("method") == "thread/resume" for row in self.audit()))
        self.assertTrue(self.request("GET", "/sessions/" + sid + "/messages")[1])

    def test_read_only_server_allows_chat_and_explains_a_blocked_write(self):
        (self.state / "codex-mode.txt").write_text("read-only")
        sid = self.create()
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)
        self.assertEqual(self.prompt(sid, "write-workspace")[0], 202)
        self.done(sid)
        event = next(r for r in shared.wait_frames(self.channel, lambda rows: any(
            r["type"] == "session.error" for r in rows)) if r["type"] == "session.error")
        self.assertEqual(event["data"]["code"], "codex_workspace_policy")
        self.assertIn("giới hạn quyền ghi", event["data"]["message"])
        self.assertNotIn("private fixture", event["data"]["message"])
        self.assertFalse((self.work / "codex-workspace-fixture").exists())
        for row in self.audit():
            if row.get("method") == "turn/start":
                self.assertEqual(row["params"]["sandboxPolicy"], {"type": "readOnly", "networkAccess": False})

    def test_managed_requirements_can_restrict_the_workspace_to_read_only(self):
        (self.state / "codex-mode.txt").write_text("managed-read-only")
        self.create()
        start = next(r for r in self.audit() if r.get("method") == "thread/start")
        self.assertEqual(start["params"]["sandbox"], "read-only")

    def test_verified_sandbox_never_exceeds_the_request(self):
        (self.state / "codex-mode.txt").write_text("read-only-promoted")
        error = self.request("POST", "/sessions", {"backend": "codex", "directory": str(self.work)})
        self.assertEqual(error[0], 502)
        self.assertFalse(any(row.get("method") == "turn/start" for row in self.audit()))

    def test_expanded_workspace_policy_is_rejected(self):
        sid = self.create()
        thread = self.bridge.codex.call("thread/read", {"threadId": sid[4:]})["thread"]
        response = {"thread": thread, "approvalPolicy": "untrusted", "approvalsReviewer": "user"}
        checked = {"cwd": str(self.work), "sandbox": "workspace-write"}
        policy = {"type": "workspaceWrite", "writableRoots": [], "networkAccess": False,
                  "excludeTmpdirEnvVar": True, "excludeSlashTmp": True}
        escaped = self.work / "outside"
        escaped.symlink_to(self.work.parent, target_is_directory=True)
        for change in ({"writableRoots": [str(self.work.parent)]}, {"writableRoots": [str(escaped)]},
                       {"networkAccess": True}, {"excludeSlashTmp": False}, {"excludeTmpdirEnvVar": False}):
            with self.subTest(change=change), self.bridge.lock:
                with self.assertRaises(rc.ApiError) as error:
                    self.bridge.codex.verify_safe(dict(response, sandbox=dict(policy, **change)), checked)
                self.assertEqual(error.exception.code, "codex_protocol_unsupported")
    def test_terminal_live_idle_is_read_only_then_resumes_after_exit(self):
        sid = self.create()
        self.processes[456] = {"ppid": 1, "started": 1, "backend": "codex", "nativeId": sid[4:], "headless": False}
        self.assertEqual(self.request("GET", "/sessions/" + sid + "/messages")[0], 200)
        value = self.request("GET", "/sessions/" + sid)[1]
        self.assertTrue(value["liveOnTerminal"])
        for confirm in (False, True):
            code, error = self.prompt(sid, confirmActive=confirm)
            self.assertEqual(code, 409)
            self.assertEqual(error["error"]["code"], "terminal_busy")
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/interrupt", {})[0], 409)
        self.assertFalse(any(row.get("method") == "thread/resume" for row in self.audit()))
        del self.processes[456]
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)

    def test_ambiguous_process_probe_failure_and_two_bridge_lease_block_writes(self):
        sid = self.create()
        # PID 456 may exist on the host. Model a writer with unknown cwd
        # and no rollout without consulting that unrelated process.
        self.processes[456] = {"ppid": 1, "backend": "codex", "nativeId": None,
                               "headless": True, "cwd": None, "rollouts": set()}
        with mock.patch.object(rc, "_alive", return_value=True), mock.patch.object(rc, "process_open_files", return_value=[]):
            self.assertEqual(self.prompt(sid)[0], 409)
        del self.processes[456]
        self.processes.available = False
        self.assertEqual(self.prompt(sid)[0], 503)
        self.processes.available = True
        lease = (self.state / (sid.replace(":", "-") + ".lock")).open("a")
        try:
            rc.fcntl.flock(lease, rc.fcntl.LOCK_EX | rc.fcntl.LOCK_NB)
            self.assertEqual(self.prompt(sid)[0], 409)
        finally:
            lease.close()
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)

    def test_restart_preserves_native_history_receipts_and_completion_metadata(self):
        sid = self.create()
        pid = str(uuid.uuid4())
        self.prompt(sid, pid=pid)
        self.done(sid)
        initial = self.request("GET", "/sessions/" + sid)[1]
        self.bridge.close()
        self.bridge = rc.Bridge(self.password, state=self.state, projects=self.work / "projects", binary=False,
            agy_binary=False, codex_binary=str(self.work / "codex"), auto_archive_minutes=0)
        shared.lock_database(self)
        self.server.bridge = self.bridge
        restored = self.request("GET", "/sessions/" + sid)[1]
        self.assertEqual(restored["lastAssistantResponseId"], initial["lastAssistantResponseId"])
        self.assertEqual(restored["lastAssistantResponseAt"], initial["lastAssistantResponseAt"])
        self.assertTrue(self.prompt(sid, pid=pid)[1]["duplicate"])
        self.assertTrue(self.request("GET", "/sessions/" + sid + "/messages")[1])
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)
        self.assertEqual([row["params"]["threadId"] for row in self.audit() if row.get("method") == "thread/resume"], [sid[4:], sid[4:]])

    def test_restart_midturn_does_not_replay_the_prompt_or_promote_partial_text(self):
        sid, pid = self.create(), str(uuid.uuid4())
        self.prompt(sid, "hold", pid)
        shared.wait_for(lambda: len(self.bridge.runtimes[sid].items) == 2)
        self.bridge.close()
        self.bridge = rc.Bridge(self.password, state=self.state, projects=self.work / "projects", binary=False,
            agy_binary=False, codex_binary=str(self.work / "codex"), auto_archive_minutes=0)
        shared.lock_database(self)
        self.server.bridge = self.bridge
        restored = self.request("GET", "/sessions/" + sid)[1]
        self.assertNotIn("lastAssistantResponseAt", restored)
        self.assertTrue(self.prompt(sid, "hold", pid)[1]["duplicate"])
        self.assertEqual(self.request("GET", "/sessions/" + sid + "/messages")[0], 200)
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)
        self.assertEqual(len([row for row in self.audit() if row.get("method") == "turn/start"]), 2)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/view", {})[0], 200)

    def approval(self, sid, text="approval"):
        self.assertEqual(self.prompt(sid, text)[0], 202)
        shared.wait_for(lambda: self.bridge.permissions(), timeout=5, description="Codex approval in app")
        pending = self.request("GET", "/permissions")[1]
        self.assertEqual(len(pending), 1)
        return pending[0]

    def test_permission_approval_and_rejection_use_exact_native_request_id(self):
        sid = self.create()
        for decision, expected in (("once", "accept"), ("reject", "decline")):
            request = self.approval(sid)
            self.assertEqual(request["backend"], "codex")
            self.assertEqual(request["sessionId"], sid)
            self.assertEqual(request["input"]["command"], "git status")
            self.assertFalse(request["input"]["requiresManualApproval"])
            self.assertEqual(self.bridge.runtimes[sid].state, "waiting")
            path = "/permissions/" + request["id"] + "/reply"
            self.assertEqual(self.request("POST", path, {"decision": "always"})[0], 400)
            self.assertEqual(self.request("POST", path, {"decision": decision})[0], 200)
            self.done(sid)
            self.assertEqual([row["result"] for row in self.audit() if row.get("id") == "server-approval"][-1],
                             {"decision": expected})
            self.assertEqual(self.request("POST", path, {"decision": decision})[0], 404)
            self.assertEqual(self.bridge.permissions(), [])
        frames = shared.wait_frames(self.channel, lambda frames: sum(row["type"] == "permission.resolved" for row in frames) == 2)
        self.assertEqual(sum(row["type"] == "permission.requested" for row in frames), 2)

    def test_file_and_additional_permissions_ask_and_reply_without_amendments(self):
        sid = self.create()
        for text in ("file-approval", "permissions"):
            request = self.approval(sid, text)
            self.assertEqual(request["input"]["requiresManualApproval"], text == "permissions")
            self.assertEqual(self.request("POST", "/permissions/" + request["id"] + "/reply", {"decision": "once"})[0], 200)
            self.done(sid)
        results = [row["result"] for row in self.audit() if row.get("id") == "server-approval"]
        self.assertEqual(results, [{"decision": "accept"}, {"permissions": {"network": {"enabled": True}}, "scope": "turn"}])

    def test_outside_workspace_file_requests_require_an_explicit_reply(self):
        sid = self.create()
        self.bridge.set_automation(sid, {"autoAccess": True})
        for decision, expected in (("once", "accept"), ("reject", "decline")):
            request = self.approval(sid, "outside-file")
            self.assertTrue(request["input"]["requiresManualApproval"])
            self.bridge.sweep_automation()
            self.assertEqual(self.bridge.permissions(), [request])
            self.assertEqual(self.request("POST", "/permissions/" + request["id"] + "/reply",
                                          {"decision": decision})[0], 200)
            self.done(sid)
            self.assertEqual([r["result"]["decision"] for r in self.audit()
                              if r.get("id") == "server-approval"][-1], expected)

    def test_unparsed_commands_and_terminal_input_are_marked_for_manual_review(self):
        sid = self.create()
        for text in ("unsafe-approval", "stdin-approval"):
            request = self.approval(sid, text)
            self.assertTrue(request["input"]["requiresManualApproval"])
            self.assertEqual(request["input"]["supportedReplies"], ["once", "reject"])
            self.request("POST", "/permissions/" + request["id"] + "/reply", {"decision": "reject"})
            self.done(sid)

    def test_permission_timeout_interrupt_and_disconnect_clear_pending_requests(self):
        sid = self.create()
        request = self.approval(sid)
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/interrupt", {})[0], 200)
        self.assertEqual(self.bridge.permissions(), [])
        self.assertEqual(self.request("POST", "/permissions/" + request["id"] + "/reply", {"decision": "once"})[0], 404)
        self.bridge.permission_seconds = 0
        self.approval(sid)
        self.done(sid)
        self.assertEqual(self.bridge.permissions(), [])
        self.assertEqual([row["result"] for row in self.audit() if row.get("id") == "server-approval"][-1], {"decision": "decline"})
        self.bridge.permission_seconds = 30
        self.approval(sid)
        self.bridge.codex.rpc.invalidate()
        self.done(sid)
        self.assertEqual(self.bridge.permissions(), [])

    def test_discovery_requests_never_obtain_permission(self):
        self.bridge.codex.connect()
        params = {"threadId": str(uuid.uuid4()), "turnId": "history", "itemId": "item"}
        self.bridge.codex.request({"id": "server-approval", "method": "item/commandExecution/requestApproval", "params": params})
        shared.wait_for(lambda: any(row.get("id") == "server-approval" for row in self.audit()), timeout=5)
        self.assertEqual(self.bridge.permissions(), [])
        self.assertEqual(self.audit()[-1]["result"], {"decision": "decline"})

    def test_native_models_images_rename_archive_restore_and_confirmed_delete(self):
        sid = self.create()
        code, models = self.request("GET", "/models?backend=codex")
        self.assertEqual(code, 200)
        self.assertEqual([row["model"] for row in models], ["fixture-model", "fixture-text"])
        self.assertEqual(self.prompt(sid, model="unknown")[0], 400)
        image_bytes = b"\x89PNG\r\n\x1a\nfixture image"
        token = base64.urlsafe_b64encode(("codex:" + sid).encode()).decode().rstrip("=")
        root = self.work / ".remotecli-attachments" / token
        root.mkdir(parents=True)
        path = root / "fixture.png"
        path.write_bytes(image_bytes)
        image = {"path": str(path), "mime": "image/png"}
        pid = str(uuid.uuid4())
        self.assertEqual(self.prompt(sid, "", pid, model="fixture-model", attachments=[image])[0], 202)
        self.done(sid)
        sent = next(row["params"] for row in self.audit() if row.get("method") == "turn/start")
        self.assertEqual(sent["model"], "fixture-model")
        self.assertEqual(sent["input"], [{"type": "image", "url": "data:image/png;base64," + base64.b64encode(image_bytes).decode()}])
        self.assertTrue(self.prompt(sid, "", pid, model="fixture-model", attachments=[image])[1]["duplicate"])
        path.write_bytes(image_bytes + b"changed")
        self.assertEqual(self.prompt(sid, "", pid, model="fixture-model", attachments=[image])[0], 409)
        self.assertEqual(self.prompt(sid, "", model="fixture-text", attachments=[image])[0], 400)
        self.assertEqual(self.prompt(sid, "Describe", model="fixture-model", attachments=[image])[0], 202)
        self.done(sid)
        history = self.request("GET", "/sessions/" + sid + "/messages")[1]
        self.assertNotIn("data:image", json.dumps(history))
        self.assertTrue(any("Ảnh đính kèm" in part.get("text", "") for row in history for part in row["parts"]))
        for message in history:
            ids = [part["id"] for part in message["parts"]]
            self.assertEqual(len(ids), len(set(ids)))
        self.assertEqual(self.request("PATCH", "/sessions/" + sid, {"title": "Tên phiên mới"})[1]["title"], "Tên phiên mới")
        self.assertTrue(self.request("PATCH", "/sessions/" + sid, {"archived": True})[1]["archived"])
        self.assertEqual(self.request("GET", "/sessions?backend=codex")[1], [])
        self.assertEqual(self.request("GET", "/sessions?backend=codex&archived=1")[1][0]["id"], sid)
        self.assertFalse(self.request("PATCH", "/sessions/" + sid, {"archived": False})[1]["archived"])
        self.assertEqual(self.request("DELETE", "/sessions/" + sid, {})[1]["error"]["code"], "confirmation_required")
        self.assertEqual(self.request("DELETE", "/sessions/" + sid, {"confirmed": True})[0], 200)
        self.assertEqual(self.request("GET", "/sessions?backend=codex&archived=1")[1], [])
        self.assertTrue(any(row.get("method") == "thread/delete" and row["params"]["threadId"] == sid[4:] for row in self.audit()))

    def test_text_only_catalog_disables_images_with_reason(self):
        (self.state / "codex-mode.txt").write_text("text-models")
        caps = self.bridge.codex.info(False)["capabilities"]
        self.assertFalse(caps["imageInput"])
        self.assertIn("văn bản", caps["imageInputReason"])
        self.assertTrue(caps["models"])

    def test_create_title_and_model_are_persisted_by_the_native_api(self):
        code, value = self.request("POST", "/sessions", {"backend": "codex", "directory": str(self.work),
            "title": "Fixture named session", "model": "fixture-text"})
        self.assertEqual(code, 201, value)
        restored = self.request("GET", "/sessions/" + value["id"])[1]
        self.assertEqual(restored["title"], "Fixture named session")
        self.assertEqual(restored["model"], "fixture-text")
        self.assertEqual(self.request("POST", "/sessions", {"backend": "codex", "directory": str(self.work),
            "model": "unlisted"})[0], 400)

    def test_restart_clears_waiting_permissions_without_replaying_or_leaving_the_session_busy(self):
        sid = self.create()
        request = self.approval(sid)
        self.assertEqual(self.request("GET", "/sessions/" + sid)[1]["state"], "waiting")
        self.bridge.close()
        self.bridge = rc.Bridge(self.password, state=self.state, projects=self.work / "projects", binary=False,
            agy_binary=False, codex_binary=str(self.work / "codex"), auto_archive_minutes=0)
        shared.lock_database(self)
        self.server.bridge = self.bridge
        value = self.request("GET", "/sessions/" + sid)[1]
        self.assertNotIn(value["state"], ("running", "waiting"))
        self.assertEqual(self.bridge.permissions(), [])
        self.assertEqual(self.request("POST", "/permissions/" + request["id"] + "/reply", {"decision": "once"})[0], 404)
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)

    def test_app_completion_stays_open_and_manual_native_archive_restores_on_next_prompt(self):
        sid = self.create()
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)
        value = self.request("GET", "/sessions/" + sid)[1]
        self.assertEqual(value["origin"], "app")
        self.assertFalse(value["autoArchiveEligible"])
        self.assertEqual(value["state"], "finished")
        code, error = self.request("PATCH", "/sessions/" + sid,
            {"archived": True, "reason": "completed", "expectedUpdatedAt": value["updatedAt"]})
        self.assertEqual((code, error["error"]["code"]), (409, "session_not_automated"))
        self.assertFalse(self.request("GET", "/sessions/" + sid)[1]["archived"])
        self.assertFalse(any(row.get("method") == "thread/archive" for row in self.audit()))
        # Not archived the moment it completes; the inactivity policy takes it later.
        with self.bridge.lock:
            self.assertEqual(self.bridge.codex.archive_inactive(), 0)
        code, archived = self.request("PATCH", "/sessions/" + sid, {"archived": True})
        self.assertEqual(code, 200, archived)
        self.assertTrue(archived["archived"])
        self.assertEqual(archived["archivedBy"], "manual")
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)
        self.assertFalse(self.request("GET", "/sessions/" + sid)[1]["archived"])
        methods = [row.get("method") for row in self.audit()]
        self.assertIn("thread/archive", methods)
        self.assertIn("thread/unarchive", methods)

    def test_only_explicit_exec_source_is_eligible_for_native_completion(self):
        sources = ("exec", "cli", "vscode", "appServer", "unknown", None, {"custom": "exec"})
        sessions = [(source, self.native_thread(source)) for source in sources]
        for source, sid in sessions:
            with self.subTest(source=source):
                value = self.request("GET", "/sessions/" + sid)[1]
                self.assertEqual(value["state"], "finished")
                self.assertEqual(value["autoArchiveEligible"], source == "exec")
                code, result = self.request("PATCH", "/sessions/" + sid,
                    {"archived": True, "reason": "completed", "expectedUpdatedAt": value["updatedAt"]})
                self.assertEqual(code, 200 if source == "exec" else 409, result)
                if source != "exec":
                    self.assertEqual(result["error"]["code"], "session_not_automated")

    def test_generated_completion_survives_restart_and_app_resume_keeps_session_open(self):
        sid = self.native_thread()
        self.assertTrue(self.request("GET", "/sessions/" + sid)[1]["autoArchiveEligible"])
        self.bridge.close()
        self.bridge = rc.Bridge(self.password, state=self.state, projects=self.work / "projects", binary=False,
            agy_binary=False, codex_binary=str(self.work / "codex"), auto_archive_minutes=0)
        shared.lock_database(self)
        self.server.bridge = self.bridge
        value = self.request("GET", "/sessions/" + sid)[1]
        self.assertTrue(value["autoArchiveEligible"])
        code, archived = self.request("PATCH", "/sessions/" + sid,
            {"archived": True, "reason": "completed", "expectedUpdatedAt": value["updatedAt"]})
        self.assertEqual(code, 200, archived)
        with self.bridge.lock:
            self.assertEqual(self.bridge.flag(sid)["archiveReason"], "completed")
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)
        value = self.request("GET", "/sessions/" + sid)[1]
        self.assertFalse(value["archived"])
        self.assertFalse(value["autoArchiveEligible"])
        code, error = self.request("PATCH", "/sessions/" + sid,
            {"archived": True, "reason": "completed", "expectedUpdatedAt": value["updatedAt"]})
        self.assertEqual((code, error["error"]["code"]), (409, "session_not_automated"))
        self.assertIn("thread/unarchive", [row.get("method") for row in self.audit()])

    def test_old_success_cannot_archive_a_failed_or_unfinished_latest_native_turn(self):
        at = int(time.time()) - 600
        previous = {"id": "previous", "status": "completed", "startedAt": at - 2, "completedAt": at - 1,
            "items": [{"id": "previous-answer", "type": "agentMessage", "text": "Old success", "phase": "final_answer"}]}
        cases = [(status, "final_answer") for status in ("failed", "interrupted", "inProgress")]
        cases += [("completed", "commentary")]
        sessions = []
        for status, phase in cases:
            current = {"id": "latest", "status": status, "startedAt": at, "completedAt": at + 1,
                "items": [{"id": "latest-answer", "type": "agentMessage", "text": "Partial", "phase": phase}]}
            sessions.append((status, phase, self.native_thread(turns=[previous, current])))
        for status, phase, sid in sessions:
            with self.subTest(status=status, phase=phase):
                value = self.request("GET", "/sessions/" + sid)[1]
                self.assertTrue(value["autoArchiveEligible"])
                self.assertNotEqual(value["state"], "finished")
                self.assertEqual(value["lastAssistantResponseId"], "previous-answer")
                code, error = self.request("PATCH", "/sessions/" + sid,
                    {"archived": True, "reason": "completed", "expectedUpdatedAt": value["updatedAt"]})
                self.assertEqual((code, error["error"]["code"]), (409, "completion_changed"))
        with self.bridge.lock, mock.patch.object(rc.time, "time", return_value=time.time() + 3600):
            self.bridge.auto_archive_minutes = 1
            # Failed, interrupted and abandoned turns are inactive after the window.
            self.assertEqual(self.bridge.codex.archive_inactive(), len(sessions))

    def test_pending_approval_blocks_idle_archive_even_after_the_idle_window(self):
        sid = self.create()
        request = self.approval(sid)
        with self.bridge.lock, mock.patch.object(rc.time, "time", return_value=time.time() + 3600):
            self.bridge.auto_archive_minutes = 1
            self.assertEqual(self.bridge.codex.archive_inactive(), 0)
        self.request("POST", "/permissions/" + request["id"] + "/reply", {"decision": "reject"})
        self.done(sid)

    def test_terminal_and_waiting_sessions_block_mutations(self):
        sid = self.create()
        self.processes[456] = {"ppid": 1, "backend": "codex", "nativeId": sid[4:]}
        for method, body in (("PATCH", {"title": "new"}), ("PATCH", {"archived": True}), ("DELETE", {"confirmed": True})):
            self.assertEqual(self.request(method, "/sessions/" + sid, body)[0], 409)
        del self.processes[456]
        request = self.approval(sid)
        for method, body in (("PATCH", {"title": "new"}), ("PATCH", {"archived": True}), ("DELETE", {"confirmed": True})):
            self.assertEqual(self.request(method, "/sessions/" + sid, body)[0], 409)
        self.request("POST", "/permissions/" + request["id"] + "/reply", {"decision": "reject"})
        self.done(sid)

    def test_approval_cannot_grant_after_a_terminal_writer_appears(self):
        sid = self.create()
        request = self.approval(sid)
        self.processes[456] = {"ppid": 1, "backend": "codex", "nativeId": sid[4:]}
        self.assertEqual(self.request("POST", "/permissions/" + request["id"] + "/reply", {"decision": "once"})[0], 409)
        self.assertTrue(self.bridge.permissions())
        self.assertEqual(self.request("POST", "/permissions/" + request["id"] + "/reply", {"decision": "reject"})[0], 200)
        self.done(sid)
        self.assertEqual([row["result"] for row in self.audit() if row.get("id") == "server-approval"][-1], {"decision": "decline"})

    def test_inactive_archive_obeys_view_restore_pending_terminal_and_dry_run_guards(self):
        sid = self.native_thread()
        self.assertTrue(self.request("GET", "/sessions/" + sid)[1]["autoArchiveEligible"])
        self.bridge.auto_archive_minutes = 1
        future = time.time() + 600
        with self.bridge.lock, mock.patch.object(rc.time, "time", return_value=future):
            self.processes.available = False
            self.assertEqual(self.bridge.codex.archive_inactive(), 0)
            self.processes.available = True
            self.processes[456] = {"ppid": 1, "backend": "codex", "nativeId": sid[4:]}
            self.assertEqual(self.bridge.codex.archive_inactive(), 0)
            del self.processes[456]
            self.bridge.view_session(sid)
            self.assertEqual(self.bridge.codex.archive_inactive(), 0)
            self.bridge.db.execute("UPDATE session_flags SET viewed_at=0 WHERE id=?", (sid,))
            self.bridge.db.commit()
            self.bridge.auto_archive_dry_run = True
            self.assertEqual(self.bridge.codex.archive_inactive(), 1)
            self.assertFalse(self.bridge.flag(sid).get("archived"))
            self.bridge.auto_archive_dry_run = False
            self.assertEqual(self.bridge.codex.archive_inactive(), 1)
            self.assertTrue(self.bridge.flag(sid)["archived"])
            self.bridge.set_archive(sid, False, time.time() - 600, manual=True)
            self.assertEqual(self.bridge.codex.archive_inactive(), 0)
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)
        self.assertTrue(self.bridge.runtimes[sid].successful_completion)

    def test_slow_relation_check_during_idle_archive_keeps_the_bridge_responsive(self):
        sid = self.native_thread()
        self.assertEqual(self.request("GET", "/sessions/" + sid)[0], 200)
        with self.bridge.lock:
            self.bridge.db.execute("UPDATE session_flags SET viewed_at=0")
            self.bridge.db.commit()
        self.bridge.auto_archive_minutes = 1
        entered, release, result = threading.Event(), threading.Event(), []

        def slow(session, except_opened=None):
            entered.set()
            self.assertTrue(release.wait(10))
            return False

        with mock.patch.object(self.bridge, "relation_protected", side_effect=slow):
            worker = threading.Thread(target=lambda: result.append(self.bridge.codex.archive_inactive()))
            worker.start()
            try:
                self.assertTrue(entered.wait(5))
                free = self.bridge.lock.acquire(timeout=1)
                if free:
                    self.bridge.lock.release()
                self.assertTrue(free, "Bridge.lock is held during a relation check")
                started = time.monotonic()
                code, info = self.request("GET", "/info?auth=false")
                self.assertEqual(code, 200)
                self.assertFalse(info.get("stale"))
                self.assertLess(time.monotonic() - started, 2)
                # A second pass (manual refresh) joins nothing and never queues up.
                self.assertEqual(self.bridge.codex.archive_inactive(), 0)
            finally:
                release.set()
                worker.join(10)
        self.assertEqual(result, [1])
        with self.bridge.lock:
            self.assertTrue(self.bridge.flag(sid)["archived"])

    def test_activity_during_the_unlocked_check_cancels_idle_archive(self):
        def view(sid):
            self.bridge.view_session(sid)

        def pending(sid):
            with self.bridge.lock:
                self.bridge.pending["fixture"] = {"request": {"sessionId": sid}}

        def busy(sid):
            with self.bridge.lock:
                self.bridge.process_live[sid] = {"liveKind": "headless"}

        cases = [(change, self.native_thread()) for change in (view, pending, busy)]
        self.bridge.auto_archive_minutes = 1
        for change, sid in cases:
            with self.subTest(change=change.__name__):
                self.assertEqual(self.request("GET", "/sessions/" + sid)[0], 200)
                with self.bridge.lock:
                    self.bridge.db.execute("DELETE FROM sessions WHERE id!=?", (sid,))
                    self.bridge.db.execute("UPDATE session_flags SET viewed_at=0")
                    self.bridge.db.commit()
                checks = []

                def check(session, except_opened=None):
                    checks.append(session["id"])
                    if len(checks) == 2:  # The last check before the archive decision.
                        change(sid)
                    return False

                try:
                    with mock.patch.object(self.bridge, "relation_protected", side_effect=check):
                        self.assertEqual(self.bridge.codex.archive_inactive(), 0)
                finally:
                    with self.bridge.lock:
                        self.bridge.pending.pop("fixture", None)
                        self.bridge.process_live.pop(sid, None)
                self.assertEqual(checks, [sid, sid])
                with self.bridge.lock:
                    self.assertFalse(self.bridge.flag(sid).get("archived"))
        self.assertFalse(any(row.get("method") == "thread/archive" for row in self.audit()))

    def test_active_older_session_is_in_first_page_once_without_promoting_it(self):
        ids = [self.create() for _ in range(5)]
        oldest = sorted(ids)[-1]
        self.prompt(oldest, "hold")
        shared.wait_for(lambda: len(self.bridge.runtimes[oldest].items) == 2)
        first, cursor = self.bridge.session_page("codex", limit=2, order="assistant_response")
        # One window ordered by latest activity, with the running thread and no next page.
        self.assertIsNone(cursor)
        seen = [row["id"] for row in first]
        self.assertEqual(seen.count(oldest), 1)
        self.assertEqual(len(seen), len(set(seen)))
        self.assertIn(len(seen), (2, 3))
        self.assertEqual(self.request("POST", "/sessions/" + oldest + "/interrupt", {})[0], 200)

    def test_unknown_request_and_malformed_frame_disable_only_codex(self):
        sid = self.create()
        self.prompt(sid, "unknown-request")
        self.done(sid)
        self.assertTrue(self.bridge.codex.unsupported)
        self.assertEqual(self.request("GET", "/sessions?backend=claude")[0], 200)
        self.assertEqual(self.request("GET", "/sessions?backend=codex")[0], 502)

    def test_malformed_frame_never_completes_a_response(self):
        sid = self.create()
        self.prompt(sid, "malformed")
        self.done(sid)
        self.assertTrue(self.bridge.codex.unsupported)
        self.assertEqual(self.bridge.runtimes[sid].state, "stopped")
        with self.bridge.lock:
            value = json.loads(self.bridge.db.execute("SELECT value FROM sessions WHERE id=?", (sid,)).fetchone()[0])
        self.assertNotIn("lastAssistantResponseAt", value)

    def test_schema_mismatch_fails_before_handshake_or_prompt(self):
        with mock.patch.object(rc, "CODEX_PROTOCOLS", {"0" * 64: "app-server-v2-unknown"}):
            code, error = self.request("POST", "/sessions", {"backend": "codex", "directory": str(self.work)})
        self.assertEqual(code, 502)
        self.assertEqual(error["error"]["code"], "codex_protocol_unsupported")
        self.assertFalse((self.state / "codex-audit.jsonl").exists())

    def test_handshake_missing_field_blocks_thread_start(self):
        (self.state / "codex-mode.txt").write_text("handshake")
        self.assertEqual(self.request("POST", "/sessions", {"backend": "codex", "directory": str(self.work)})[0], 502)
        self.assertFalse(any(row.get("method") == "thread/start" for row in self.audit()))

    def test_boolean_rpc_id_is_rejected(self):
        (self.state / "codex-mode.txt").write_text("boolean-id")
        self.assertEqual(self.request("POST", "/sessions", {"backend": "codex", "directory": str(self.work)})[0], 502)
        self.assertFalse(any(row.get("method") == "thread/start" for row in self.audit()))

    def test_unrecognized_turn_start_status_disables_control(self):
        sid = self.create()
        self.prompt(sid, "bad-start")
        self.done(sid)
        self.assertTrue(self.bridge.codex.unsupported)
        self.assertFalse(self.bridge.codex.info(False)["capabilities"]["prompt"])

    def test_unsafe_effective_sandbox_blocks_prompt(self):
        (self.state / "codex-mode.txt").write_text("unsafe")
        self.assertEqual(self.request("POST", "/sessions", {"backend": "codex", "directory": str(self.work)})[0], 502)
        self.assertFalse(any(row.get("method") == "turn/start" for row in self.audit()))

    def test_automatic_approval_reviewer_is_not_allowed(self):
        (self.state / "codex-mode.txt").write_text("reviewer")
        self.assertEqual(self.request("POST", "/sessions", {"backend": "codex", "directory": str(self.work)})[0], 502)
        self.assertFalse(any(row.get("method") == "turn/start" for row in self.audit()))

    def test_missing_native_method_disables_control_without_exec_fallback(self):
        (self.state / "codex-mode.txt").write_text("method")
        self.assertEqual(self.request("GET", "/sessions?backend=codex")[0], 502)
        self.assertFalse(self.bridge.codex.info(False)["capabilities"]["prompt"])

    def test_unrecognized_status_enum_disables_control(self):
        (self.state / "codex-mode.txt").write_text("enum")
        self.create()
        self.assertEqual(self.request("GET", "/sessions?backend=codex")[0], 502)
        self.assertTrue(self.bridge.codex.unsupported)

    def test_surveyed_hashes_accept_both_versions_and_reject_unknown(self):
        self.assertEqual(self.surveyed_protocols[
            "62f227e897351f20fe8b8984341512d1cc4ebf42def4487bc65d36fb7c40bba6"], "app-server-v2-0.161.0")
        self.assertEqual(self.surveyed_protocols[
            "d60a49a16685d533adca034f43a5782668c1fc67f752fd774482dd5b838adea6"], "app-server-v2-0.174.0")
        schema = b'{"fixture":"codex-v2-0.174.0"}\n'
        with mock.patch.dict(os.environ, {"CODEX_FIXTURE_VERSION": "0.174.0"}), mock.patch.object(
                rc, "CODEX_PROTOCOLS", {hashlib.sha256(schema).hexdigest(): "app-server-v2-0.174.0"}):
            info = self.bridge.codex.info(False)
            sid = self.create()
            self.assertEqual(self.prompt(sid, "write-workspace")[0], 202)
            self.done(sid)
        self.assertFalse(info["setupOnly"])
        self.assertEqual(info["compatibility"], "app-server-v2-0.174.0")
        self.assertEqual(info["capabilities"]["protocol"], "app-server-v2-0.174.0")
        self.assertTrue((self.work / "codex-workspace-fixture").is_file())
        self.assertEqual(self.request("GET", "/sessions/" + sid + "/messages")[0], 200)
        self.assertTrue(any(row.get("method") == "thread/items/list" for row in self.audit()))

    def test_partial_answer_phase_is_accepted_without_becoming_the_final_answer(self):
        at = int(time.time()) - 600
        turns = [{"id": "partial-turn", "status": "completed", "startedAt": at - 1, "completedAt": at,
                  "items": [{"id": "partial-answer", "type": "agentMessage", "text": "Still growing",
                             "phase": "partial_answer"}]}]
        sid = self.native_thread(turns=turns)
        value = self.request("GET", "/sessions/" + sid)[1]
        self.assertFalse(self.bridge.codex.unsupported)
        self.assertNotEqual(value.get("lastAssistantResponseId"), "partial-answer")

    def test_codex_01773_recovers_paginated_desktop_history_and_can_resume(self):
        self.check_turn_history("0.177.3")

    def test_codex_01774_recovers_paginated_desktop_history_and_can_resume(self):
        self.check_turn_history("0.177.4")

    def check_turn_history(self, version):
        native_hash = "07815987d36dbce253fcbc4d09a1cc1e375c724be0ebd4a7eb42df714cd2d890"
        schema = ('{"fixture":"codex-v2-%s"}\n' % version).encode()
        at = int(time.time()) - 600
        turns = [{"id": f"turn-{i}", "status": "completed", "startedAt": at + i,
                  "completedAt": at + i + 1, "itemsView": "full", "items": [
                      {"id": f"input-{i}", "type": "userMessage", "clientId": f"client-{i}",
                       "content": [{"type": "text", "text": "Synthetic input"}]},
                      {"id": f"answer-{i}", "type": "agentMessage", "text": "Synthetic answer",
                       "phase": "final_answer", "startedAtMs": (at + i) * 1000 + 10}]}
                 for i in range(3)]
        sid = self.native_thread(source="vscode", turns=turns)
        self.processes[456] = {"ppid": 1, "started": 1, "backend": "codex",
                               "server": True, "rollouts": {sid[4:]}}
        with mock.patch.dict(os.environ, {"CODEX_FIXTURE_VERSION": version}), mock.patch.object(
                rc, "CODEX_PROTOCOLS", {hashlib.sha256(schema).hexdigest(): "app-server-v2-0.177.3"}):
            code, latest = self.request("GET", "/sessions/" + sid + "/messages?limit=3")
            self.assertEqual(code, 200, latest)
            self.assertEqual([message["id"] for message in latest], ["answer-1", "client-2", "answer-2"])
            self.assertEqual(latest[-1]["createdAt"], rc.timestamp(at + 2 + 0.01))
            code, older = self.request("GET", "/sessions/" + sid + "/messages?limit=3&before=answer-1")
            self.assertEqual(code, 200, older)
            self.assertEqual([message["id"] for message in older], ["client-0", "answer-0", "client-1"])
            code, error = self.prompt(sid)
            self.assertEqual(code, 409)
            self.assertEqual(error["error"]["code"], "terminal_busy")
            self.assertFalse(any(row.get("method") == "thread/resume" for row in self.audit()))
            del self.processes[456]
            self.assertEqual(self.bridge.codex.models()[0]["inputModalities"], ["text", "image"])
            self.assertEqual(self.request("POST", "/sessions/" + sid + "/attach", {}),
                             (200, {"attached": True, "status": "started"}))
            self.assertEqual(self.prompt(sid)[0], 202)
            self.done(sid)
            code, after = self.request("GET", "/sessions/" + sid + "/messages?limit=6")
            self.assertEqual(code, 200, after)
            answers = [message for message in after if message["id"].startswith("answer-")
                       and message["parts"][0].get("text") == "Fixture answer"]
            self.assertEqual(len(answers), 1)
            self.assertTrue(answers[0]["turnComplete"])
            self.assertFalse(self.bridge.codex.unsupported)
        audit = self.audit()
        self.assertEqual(self.surveyed_protocols.get(native_hash), "app-server-v2-0.177.3")
        self.assertTrue(any(row.get("method") == "thread/turns/list" and row["params"].get("cursor")
                            for row in audit))
        self.assertFalse(any(row.get("method") == "thread/items/list" for row in audit))
        self.assertTrue(all(row["params"]["threadId"] == sid[4:] for row in audit
                            if row.get("method") in ("thread/resume", "turn/start")))

    def test_turn_history_rejects_summary_or_missing_items(self):
        self.bridge.codex.protocol = rc.CODEX_TURN_HISTORY_PROTOCOL
        for turn in ({"itemsView": "summary", "items": []}, {"items": []},
                     {"itemsView": "full", "items": None}):
            with self.subTest(turn=turn), mock.patch.object(self.bridge.codex, "pages", return_value=[[turn]]):
                with self.assertRaises(rc.ApiError) as error:
                    list(self.bridge.codex.history_items("fixture-native"))
                self.assertEqual(error.exception.code, "codex_protocol_unsupported")

    def test_bridge_release_version(self):
        self.assertEqual(rc.VERSION, "1.6.6")

    def test_daemon_and_unrelated_cwd_writers_do_not_block_display_write_or_archive(self):
        sid, archived = self.native_thread(), self.native_thread()
        self.processes[456] = {"ppid": 1, "backend": "codex", "nativeId": None, "server": True}
        self.processes[789] = {"ppid": 1, "backend": "codex", "nativeId": None,
                               "cwd": str(self.work / "other")}
        for session in (sid, archived):
            value = self.request("GET", "/sessions/" + session)[1]
            self.assertFalse(value.get("liveOnTerminal"))
            self.assertFalse(value.get("liveKind"))
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)
        self.bridge.auto_archive_minutes = 1
        with self.bridge.lock, mock.patch.object(rc.time, "time", return_value=time.time() + 3600):
            self.assertGreaterEqual(self.bridge.codex.archive_inactive(), 1)
        with self.bridge.lock:
            self.assertTrue(self.bridge.flag(archived)["archived"])

    def test_unidentified_writer_matches_symlinked_thread_directory(self):
        link = self.work / "linked"
        link.symlink_to(self.work, target_is_directory=True)
        sid = self.native_thread(cwd=str(link))
        self.processes[456] = {"ppid": 1, "backend": "codex", "nativeId": None, "cwd": str(self.work)}
        value = self.request("GET", "/sessions/" + sid)[1]
        self.assertFalse(value["liveOnTerminal"])
        status, response = self.prompt(sid)
        self.assertEqual(status, 409)
        self.assertEqual(response["error"]["code"], "terminal_owner_unknown")

    def test_attach_keeps_the_new_session_separate_from_a_same_project_terminal(self):
        (self.state / "codex-mode.txt").write_text("lazy-rollout")
        sid = self.create()
        self.processes[456] = {"ppid": 1, "backend": "codex", "nativeId": None, "cwd": str(self.work)}
        self.assertFalse(self.request("GET", "/sessions/" + sid)[1]["liveOnTerminal"])
        route = "/sessions/" + sid + "/attach"
        self.assertEqual(self.request("POST", route), (200, {"attached": True, "status": "started"}))
        self.assertEqual(self.request("POST", route), (200, {"attached": True, "status": "already"}))
        for _ in range(2):
            self.assertEqual(self.prompt(sid)[0], 202)
            self.done(sid)
        self.assertNotIn(sid, self.bridge.codex.drafts)
        self.assertEqual(self.request("DELETE", route), (200, {"detached": True, "status": "stopped"}))

    def test_only_a_matching_rollout_writer_marks_a_thread_as_terminal_owned(self):
        sid = self.native_thread()
        daemon = {"ppid": 1, "backend": "codex", "server": True}
        self.processes[456] = daemon
        other = "/unused/rollout-2026-12-12T10-00-00-" + str(uuid.uuid4()) + ".jsonl"
        target = "/unused/rollout-2026-12-12T10-00-00-" + sid[4:] + ".jsonl"
        with mock.patch.object(rc, "process_open_files", return_value=[other]):
            self.assertFalse(self.request("GET", "/sessions/" + sid)[1]["liveOnTerminal"])
        daemon.pop("rollouts", None)
        with mock.patch.object(rc, "process_open_files", return_value=[other, target]):
            self.assertTrue(self.request("GET", "/sessions/" + sid + "?refresh=1")[1]["liveOnTerminal"])
            self.assertEqual(self.request("POST", "/sessions/" + sid + "/attach")[0], 409)

    def test_unused_attachment_expires_before_any_turn(self):
        sid = self.native_thread()
        self.bridge.idle_seconds = 0.1
        self.assertEqual(self.request("POST", "/sessions/" + sid + "/attach")[0], 200)
        self.assertIn(sid, self.bridge.codex.leases)
        shared.wait_for(lambda: sid not in self.bridge.codex.leases, timeout=5,
                        description="idle attachment lease to be released")
        self.assertNotIn(sid, self.bridge.codex.loaded)
        self.assertNotIn(sid, self.bridge.codex.attached)
        self.assertNotIn(sid, self.bridge.runtimes)

    def test_unidentified_writer_blocks_only_the_same_working_directory(self):
        sid = self.create()
        self.processes[456] = {"ppid": 1, "backend": "codex", "nativeId": None,
                               "cwd": str(self.work / "other")}
        self.assertEqual(self.prompt(sid)[0], 202)
        self.done(sid)
        self.processes[789] = {"ppid": 1, "backend": "codex", "nativeId": None, "cwd": str(self.work)}
        self.assertEqual(self.prompt(sid)[0], 409)
        with mock.patch.object(rc, "process_cwd", return_value=None):
            del self.processes[789]
            self.processes[101] = {"ppid": 1, "backend": "codex", "nativeId": None}
            self.assertEqual(self.prompt(sid)[0], 409)

    def test_process_identity_never_treats_prompt_as_a_session_id(self):
        self.assertTrue(rc.process_identity("codex app-server --listen unix://fixture")["server"])
        self.assertFalse(rc.process_identity("codex exec")["server"])
        native = str(uuid.uuid4())
        self.assertEqual(rc.process_identity("codex resume " + native)["nativeId"], native)
        self.assertEqual(rc.process_identity("codex exec resume " + native)["nativeId"], native)
        self.assertIsNone(rc.process_identity("codex 'prompt resume " + native + "'")["nativeId"])
        self.assertIsNone(rc.process_identity("codex exec prompt resume " + native)["nativeId"])


if __name__ == "__main__":
    unittest.main()
