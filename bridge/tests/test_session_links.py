"""086: a durable CLI-neutral forest, bottom-up closure and wrapper leases."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import base64
import http.client
import threading
import unittest
from unittest import mock

from test_bridge import ROOT, rc
import test_auto_archive as archive_tests


class SessionLinksTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="links-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.at = 1800000000
        self.links = rc.SessionLinks(self.root, lambda: self.at)
        self.closed = {}

    def check(self, key, **options):
        return self.links.check(key, lambda child, seen: self.closed.get(child), **options)

    def test_three_mixed_levels_multiple_children_and_restart_close_from_leaves(self):
        root, middle, leaf, sibling = "opencode:ses_root", "claude:worker", "opencode:ses_leaf", "antigravity:agy:sibling"
        for parent, child in ((root, middle), (middle, leaf), (root, sibling)):
            self.links.add(parent, child)
            self.closed[child] = False
        self.assertTrue(self.check(root)["blocked"])
        self.at += 1000
        # Idle/completed is still open until archived. A sibling is independent.
        self.closed[leaf] = True
        result = self.check(middle)
        self.assertFalse(result["blocked"])
        self.assertEqual(result["readyAt"], self.at + 300)
        self.at += 299
        self.links = rc.SessionLinks(self.root, lambda: self.at)
        self.assertGreater(self.check(middle)["readyAt"], self.at)
        self.at += 1
        self.closed[middle] = True
        self.assertTrue(self.check(root)["blocked"])
        self.closed[sibling] = True
        release = self.check(root)["readyAt"]
        self.assertEqual(release, self.at + 300)
        self.at += 300
        self.assertLessEqual(self.check(root)["readyAt"], self.at)
        self.closed[leaf] = False
        self.assertTrue(self.check(root)["blocked"])

    def test_same_cli_cycle_and_resume_cannot_reparent(self):
        self.links.add("claude:root", "claude:child")
        self.links.add("claude:root", "claude:child")
        for parent, child in (("claude:child", "claude:root"), ("opencode:ses_other", "claude:child")):
            with self.assertRaises(ValueError):
                self.links.add(parent, child)
        self.assertEqual(self.links.parent("claude:child"), "claude:root")

    def test_unknown_deleted_pin_view_and_direct_child_takeover(self):
        self.links.add("claude:root", "opencode:ses_child")
        self.assertTrue(self.check("claude:root")["blocked"])
        self.closed["opencode:ses_child"] = True
        self.links.protect("opencode:ses_child", True, None)
        self.assertTrue(self.check("claude:root")["blocked"])
        self.links.protect("opencode:ses_child", False, self.at + 10)
        self.assertTrue(self.check("claude:root")["blocked"])
        self.at += 10
        self.assertFalse(self.check("claude:root")["blocked"])
        self.closed.clear()
        self.assertIsNone(self.check("claude:root", except_opened="opencode:ses_child")["readyAt"])
        self.assertTrue(self.check("claude:root", except_opened="opencode:ses_other")["blocked"])

    def test_nohup_file_lease_survives_restart_and_reused_pid_is_not_alive(self):
        value = {"opener": {"backend": "claude", "id": "parent"},
                 "opened": {"backend": "opencode", "id": "ses_job"}, "pid": 123, "started": 100}
        rc.private_file(self.links.directory / "job.json", rc.encode(value))
        self.closed["opencode:ses_job"] = True
        for _ in range(2):
            self.links = rc.SessionLinks(self.root, lambda: self.at)
            with mock.patch.object(rc, "process_started", return_value=100):
                self.assertTrue(self.check("claude:parent")["blocked"])
        self.assertEqual((self.links.directory / "job.json").stat().st_mode & 0o777, 0o600)
        with mock.patch.object(rc, "process_started", return_value=101):
            self.assertFalse(self.check("claude:parent")["blocked"])

    def test_active_cli_stamps_override_inherited_environment(self):
        env = {"RC_OPENER": "opencode:ses_old", "CLAUDE_CODE_SESSION_ID": "current"}
        self.assertEqual(rc.opener_environment(env), "claude:current")
        env.update(RC_OWNER_BACKEND="opencode", RC_OPENER="opencode:ses_current")
        env.pop("CLAUDE_CODE_SESSION_ID")  # shell.env clears the server's inherited Claude ID.
        self.assertEqual(rc.opener_environment(env), "opencode:ses_current")

    def test_native_id_from_owned_launch_record_is_used_without_inherited_opener(self):
        record = self.links.directory / ("a" * 32 + ".json")
        rc.private_file(record, rc.encode({"opened": {"backend": "antigravity", "id": "agy:worker"}}))
        env = {"RC_OWNER_BACKEND": "antigravity", "RC_LINK_STATE": str(self.root), "RC_OWNER_RECORD": str(record)}
        self.assertEqual(rc.opener_environment(env), "antigravity:agy:worker")
        env["CLAUDE_CODE_SESSION_ID"] = "own-claude"
        self.assertEqual(rc.opener_environment(env), "claude:own-claude")

    def test_agy_stream_fixture_supplies_exact_conversation_id(self):
        binary = self.root / "agy"
        binary.write_text('#!' + sys.executable + '\nfrom pathlib import Path\nprint(Path(' + repr(str(ROOT / "bridge/tests/fixtures/antigravity_stream.jsonl")) + ').read_text(),end="")\n')
        binary.chmod(0o700)
        env = dict(os.environ, PATH=str(self.root) + os.pathsep + os.environ["PATH"],
                   RC_LINK_STATE=str(self.root), RC_OPENER="opencode:ses_root", RC_OWNER_BACKEND="opencode")
        env.pop("CLAUDE_CODE_SESSION_ID", None)
        result = subprocess.run([sys.executable, str(ROOT / "bridge/rc_bridge.py"), "--track-cli", "agy", "--", "-p", "fixture"],
                                env=env, cwd=self.root, capture_output=True, timeout=10)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout.decode().strip(), "pong")
        self.links.import_files()
        self.assertEqual(self.links.parent("antigravity:agy:c3b66b04-872b-4fbe-a3a4-058a026ef20a"), "opencode:ses_root")

    def test_real_detached_wrapper_uses_cli_session_id_and_resume_keeps_original_opener(self):
        binary = self.root / "claude"
        binary.write_text('#!' + sys.executable + '\nimport json,sys,os\na=sys.argv\nf="--resume" if "--resume" in a else "--session-id"\nprint(json.dumps({"session_id":a[a.index(f)+1],"opener":os.environ.get("RC_OPENER"),"path":os.environ["PATH"]}),flush=True)\n')
        binary.chmod(0o700)
        env = dict(os.environ, PATH=str(self.root) + os.pathsep + os.environ["PATH"],
                   RC_LINK_STATE=str(self.root), RC_OPENER="opencode:ses_root", RC_OWNER_BACKEND="opencode")
        env.pop("CLAUDE_CODE_SESSION_ID", None)
        command = [sys.executable, str(ROOT / "bridge/rc_bridge.py"), "--track-cli", "claude", "--", "-p", "fixture"]
        process = subprocess.Popen(command, env=env, cwd=self.root, stdout=subprocess.PIPE, start_new_session=True)
        output, _ = process.communicate(timeout=15)
        self.assertEqual(process.returncode, 0)
        native = json.loads(output)["session_id"]
        self.links.import_files()
        with self.links.connect() as db:
            rows = list(db.execute("SELECT opened,opener FROM edges"))
        self.assertEqual(len(rows), 1)
        self.assertTrue(rows[0][0].endswith(":" + native))
        self.assertEqual(rows[0][1], "opencode:ses_root")
        resumed = subprocess.run(command[:-2] + ["-p", "--resume", native, "fixture"],
            env=dict(env, RC_OPENER="opencode:ses_another"), cwd=self.root, capture_output=True, timeout=10)
        self.assertEqual(resumed.returncode, 0)
        value = json.loads(resumed.stdout)
        self.assertEqual(value["opener"], rows[0][0])
        self.assertEqual(value["path"].split(os.pathsep)[0], str(self.root / "link-bin"))
        with self.links.connect() as db:
            self.assertEqual(list(db.execute("SELECT opened,opener FROM edges")), rows)

    def test_real_nohup_retains_relationship_after_launching_shell_exits(self):
        binary = self.root / "claude"
        binary.write_text('#!' + sys.executable + '\nimport json,sys,os,time\na=sys.argv\nprint(json.dumps({"session_id":a[a.index("--session-id")+1]}),flush=True)\nwhile not os.path.exists(os.environ["RC_TEST_GATE"]): time.sleep(0.05)\n')
        binary.chmod(0o700)
        gate = self.root / "gate"
        log = self.root / "output"
        env = dict(os.environ, PATH=str(self.root) + os.pathsep + os.environ["PATH"],
                   RC_LINK_STATE=str(self.root), RC_OPENER="opencode:ses_root", RC_OWNER_BACKEND="opencode",
                   RC_TEST_GATE=str(gate), RC_TEST_LOG=str(log))
        args = [sys.executable, str(ROOT / "bridge/rc_bridge.py"), "--track-cli", "claude", "--", "-p", "fixture"]
        subprocess.run(["sh", "-c", 'nohup "$@" > "$RC_TEST_LOG" 2>&1 &', "fixture"] + args,
                       env=env, cwd=self.root, check=True, timeout=5)
        try:
            deadline = time.monotonic() + 10
            records = []
            while time.monotonic() < deadline:
                records = [json.loads(path.read_text()) for path in self.links.directory.glob("*.json")]
                if records and records[0].get("opened") and log.exists() and log.stat().st_size:
                    break
                time.sleep(0.05)
            self.assertTrue(records and records[0].get("opened"))
            owner = records[0]
            parent = subprocess.run(["ps", "-o", "ppid=", "-p", str(owner["pid"])], capture_output=True,
                                    text=True, timeout=3)
            self.assertEqual(int(parent.stdout.strip()), 1)
            self.links = rc.SessionLinks(self.root, lambda: self.at)
            self.closed[rc.session_ref(owner["opened"])] = True
            self.assertTrue(self.check("opencode:ses_root")["blocked"])
        finally:
            gate.touch()
            for record in records:
                deadline = time.monotonic() + 5
                while rc.process_started(record["pid"]) is not None and time.monotonic() < deadline:
                    time.sleep(0.05)


class BridgeTreeTest(unittest.TestCase):
    setUp = archive_tests.AutoArchiveTest.setUp
    open = archive_tests.AutoArchiveTest.open
    transcript = archive_tests.AutoArchiveTest.transcript
    scan = archive_tests.AutoArchiveTest.scan
    flag = archive_tests.AutoArchiveTest.flag
    value = archive_tests.AutoArchiveTest.value

    def test_authenticated_common_ledger_api_uses_scoped_ids_and_rejects_cycles(self):
        server = rc.BridgeHTTPServer(0, self.bridge)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            root = {"backend": "opencode", "id": "ses_root"}
            child = {"backend": "claude", "id": "00000000-0000-0000-0000-000000000086"}
            def request(method, path, body=None):
                connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=5)
                connection.request(method, path, json.dumps(body) if body is not None else None,
                    {"Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode(), "Content-Type": "application/json"})
                response = connection.getresponse()
                status, result = response.status, json.loads(response.read())
                connection.close()
                return status, result
            status, result = request("POST", "/session-links/check", {"session": root,
                "edges": [{"opener": root, "opened": child}]})
            self.assertEqual(status, 200)
            self.assertTrue(result["blocked"])
            status, snapshot = request("GET", "/session-links")
            self.assertEqual(status, 200)
            self.assertEqual(snapshot["edges"][0]["opened"]["id"], self.bridge.default_account + ":" + child["id"])
            status, _ = request("POST", "/session-links/check", {"session": root,
                "edges": [{"opener": child, "opened": root}]})
            self.assertEqual(status, 400)
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=5)

    def test_idle_parent_waits_until_child_archives_then_five_minutes_and_manual_bypasses(self):
        parent, _ = self.transcript(age=1000)
        child, path = self.transcript(age=0)
        self.bridge.session_links.add("claude:" + parent, "claude:" + child)
        self.scan()
        self.assertFalse(self.flag(parent).get("archived", False))
        # Manual archive is still possible with an open child.
        self.bridge.archive(parent, {"archived": True})
        self.assertTrue(self.flag(parent)["archived"])
        self.bridge.archive(parent, {"archived": False})
        self.clock += 300
        self.scan()
        self.assertTrue(self.flag(child)["archived"])
        self.assertFalse(self.flag(parent)["archived"])
        self.clock += 299
        self.scan()
        self.assertFalse(self.flag(parent)["archived"])
        self.bridge.close()
        self.open()
        self.clock += 1
        self.scan()
        self.assertTrue(self.flag(parent)["archived"])

    def test_completion_does_not_skip_unarchived_idle_child_and_unknown_is_held(self):
        parent, _ = self.transcript(age=1000)
        child, _ = self.transcript(age=0)
        self.bridge.session_links.add("claude:" + parent, "claude:" + child)
        with self.assertRaises(rc.ApiError):
            self.bridge.complete_session(parent)
        with self.assertRaises(rc.ApiError):
            self.bridge.archive(parent, {"archived": True, "reason": "bulk"})
        self.bridge.archive(child, {"archived": True})
        with self.assertRaises(rc.ApiError):
            self.bridge.complete_session(parent)
        self.clock += 300
        self.assertTrue(self.bridge.complete_session(parent)["archived"])

    def test_native_claude_subagent_retains_parent_until_native_close_plus_five_minutes(self):
        parent, transcript = self.transcript(age=1000)
        directory = transcript.parent / transcript.stem / "subagents"
        directory.mkdir(parents=True)
        path = directory / "agent-cli-issued.jsonl"
        path.write_text(json.dumps({"isSidechain": True, "type": "assistant", "message": {
            "content": [{"type": "tool_use", "id": "pending", "name": "Bash"}]}}) + "\n")
        self.scan()
        self.assertFalse(self.flag(parent).get("archived", False))
        path.write_text(json.dumps({"isSidechain": True, "type": "result", "subtype": "success"}) + "\n")
        self.scan()
        self.assertFalse(self.flag(parent).get("archived", False))
        self.clock += 300
        self.scan()
        self.assertTrue(self.flag(parent)["archived"])


if __name__ == "__main__":
    unittest.main()
