from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import threading
import time
from unittest import mock
import unittest

from test_bridge import ROOT, rc, wait_for
from test_usage_limit import BridgeCase


class HandoffPacketTest(BridgeCase):
    def source(self, texts=None):
        sid = self.create()
        for i, text in enumerate(texts or ["Sửa bridge theo yêu cầu đang dở."]):
            self.message(sid, "u%d" % i, "user", text, i)
        return sid

    def message(self, sid, mid, role, text="", offset=0, tools=None):
        parts = [{"id": mid + ":text", "type": "text", "text": text}] if text else []
        self.bridge.store_message(sid, {"id": mid, "role": role, "createdAt": rc.timestamp(self.clock + offset),
                                        "parts": parts + (tools or [])})

    def packet(self, sid, depth="lite", backend="claude", refresh=False, **target):
        return self.bridge.handoff_packet(sid, {"target": dict(target, backend=backend), "reason": "manual", "depth": depth}, refresh)

    def launches(self):
        path = self.work / "summary-launch.jsonl"
        return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

    def mode(self, mode):
        (self.work / "summary-mode").write_text(mode)

    def test_direction_change_keeps_current_verbatim_and_retains_old_steering(self):
        texts = ["Tạo giao diện ban đầu.", "Thay vì giao diện, làm bridge trước."] + ["Chi tiết %d" % i for i in range(6)]
        current = "Chỉ sửa phần hẹn reset của bridge, tiếp tục từ chỗ dở."
        sid = self.source(texts + [current])
        packet = self.packet(sid)
        self.assertEqual(packet["goal"], texts[0])
        self.assertEqual(packet["currentRequest"]["text"], current)
        self.assertEqual([t["text"] for t in packet["userTurns"] if t["isCurrent"]], [current])
        self.assertIn(texts[1], [t["text"] for t in packet["userTurns"]])
        self.assertNotEqual(packet["currentRequest"]["text"], packet["goal"])
        self.assertIn(current, packet["continuationPrompt"])

    def test_old_dont_edit_constraint_is_verbatim_in_packet_and_prompt(self):
        constraint = "đừng sửa file X."
        sid = self.source(["Sửa bridge.", constraint] + ["Bước %d" % i for i in range(7)])
        packet = self.packet(sid)
        self.assertIn(constraint, [q["text"] for q in packet["constraints"]])
        self.assertIn(constraint, packet["continuationPrompt"])
        self.assertTrue(next(t for t in packet["userTurns"] if t["text"] == constraint)["retainedForConstraint"])

    def test_tool_without_result_is_unknown_and_must_check_before_replay(self):
        sid = self.source()
        self.message(sid, "a", "assistant", "Đang chuẩn bị bàn giao", 1, [
            {"id": "deploy", "type": "tool", "tool": "Bash", "input": {"command": "deploy example"}, "status": "running"}])
        packet = self.packet(sid)
        tool = packet["inFlight"]["toolCalls"][0]
        self.assertEqual(tool["status"], "unknown")
        self.assertFalse(tool["resultKnown"])
        self.assertIn("kết quả không xác định", tool["message"])
        self.assertIn("không chạy lại mù quáng", packet["continuationPrompt"])
        self.assertEqual(packet["inFlight"]["assistantText"], "Đang chuẩn bị bàn giao")

    def test_summary_error_or_limit_returns_usable_mechanical_packet(self):
        sid = self.source()
        for mode, status in (("error", "summary_failed"), ("limit", "usage_limit")):
            with self.subTest(mode):
                self.mode(mode)
                packet = self.packet(sid, "standard", refresh=True)
                self.assertEqual(packet["summaryStatus"], status)
                self.assertTrue(packet["fallbackHandoff"])
                self.assertIn("[user]", packet["summary"])
                self.assertTrue(packet["continuationPrompt"].startswith("Bạn đang TIẾP TỤC công việc dở từ phiên trước ("))

    def test_contradictory_summary_cannot_replace_measured_git_or_verbatim_request(self):
        (self.repo / "sample.txt").write_text("original\n")
        subprocess.run(["git", "add", "sample.txt"], cwd=self.repo, check=True)
        subprocess.run(["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", "commit", "-qm", "fixture"], cwd=self.repo, check=True)
        (self.repo / "sample.txt").write_text("unfinished change\n")
        sid = self.source(["Chỉ hoàn tất sửa sample.txt; đừng commit."])
        self.message(sid, "a", "assistant", "Đang sửa", 1, [{"id": "edit", "type": "tool", "tool": "Edit",
                     "input": {"file_path": "sample.txt"}, "status": "completed", "output": "edited"}])
        packet = self.packet(sid, "standard")
        self.assertIn("repo sạch", packet["summary"])
        self.assertIn(" M sample.txt", packet["repo"]["dirtyFiles"])
        self.assertIn("sample.txt", packet["repo"]["diffStat"])
        self.assertEqual(packet["repo"]["touchedFiles"], ["sample.txt"])
        self.assertEqual(len(packet["repo"]["head"]), 40)
        self.assertEqual(packet["currentRequest"]["text"], "Chỉ hoàn tất sửa sample.txt; đừng commit.")
        self.assertIn("tin yêu cầu nguyên văn và trạng thái thật", packet["continuationPrompt"])

    def test_summary_uses_only_destination_account_and_selected_model_without_tools(self):
        sid = self.source()
        aid = next(a for a in self.bridge.accounts if a != self.bridge.default_account)
        with mock.patch.dict(os.environ, {"ANTHROPIC_API_KEY": "fixture-default-key", "CLAUDE_CODE_OAUTH_TOKEN": "fixture-default-token"}):
            packet = self.packet(sid, "standard", account=aid, model="selected-model")
        launch = self.launches()[0]
        self.assertEqual(launch["config"], self.bridge.accounts[aid]["configDir"])
        self.assertFalse(launch["inheritedDefaultKey"])
        self.assertEqual(launch["args"][launch["args"].index("--model") + 1], "selected-model")
        self.assertEqual(launch["args"][launch["args"].index("--tools") + 1], "")
        self.assertIn("--no-session-persistence", launch["args"])
        self.assertEqual(launch["args"][launch["args"].index("--max-turns") + 1], "1")
        self.assertNotEqual(launch["cwd"], str(self.repo))
        self.assertFalse(Path(launch["cwd"]).exists())
        self.assertEqual(packet["summaryStatus"], "completed")

    def test_default_claude_summary_model_is_haiku_and_legacy_persistence_is_cleaned(self):
        (self.work / "old-cli").touch()
        sid = self.source()
        self.packet(sid, "standard")
        launch = self.launches()[0]
        self.assertEqual(launch["args"][launch["args"].index("--model") + 1], "haiku")
        self.assertFalse(list((self.home / ".claude/projects").glob("*/*.jsonl")))
        self.assertEqual([s["id"] for s in self.bridge.sessions("claude")], [sid])
        self.assertFalse(self.bridge.helper_processes)

    def test_opencode_defers_to_app_and_bridge_never_runs_model(self):
        sid = self.source()
        with mock.patch.object(self.bridge, "summarize_handoff", side_effect=AssertionError("bridge ran LLM")):
            packet = self.packet(sid, "standard", "opencode", model="provider/cheap")
        self.assertTrue(packet["summaryPending"])
        self.assertIn("{{SUMMARY}}", packet["continuationPrompt"])
        self.assertEqual(set(packet["summaryRequest"]), {"system", "prompt"})
        self.assertIn("(chưa xác minh)", packet["summaryRequest"]["system"])
        for section in rc.SUMMARY_SECTIONS:
            self.assertIn("## " + section, packet["summaryRequest"]["prompt"])
        self.assertEqual(self.launches(), [])

    def test_antigravity_uses_explicit_unsupported_mechanical_fallback(self):
        packet = self.packet(self.source(), "standard", "antigravity")
        self.assertTrue(packet["fallbackHandoff"])
        self.assertEqual(packet["summaryStatus"], "unsupported_antigravity_summary")
        self.assertEqual(self.launches(), [])

    def test_summary_hang_early_stdin_close_and_empty_output_are_bounded_and_clean(self):
        self.assertEqual(self.bridge.summary_timeout, 120)
        sid = self.source()
        sentinel = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"], cwd=self.work, start_new_session=True)
        try:
            for mode in ("hang", "early-close", "empty"):
                with self.subTest(mode):
                    self.mode(mode)
                    self.bridge.summary_timeout = 2
                    started = time.monotonic()
                    packet = self.packet(sid, "standard", refresh=True)
                    self.assertLess(time.monotonic() - started, 6)
                    self.assertTrue(packet["fallbackHandoff"])
                    self.assertEqual(packet["summaryStatus"], "empty_summary" if mode == "empty" else "summary_timeout")
                    launch = self.launches()[-1]
                    self.assertFalse(Path(launch["cwd"]).exists())
                    self.assertFalse(self.bridge.helper_processes)
                    self.assertEqual(list((self.work / "s/handoff-tmp").iterdir()), [])
                    for pid in [launch["pid"]] + ([launch["childPid"]] if "childPid" in launch else []):
                        probe = subprocess.run(["ps", "-p", str(pid), "-o", "stat="], capture_output=True, text=True)
                        self.assertTrue(probe.returncode != 0 or probe.stdout.strip().startswith("Z"))
                    self.assertIsNone(sentinel.poll())
        finally:
            os.killpg(sentinel.pid, signal.SIGKILL)
            sentinel.wait(timeout=3)

    def test_persisted_helper_is_hidden_even_while_running_and_after_restart(self):
        sid = self.source()
        self.mode("persist")
        self.bridge.summary_timeout = 2
        with ThreadPoolExecutor(max_workers=1) as pool:
            future = pool.submit(self.packet, sid, "standard")
            wait_for(lambda: bool(self.launches()))
            launch = self.launches()[0]
            self.assertNotIn(launch["native"], [s.get("nativeId") for s in self.bridge.sessions("claude")])
            with self.assertRaises(rc.ApiError):
                self.bridge.session(self.bridge.default_account + ":" + launch["native"])
            self.assertTrue(future.result(timeout=5)["fallbackHandoff"])
        self.restart()
        self.assertEqual([s["id"] for s in self.bridge.sessions("claude")], [sid])

    def test_idempotency_concurrency_restart_refresh_and_target_depth_keys(self):
        sid = self.source()
        with ThreadPoolExecutor(max_workers=4) as pool:
            packets = list(pool.map(lambda _: self.packet(sid, "standard"), range(4)))
        first = packets[0]
        self.assertEqual(len({p["packetId"] for p in packets}), 1)
        self.assertEqual(len(self.launches()), 1)
        self.restart()
        self.assertEqual(self.packet(sid, "standard")["packetId"], first["packetId"])
        self.assertEqual(len(self.launches()), 1)
        self.assertNotEqual(self.packet(sid, "lite")["packetId"], first["packetId"])
        aid = next(a for a in self.bridge.accounts if a != self.bridge.default_account)
        self.assertNotEqual(self.packet(sid, "standard", account=aid)["packetId"], first["packetId"])
        self.assertNotEqual(self.packet(sid, "standard", refresh=True)["packetId"], first["packetId"])
        self.assertEqual(len(self.launches()), 3)

    def test_expiration_and_overlay_changes_create_new_packets(self):
        sid = self.source()
        first = self.packet(sid)
        self.clock += 599
        self.assertEqual(self.packet(sid)["packetId"], first["packetId"])
        self.clock += 1
        second = self.packet(sid)
        self.assertNotEqual(first["packetId"], second["packetId"])
        self.message(sid, "new", "user", "Chỉ làm bước mới.", 2)
        third = self.packet(sid)
        self.assertNotEqual(second["packetId"], third["packetId"])
        self.assertEqual(third["currentRequest"]["text"], "Chỉ làm bước mới.")

    def test_native_transcript_mtime_invalidates_and_original_goal_is_not_lost(self):
        sid = self.create()
        native = sid.split(":")[-1]
        project = self.home / ".claude/projects/project"
        project.mkdir()
        path = project / (native + ".jsonl")
        rows = [{"type": "user", "uuid": "native-user", "cwd": str(self.repo), "message": {"content": "Yêu cầu đầu từ native."}},
                {"type": "assistant", "message": {"id": "native-assistant", "content": [{"type": "tool_use", "id": "t", "name": "Bash", "input": {"command": "migration example"}}]}}]
        path.write_text("".join(json.dumps(row) + "\n" for row in rows))
        first = self.packet(sid)
        self.assertEqual(first["goal"], "Yêu cầu đầu từ native.")
        self.assertEqual(first["inFlight"]["toolCalls"][0]["status"], "unknown")
        info = path.stat()
        os.utime(path, ns=(info.st_atime_ns, info.st_mtime_ns + 1))
        self.assertNotEqual(self.packet(sid)["packetId"], first["packetId"])

    def test_secrets_removed_before_all_packet_fields_summary_request_and_transcript(self):
        secret = "fixture-value-should-never-escape"
        token = "sk-ant-fake-test-value-1234567890"
        sid = self.source(["Sửa bridge. API_KEY=" + secret + "\nToken: " + token +
                           "\n-----BEGIN PRIVATE KEY-----\nprivate-fixture\n-----END PRIVATE KEY-----"])
        self.message(sid, "a", "assistant", "Đang xem", 1, [{"id": "env", "type": "tool", "tool": "Read",
                     "input": {"file_path": ".env"}, "status": "completed", "output": secret},
                     {"id": "write", "type": "tool", "tool": "Write", "input": {"file_path": "service.key", "content": secret},
                      "status": "completed", "output": secret}])
        (self.repo / ".env").write_text(secret)
        original_open = Path.open
        def guarded(path, *args, **kwargs):
            if path == self.repo / ".env":
                raise AssertionError("read secret file")
            return original_open(path, *args, **kwargs)
        with mock.patch.object(Path, "open", guarded):
            packet = self.packet(sid, "standard", "opencode")
        raw = json.dumps(packet, ensure_ascii=False) + Path(packet["transcriptPath"]).read_text()
        for value in (secret, token, "private-fixture"):
            self.assertNotIn(value, raw)
        self.assertIn(".env", raw)
        path = Path(packet["transcriptPath"])
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        self.assertNotIn(self.repo, path.parents)
        self.assertNotIn(secret, (self.work / "s/bridge.log").read_text())

    def test_project_instructions_are_paths_only_and_phase_zero_is_budgeted(self):
        marker = "project-instruction-content-must-not-be-copied"
        (self.repo / "AGENTS.md").write_text(marker)
        (self.repo / "CLAUDE.md").write_text(marker)
        packet = self.packet(self.source())
        self.assertEqual(set(packet["instructionPaths"]), {str(self.repo / "AGENTS.md"), str(self.repo / "CLAUDE.md")})
        self.assertNotIn(marker, json.dumps(packet))
        self.assertIn("tối đa 5 file", packet["continuationPrompt"])
        self.assertIn("Chỉ khi có sai khác hoặc mơ hồ", packet["continuationPrompt"])
        for section in rc.HANDOFF_SECTIONS:
            self.assertIn("## " + section + "\n", packet["continuationPrompt"])

    def test_condensation_and_fallback_bounds_unicode_and_all_summary_input(self):
        sid = self.source(["Yêu cầu " + "ệ" * 6000])
        for i in range(40):
            self.message(sid, "long-%d" % i, "user", "Đoạn %d " % i + "ệ" * 6000, i + 1)
        packet = self.packet(sid, "standard", "opencode")
        request = packet["summaryRequest"]
        self.assertLessEqual(len(request["system"]) + len(request["prompt"]), 60000)
        self.assertLessEqual(len(packet["goal"]), 4000)
        self.assertTrue(all(len(t["text"]) <= 4000 for t in packet["userTurns"]))
        self.assertEqual(len(rc.fallback_handoff("ệ" * 40000).split("\n", 1)[1]), 20000)

    def test_handoff_link_is_atomic_durable_and_does_not_archive_or_elevate(self):
        sid = self.source()
        aid = next(a for a in self.bridge.accounts if a != self.bridge.default_account)
        packet = self.packet(sid, account=aid)
        body = {"backend": "claude", "account": aid, "directory": str(self.repo), "handoffPacketId": packet["packetId"], "autoAccess": True, "title": "Tên phiên nguồn"}
        code, target = self.request("POST", "/sessions", body)
        self.assertEqual(code, 201)
        self.assertEqual(target["account"], aid)
        self.assertEqual(target["handoffFrom"], sid)
        self.assertEqual(target["title"], "Tên phiên nguồn")
        self.assertFalse(target["permissions"]["autoAccess"])
        self.assertFalse(self.bridge.session(sid)["archived"])
        self.restart()
        again = self.request("POST", "/sessions", body)[1]
        self.assertEqual(again["id"], target["id"])
        self.assertEqual(again["handoffFrom"], sid)
        self.send(target["id"], packet["continuationPrompt"], "handoff:" + packet["packetId"])
        self.assertFalse(self.bridge.session(sid)["archived"])

    def test_expired_packet_cannot_create_lane_and_target_directory_must_match(self):
        sid = self.source()
        packet = self.packet(sid)
        body = {"backend": "claude", "directory": str(self.repo), "handoffPacketId": packet["packetId"]}
        wrong = dict(body, backend="antigravity")
        self.assertEqual(self.request("POST", "/sessions", wrong)[1]["error"]["code"], "handoff_target_changed")
        wrong = dict(body, directory=str(self.work))
        self.assertEqual(self.request("POST", "/sessions", wrong)[1]["error"]["code"], "handoff_directory_changed")
        self.clock += 600
        self.assertEqual(self.request("POST", "/sessions", body)[1]["error"]["code"], "packet_expired")

    def test_hidden_destination_cannot_create_handoff_and_restore_retries_once(self):
        sid = self.source()
        aid = next(a for a in self.bridge.accounts if a != self.bridge.default_account)
        packet = self.packet(sid, account=aid, model="selected-model")
        body = {"backend": "claude", "account": aid, "model": "selected-model",
                "handoffPacketId": packet["packetId"]}
        wrong = dict(body, account=self.bridge.default_account)
        self.assertEqual(self.request("POST", "/sessions", wrong)[1]["error"]["code"], "handoff_target_changed")
        self.assertEqual(self.request("DELETE", "/accounts/" + aid)[0], 200)
        for payload in (body, {"backend": "claude", "account": aid, "directory": str(self.repo)}):
            code, result = self.request("POST", "/sessions", payload)
            self.assertEqual((code, result["error"]["code"]), (409, "account_hidden"))
        with self.bridge.lock:
            self.assertEqual(self.bridge.db.execute("SELECT COUNT(*) FROM sessions").fetchone()[0], 1)
            self.assertEqual(self.bridge.db.execute("SELECT COUNT(*) FROM handoff_links").fetchone()[0], 0)
        self.assertEqual(self.request("POST", "/accounts/" + aid + "/restore")[0], 200)
        code, target = self.request("POST", "/sessions", body)
        self.assertEqual(code, 201)
        self.assertEqual(target["account"], aid)
        self.assertEqual(target["model"], "selected-model")
        self.assertEqual(target["handoffFrom"], sid)
        self.assertFalse(target["permissions"]["autoAccess"])
        self.restart()
        self.assertEqual(self.request("POST", "/sessions", body)[1]["id"], target["id"])
        with self.bridge.lock:
            self.assertEqual(self.bridge.db.execute("SELECT COUNT(*) FROM sessions").fetchone()[0], 2)
            self.assertEqual(self.bridge.db.execute("SELECT COUNT(*) FROM handoff_links").fetchone()[0], 1)
        self.assertFalse(self.bridge.session(sid)["archived"])

    def test_packet_endpoint_defaults_refresh_validation_and_seven_day_cleanup(self):
        sid = self.source()
        endpoint = "/sessions/" + sid + "/handoff-packet"
        body = {"target": {"backend": "opencode"}, "reason": "manual"}
        code, first = self.request("POST", endpoint, body)
        self.assertEqual(code, 200)
        self.assertEqual(first["depth"], "lite")
        second = self.request("POST", endpoint + "?refresh=1", body)[1]
        self.assertNotEqual(first["packetId"], second["packetId"])
        body["reason"] = "limit"
        self.assertTrue(self.request("POST", endpoint, body)[1]["summaryPending"])
        body["depth"] = "invalid"
        self.assertEqual(self.request("POST", endpoint, body)[0], 400)
        self.clock += 7 * 86400 + 1
        self.bridge.cleanup_handoffs()
        self.assertFalse(Path(first["transcriptPath"]).exists())

    def test_finished_source_has_no_current_request_and_lite_skips_summary(self):
        sid = self.source()
        with self.bridge.lock:
            self.bridge.save_turn_state(sid, "finished")
        packet = self.packet(sid)
        self.assertIsNone(packet["currentRequest"])
        self.assertIn("Không còn yêu cầu đang dở", packet["continuationPrompt"])
        self.assertEqual(self.launches(), [])

    def test_next_handoff_preserves_human_anchors_after_previous_packet_cleanup(self):
        sid = self.source(["Mục tiêu gốc.", "Đừng sửa app/."])
        first = self.packet(sid)
        target = self.bridge.create({"backend": "claude", "handoffPacketId": first["packetId"]})
        self.message(target["id"], "transport", "user", first["continuationPrompt"])
        self.message(target["id"], "steering", "user", "Thay vì parser, chỉ hoàn tất lịch reset.", 1)
        self.clock += 7 * 86400 + 1
        self.bridge.cleanup_handoffs()
        next_packet = self.packet(target["id"])
        self.assertEqual(next_packet["goal"], "Mục tiêu gốc.")
        self.assertEqual(next_packet["currentRequest"]["text"], "Thay vì parser, chỉ hoàn tất lịch reset.")
        self.assertIn("Đừng sửa app/.", [q["text"] for q in next_packet["constraints"]])
        self.assertFalse(any(t["text"].startswith("Bạn đang TIẾP TỤC") for t in next_packet["userTurns"]))

    def test_source_auto_access_metadata_is_inherited_and_cannot_be_overridden(self):
        sid = self.bridge.create({"backend": "claude", "directory": str(self.repo),
                                  "permissions": {"permissionMode": "interactive", "autoAccess": True}})["id"]
        self.message(sid, "human", "user", "Làm tiếp.")
        packet = self.packet(sid)
        self.assertEqual(packet["permissions"], {"permissionMode": "interactive", "autoAccess": True})
        target = self.bridge.create({"backend": "claude", "handoffPacketId": packet["packetId"],
                                     "permissions": {"permissionMode": "bypassPermissions", "autoAccess": False}})
        self.assertEqual(target["permissions"], packet["permissions"])

    def test_runtime_finish_does_not_turn_missing_tool_result_into_evidence(self):
        sid = self.create()
        self.send(sid, "Continue")
        with self.bridge.lock:
            runtime = self.bridge.runtimes[sid]
            runtime.begin()
            runtime.consume({"type": "assistant", "message": {"id": "orphan", "content": [
                {"type": "tool_use", "id": "unknown", "name": "Bash", "input": {"command": "commit example"}}]}})
            runtime.finish()
        packet = self.packet(sid)
        call = next(call for call in packet["inFlight"]["toolCalls"] if call["id"] == "unknown")
        self.assertFalse(call["resultKnown"])
        self.assertEqual(call["status"], "unknown")

    def test_non_git_probe_failure_keeps_mechanical_packet_usable(self):
        sid = self.source()
        with mock.patch.object(rc, "handoff_git", return_value=""):
            packet = self.packet(sid)
        self.assertEqual(packet["repo"]["gitRoot"], "")
        self.assertEqual(packet["repo"]["head"], "")
        self.assertEqual(packet["repo"]["dirtyFiles"], [])
        self.assertTrue(packet["currentRequest"])


if __name__ == "__main__":
    unittest.main()
