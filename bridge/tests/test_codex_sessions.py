"""098 contract tests: fake binary, native API history, no credentials or real transcripts."""
import hashlib
import json
from pathlib import Path
import sys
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
        self.schema = mock.patch.object(rc, "CODEX_SCHEMA_SHA256", hashlib.sha256(SCHEMA).hexdigest())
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

    def test_discovery_handshake_schema_and_capability_gates(self):
        info = self.bridge.codex.info(False)
        self.assertFalse(info["setupOnly"])
        caps = info["capabilities"]
        for key in ("sessions", "history", "prompt", "interrupt", "resume", "stream"):
            self.assertTrue(caps[key])
        for key in ("permissions", "models", "rename", "delete", "imageInput", "handoff"):
            self.assertFalse(caps[key])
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
        self.assertEqual(set(seen), set(ids))
        self.assertEqual(len(seen), 5)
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
            self.assertEqual(row["params"]["sandboxPolicy"], {"type": "readOnly", "networkAccess": False})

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
        self.processes[456] = {"ppid": 1, "backend": "codex", "nativeId": None, "headless": True}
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

    def test_permission_requests_are_denied_visible_and_durable(self):
        sid = self.create()
        self.prompt(sid, "approval")
        self.done(sid)
        approval = next(row for row in self.audit() if row.get("id") == "server-approval")
        self.assertEqual(approval["result"], {"decision": "decline"})
        self.assertEqual(self.bridge.permissions(), [])
        history = self.request("GET", "/sessions/" + sid + "/messages")[1]
        self.assertTrue(any("Đã từ chối" in part.get("text", "") for row in history for part in row["parts"]))

    def test_file_and_additional_permissions_are_never_granted(self):
        sid = self.create()
        for text in ("file-approval", "permissions"):
            self.prompt(sid, text)
            self.done(sid)
        results = [row["result"] for row in self.audit() if row.get("id") == "server-approval"]
        self.assertEqual(results, [{"decision": "decline"}, {"permissions": {}, "scope": "turn"}])

    def test_active_older_session_is_in_first_page_once_without_promoting_it(self):
        ids = [self.create() for _ in range(5)]
        oldest = sorted(ids)[-1]
        self.prompt(oldest, "hold")
        shared.wait_for(lambda: len(self.bridge.runtimes[oldest].items) == 2)
        first, cursor = self.bridge.session_page("codex", limit=2, order="assistant_response")
        self.assertEqual(len(first), 3)
        self.assertEqual(first[-1]["id"], oldest)
        seen = [row["id"] for row in first]
        while cursor:
            page, cursor = self.bridge.session_page("codex", limit=2, before=cursor, order="assistant_response")
            seen.extend(row["id"] for row in page)
        self.assertEqual(len(seen), 5)
        self.assertEqual(set(seen), set(ids))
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
        with mock.patch.object(rc, "CODEX_SCHEMA_SHA256", "0" * 64):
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

    def test_process_identity_never_treats_prompt_as_a_session_id(self):
        native = str(uuid.uuid4())
        self.assertEqual(rc.process_identity("codex resume " + native)["nativeId"], native)
        self.assertEqual(rc.process_identity("codex exec resume " + native)["nativeId"], native)
        self.assertIsNone(rc.process_identity("codex 'prompt resume " + native + "'")["nativeId"])
        self.assertIsNone(rc.process_identity("codex exec prompt resume " + native)["nativeId"])


if __name__ == "__main__":
    unittest.main()
