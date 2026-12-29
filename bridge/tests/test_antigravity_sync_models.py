import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
import uuid

import isolate_env  # noqa: F401

ROOT = Path(__file__).resolve().parents[2]
SPEC = importlib.util.spec_from_file_location("rc_bridge", str(ROOT / "bridge/rc_bridge.py"))
rc = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(rc)


class AntigravitySyncAndModelsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="agy-sync-")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.projects = self.work / "projects"
        self.projects.mkdir(parents=True)
        self.bridge = rc.Bridge(
            "pw",
            state=self.work / "state",
            projects=self.projects,
            binary=False,
            agy_binary=False,
            home=self.home,
            heartbeat_seconds=0.05,
        )

    def tearDown(self):
        self.bridge.close()
        self.temp.cleanup()

    def test_parse_models_output_extracts_tab_separated_models(self):
        sample = (
            "Fetching available models...\n"
            "gemini-4-neon-high\tGemini 4 Neon (High)\n"
            "gemini-4-neon-medium\tGemini 4 Neon (Medium)\n"
            "claude-sonnet-5-5-medium\tClaude Sonnet 5.5 (Medium)\n"
        )
        rows = rc.AntigravityAdapter.parse_models_output(sample, image_input=True)
        self.assertEqual(len(rows), 3)
        self.assertEqual(rows[0]["model"], "gemini-4-neon-high")
        self.assertEqual(rows[0]["displayName"], "Gemini 4 Neon (High)")
        self.assertTrue(rows[0]["isDefault"])
        self.assertEqual(rows[0]["inputModalities"], ["text", "image"])
        self.assertFalse(rows[1]["isDefault"])
        self.assertEqual(rows[2]["model"], "claude-sonnet-5-5-medium")

    def test_transcript_messages_reads_pc_and_ios_turns_from_brain_jsonl(self):
        conv_id = str(uuid.uuid4())
        sid = "agy:" + conv_id
        logs = self.home / ".gemini/antigravity-cli/brain" / conv_id / ".system_generated/logs"
        logs.mkdir(parents=True)
        transcript = logs / "transcript.jsonl"
        transcript.write_text(
            "\n".join([
                json.dumps({
                    "step_index": 0,
                    "source": "USER_EXPLICIT",
                    "type": "USER_INPUT",
                    "status": "DONE",
                    "created_at": "2026-12-17T02:00:00Z",
                    "content": "<USER_REQUEST>\nhello from pc\n</USER_REQUEST>\n<ADDITIONAL_METADATA>x</ADDITIONAL_METADATA>",
                }),
                json.dumps({
                    "step_index": 1,
                    "source": "MODEL",
                    "type": "PLANNER_RESPONSE",
                    "status": "DONE",
                    "created_at": "2026-12-17T02:00:02Z",
                    "model": "gemini-4-neon-medium",
                    "thinking": "brief thought",
                    "content": "hi back!",
                }),
            ]) + "\n",
            encoding="utf-8",
        )
        session = {"id": sid, "backend": "antigravity", "directory": str(self.work), "liveOnTerminal": False}
        rows = self.bridge.agy.messages(session, limit=50, before=None)
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]["role"], "user")
        self.assertEqual(rows[0]["parts"][0]["text"], "hello from pc")
        self.assertEqual(rows[1]["role"], "assistant")
        self.assertEqual(rows[1]["model"], "gemini-4-neon-medium")
        self.assertEqual([p["type"] for p in rows[1]["parts"]], ["reasoning", "text"])
        self.assertEqual(rows[1]["parts"][1]["text"], "hi back!")

    def test_classify_session_marks_antigravity_live_when_rcc_terminal_attached(self):
        conv_id = str(uuid.uuid4())
        sid = "agy:" + conv_id
        session = {
            "id": sid,
            "backend": "antigravity",
            "directory": str(self.work),
            "title": "Antigravity",
            "status": "idle",
            "state": "idle",
            "origin": "terminal",
            "liveOnTerminal": False,
        }
        original_find = self.bridge.terminal_queue.find
        self.bridge.terminal_queue.find = lambda s: ("/tmp/fake.sock", {"ok": True, "state": "idle"})
        try:
            classified = self.bridge.classify_session(dict(session), False)
            self.assertTrue(classified["liveOnTerminal"])
        finally:
            self.bridge.terminal_queue.find = original_find

    def test_transcript_messages_reuses_stored_user_id_to_prevent_duplicates(self):
        conv_id = str(uuid.uuid4())
        sid = "agy:" + conv_id
        logs = self.home / ".gemini/antigravity-cli/brain" / conv_id / ".system_generated/logs"
        logs.mkdir(parents=True)
        (logs / "transcript.jsonl").write_text(
            "\n".join([
                json.dumps({
                    "step_index": 0,
                    "source": "USER_EXPLICIT",
                    "type": "USER_INPUT",
                    "status": "DONE",
                    "created_at": "2026-12-17T02:00:00Z",
                    "content": "<USER_REQUEST>\nfrom ios\n</USER_REQUEST>",
                }),
                json.dumps({
                    "step_index": 1,
                    "source": "USER_EXPLICIT",
                    "type": "USER_INPUT",
                    "status": "DONE",
                    "created_at": "2026-12-17T02:01:00Z",
                    "content": "<USER_REQUEST>\nfrom pc\n</USER_REQUEST>",
                }),
            ]) + "\n",
            encoding="utf-8",
        )
        self.bridge.store_message(sid, {
            "id": "msg_ios_12345",
            "role": "user",
            "createdAt": "2026-12-17T02:00:00Z",
            "parts": [{"id": "msg_ios_12345:0", "type": "text", "text": "from ios"}],
        })
        session = {"id": sid, "backend": "antigravity", "directory": str(self.work), "liveOnTerminal": False}
        rows = self.bridge.agy.messages(session, limit=50, before=None)
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]["id"], "msg_ios_12345")
        self.assertTrue(rows[1]["id"].startswith("agy:"))

    def test_rcc_agy_state_idle_despite_recent_pty_output(self):
        import os
        import time
        from importlib.machinery import SourceFileLoader
        rcc_loader = SourceFileLoader("rcc_mod", str(ROOT / "bridge/rcc"))
        rcc_mod = rcc_loader.load_module()
        # No explicit session: always idle even if PTY just echoed (TUI redraw / paste).
        state, sess = rcc_mod.agy_state(time.time() - 5, time.monotonic(), explicit_session=None)
        self.assertEqual((state, sess), ("idle", None))
        # Explicit session with USER_INPUT last -> busy; PLANNER_RESPONSE DONE -> idle.
        conv_id = str(uuid.uuid4())
        old_home = os.environ.get("HOME")
        os.environ["HOME"] = str(self.home)
        try:
            logs = self.home / ".gemini/antigravity-cli/brain" / conv_id / ".system_generated/logs"
            logs.mkdir(parents=True)
            tpath = logs / "transcript.jsonl"
            tpath.write_text(json.dumps({"type": "USER_INPUT", "content": "hi"}) + "\n", encoding="utf-8")
            self.assertEqual(rcc_mod.agy_state(0, time.monotonic(), explicit_session=conv_id), ("busy", conv_id))
            tpath.write_text(
                json.dumps({"type": "PLANNER_RESPONSE", "status": "DONE", "content": "ok"}) + "\n",
                encoding="utf-8",
            )
            self.assertEqual(rcc_mod.agy_state(0, time.monotonic(), explicit_session=conv_id), ("idle", conv_id))
        finally:
            if old_home is None:
                os.environ.pop("HOME", None)
            else:
                os.environ["HOME"] = old_home

    def test_terminal_queue_find_prefers_exact_agy_session_over_cwd_fallback(self):
        conv_id = str(uuid.uuid4())
        sid = "agy:" + conv_id
        session = {"id": sid, "backend": "antigravity", "directory": str(self.work)}
        tq = self.bridge.terminal_queue
        orig_terminals, orig_call = tq.terminals, tq.call
        tq.terminals = lambda: [
            {"backend": "agy", "cwd": str(self.work), "socket": "/tmp/a.sock"},
            {"backend": "agy", "cwd": str(self.work), "socket": "/tmp/b.sock"},
        ]
        tq.call = lambda sock, **kw: (
            {"ok": True, "state": "idle", "draft": False, "session": conv_id}
            if sock == "/tmp/a.sock"
            else {"ok": True, "state": "idle", "draft": False, "session": None}
        )
        try:
            found = tq.find(session)
            self.assertIsNotNone(found)
            self.assertEqual(found[0], "/tmp/a.sock")
        finally:
            tq.terminals, tq.call = orig_terminals, orig_call

    def test_terminal_queue_deliver_switches_agy_model_before_prompt(self):
        conv_id = str(uuid.uuid4())
        sid = "agy:" + conv_id
        logs = self.home / ".gemini/antigravity-cli/brain" / conv_id / ".system_generated/logs"
        logs.mkdir(parents=True)
        tpath = logs / "transcript.jsonl"
        tpath.write_text(
            json.dumps({
                "step_index": 0,
                "source": "MODEL",
                "type": "PLANNER_RESPONSE",
                "status": "DONE",
                "model": "gemini-4-neon-medium",
                "content": "hi",
            }) + "\n",
            encoding="utf-8",
        )
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute(
                "INSERT INTO sessions VALUES (?,?)",
                (sid, json.dumps({"id": sid, "backend": "antigravity", "directory": str(self.work), "model": "gemini-4-neon-medium"})),
            )
        tq = self.bridge.terminal_queue
        sent = []
        orig_find, orig_call, orig_delivered = tq.find, tq.call, tq.delivered
        tq.find = lambda s: ("/tmp/agy.sock", {"ok": True, "state": "idle", "draft": False, "session": conv_id})
        def fake_call(sock, **kw):
            if kw.get("op") == "send":
                sent.append(kw.get("text"))
            return {"ok": True}
        tq.call = fake_call
        tq.delivered = lambda path, offset, text, compact=False: True
        try:
            tq.add(sid, {"id": "msg_m1", "text": "hello new model", "mode": "idle", "model": "gemini-4-hydrogen-medium"})
            tq.deliver()
            self.assertEqual(sent, ["/model gemini-4-hydrogen-medium", "hello new model"])
        finally:
            tq.find, tq.call, tq.delivered = orig_find, orig_call, orig_delivered


if __name__ == "__main__":
    unittest.main()
