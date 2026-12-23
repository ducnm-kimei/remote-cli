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
from contextlib import nullcontext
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

    def snapshot(self, key=None):
        return rc.Bridge.relation_snapshot(mock.Mock(session_links=self.links), key)

    def test_scoped_snapshot_uses_lineage_and_only_the_root_opener_chain(self):
        root = "opencode:ses_root"
        branch = [
            ("codex:caller", "opencode:launcher"),
            ("opencode:launcher", root),
            (root, "claude:acct:old"),
            ("claude:acct:new", "opencode:ses_leaf"),
            ("opencode:ses_previous", "codex:worker"),
        ]
        self.links.add_many([*branch, ("opencode:launcher", "codex:sibling"),
                             *(("codex:other-%d" % i, "claude:acct:worker-%d" % i) for i in range(9000))])
        self.links.add_lineage("opencode:ses_previous", root)
        self.links.add_lineage("claude:acct:old", "claude:acct:new")
        with self.links.connect() as db:
            queries = []
            db.set_trace_callback(queries.append)
            with mock.patch.object(self.links, "connect", side_effect=lambda: nullcontext(db)):
                scoped = self.snapshot(root)
        self.assertTrue(scoped["scoped"])
        self.assertEqual({(rc.session_ref(row["opener"]), rc.session_ref(row["opened"]))
                          for row in scoped["edges"]}, set(branch))
        self.assertEqual({rc.session_ref(node) for node in scoped["nodes"]},
                         {key for edge in branch for key in edge} | {"claude:acct:new"})
        self.assertTrue(any("FROM edges" in query for query in queries))
        self.assertTrue(all("WHERE" in query for query in queries if "FROM edges" in query))
        full = self.snapshot()
        self.assertNotIn("scoped", full)
        self.assertEqual(len(full["edges"]), 9006)
        self.assertEqual(self.snapshot("codex:isolated"), {
            "scoped": True, "degraded": False, "edges": [], "nodes": [rc.ref_json("codex:isolated")]})
        self.links.native_unknown_projects.add(self.root / "unreadable")
        self.assertTrue(self.snapshot(root)["degraded"])
        self.assertTrue(self.snapshot()["degraded"])

    def test_scoped_query_validation_and_http_backlog(self):
        self.assertEqual(rc.BridgeHTTPServer.request_queue_size, 128)
        bridge = mock.Mock(relation_key=lambda backend, id: rc.session_ref({"backend": backend, "id": id}))
        bridge.relation_snapshot.side_effect = self.snapshot
        handler = mock.Mock(command="GET")

        for query in ("?backend=claude", "?id=child", "?backend=&id=child", "?backend=unknown&id=child",
                      "?backend=claude&id=", "?backend=claude&id=one&id=two", "?backend=claude&id=%2F",
                      "?other=value"):
            with self.subTest(query=query):
                handler.path = "/session-links" + query
                rc.Handler.dispatch_authorized(handler, bridge)
                self.assertEqual(handler.respond.call_args.args[0], 400)
        bridge.relation_snapshot.assert_not_called()
        for query, key in (("", None), ("?backend=opencode&id=ses_root", "opencode:ses_root")):
            handler.path = "/session-links" + query
            rc.Handler.dispatch_authorized(handler, bridge)
            bridge.relation_snapshot.assert_called_with(key)
            self.assertEqual(handler.respond.call_args.args[0], 200)

    def test_scoped_and_full_checks_agree_with_native_children_takeover_and_lineage(self):
        root, older, newer = "opencode:ses_root", "claude:acct:old", "claude:acct:new"
        leaf, target = "claude:acct:leaf", "opencode:ses_takeover"
        native, managed = "opencode:ses_native", "opencode:ses_managed"
        ledger = [(root, older), (newer, leaf), (root, target), ("codex:other", "claude:acct:other")]
        app_only = [(root, native), (native, managed)]
        self.links.add_many(ledger)
        self.links.add_lineage(older, newer)
        snapshot = self.snapshot(root)
        native_edges = [{"opener": rc.ref_json(parent), "opened": rc.ref_json(child)}
                        for parent, child in app_only]
        full = self.snapshot()["edges"] + native_edges
        scoped = snapshot["edges"] + native_edges

        def check(edges, label, closed, takeover, running):
            # Start both checks with the same database, including release times.
            links = rc.SessionLinks(self.root / label, lambda: self.at)
            with self.links.connect() as source, links.connect() as destination:
                source.backup(destination)
            if running:
                links.add(newer, leaf, pid=12345, started=self.at)
            bridge = mock.Mock(
                session_links=links, relation_closed=lambda key, seen: closed[key],
                relation_key=lambda backend, id: rc.session_ref({"backend": backend, "id": id}),
            )
            body = {"session": rc.ref_json(root), "edges": edges, "protections": [],
                    "states": [{"session": rc.ref_json(key), "closed": closed[key]}
                               for key in (native, managed, target)]}
            if takeover:
                body["takeover"] = rc.ref_json(target)
            with mock.patch.object(rc, "lease_process_started", return_value=self.at):
                return rc.Bridge.relation_check(bridge, body)

        for index, (opened, takeover, running, reason) in enumerate((
                (leaf, False, True, "child_running"),
                (newer, False, False, "child_unarchived"),
                (native, False, False, "child_unarchived"),
                (managed, False, False, "child_unarchived"),
                (target, True, False, "quiet_window"),
                (target, False, False, "child_unarchived"))):
            with self.subTest(opened=opened, takeover=takeover, running=running):
                closed = {key: key != opened for key in (newer, leaf, target, native, managed)}
                result = check(scoped, "scoped-%s" % index, closed, takeover, running)
                self.assertEqual(result, check(full, "full-%s" % index, closed, takeover, running))
                self.assertEqual(result["reason"], reason)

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

    def test_page_parent_query_batches_parameters_and_preserves_backend_ids(self):
        expected = {"claude:account:child-%d" % index: "opencode:ses_parent-%d" % (index % 3)
                    for index in range(1601)}
        with self.links.connect() as db:
            db.executemany("INSERT INTO edges VALUES (?,?)", expected.items())
        with mock.patch.object(self.links, "connect", wraps=self.links.connect) as connect:
            result = self.links.parents([*expected, *expected, "antigravity:agy:missing"])
            self.assertEqual(result, expected)
            self.assertEqual(connect.call_count, 1)
            self.assertEqual(self.links.parents([]), {})
            self.assertEqual(connect.call_count, 1)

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

    def test_takeover_requires_an_existing_direct_edge_and_keeps_source_protection(self):
        root, child, grandchild = "claude:root", "claude:child", "claude:grandchild"
        self.assertTrue(self.check(root, except_opened=child)["blocked"])
        self.links.add(root, child)
        self.links.add(child, grandchild)
        self.closed.update({child: True, grandchild: True})
        self.check(root)
        self.at += 300
        self.assertFalse(self.check(root)["blocked"])
        self.assertTrue(self.check(root, except_opened=grandchild)["blocked"])
        self.links.protect(root, True, None)
        self.assertTrue(self.check(root, except_opened=child)["blocked"])
        self.links.protect(root, False, None)
        self.assertFalse(self.check(root, except_opened=child)["blocked"])

    def test_takeover_does_not_release_the_ordinary_archive_quiet_window(self):
        root, child, sibling = "claude:root", "opencode:ses_child", "antigravity:agy:sibling"
        self.links.add(root, child)
        self.links.add(root, sibling)
        self.closed.update({child: False, sibling: True})
        self.assertEqual(self.check(root, except_opened=child)["readyAt"], self.at + 300)
        self.at += 300
        self.assertEqual(self.check(root, except_opened=child)["readyAt"], self.at)
        self.closed[child] = True
        self.assertEqual(self.check(root)["readyAt"], self.at + 300)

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

    def test_spawned_codex_child_of_managed_runtime_keeps_link_and_environment_cache(self):
        self.bridge.auto_archive_minutes = 0
        parent, _ = self.transcript(age=0)
        native = "22222222-2222-2222-2222-222222222222"
        child = "cdx:" + native
        with self.bridge.lock, self.bridge.db:
            self.bridge.db.execute("INSERT INTO sessions VALUES (?,?)", (child, rc.encode({
                "id": child, "backend": "codex", "directory": str(self.work)})))
        runtime = mock.Mock()
        runtime.process.pid = 100
        runtime.process.poll.return_value = None
        self.bridge.runtimes[parent] = runtime
        self.ps = {
            100: {"ppid": 1, "started": self.clock, "backend": "claude",
                  "nativeId": parent.split(":")[-1], "headless": True},
            200: {"ppid": 100, "started": self.clock, "backend": "codex",
                  "nativeId": native, "headless": True},
        }
        environment = {"CLAUDE_CODE_SESSION_ID": parent.split(":")[-1]}
        try:
            with mock.patch.object(rc, "read_process_environment", return_value=environment) as read:
                self.scan()
                self.scan()
            read.assert_called_once_with(200)
            self.assertEqual(self.bridge.session_links.parent("codex:" + native), "claude:" + parent)
            self.assertIn(child, self.bridge.process_live)
            self.assertEqual(self.bridge.process_environment_cache[200][1], environment)
        finally:
            self.bridge.runtimes.pop(parent, None)

    def request(self, method, path, body):
        if not hasattr(self, "server"):
            self.server = rc.BridgeHTTPServer(0, self.bridge)
            thread = threading.Thread(target=self.server.serve_forever, daemon=True)
            thread.start()
            self.addCleanup(thread.join, 5)
            self.addCleanup(self.server.server_close)
            self.addCleanup(self.server.shutdown)
        connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
        try:
            connection.request(method, path, json.dumps(body), {
                "Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode(),
                "Content-Type": "application/json"})
            response = connection.getresponse()
            return response.status, json.loads(response.read())
        finally:
            connection.close()

    def archive_request(self, sid, **options):
        return self.request("PATCH", "/sessions/" + sid, dict(archived=True, **options))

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

    def test_generated_parent_waits_until_child_archives_then_five_minutes_across_restart(self):
        parent, _ = self.transcript(age=1000)
        child, _ = self.transcript(age=0)
        self.bridge.session_links.add("claude:" + parent, "claude:" + child)
        self.scan()
        self.assertTrue(self.value(parent)["autoArchiveEligible"])
        self.assertFalse(self.flag(parent).get("archived", False))
        self.clock += 300
        self.scan()
        self.assertTrue(self.flag(child)["archived"])
        self.assertFalse(self.flag(parent).get("archived", False))
        self.clock += 299
        self.scan()
        self.assertFalse(self.flag(parent).get("archived", False))
        self.bridge.close()
        self.open()
        self.clock += 1
        original_open = rc.Path.open
        def metadata_only(path, *args, **kwargs):
            self.assertNotEqual(path.suffix, ".jsonl", "Scan reopened a transcript")
            return original_open(path, *args, **kwargs)
        with mock.patch.object(rc.Path, "open", metadata_only):
            self.scan()
        self.assertTrue(self.flag(parent)["archived"])

    def test_manual_archive_closes_tree_and_restore_keeps_parent_interactive(self):
        parent, _ = self.transcript(age=1000)
        child, _ = self.transcript(age=0)
        self.bridge.session_links.add("claude:" + parent, "claude:" + child)
        self.scan()
        self.assertFalse(self.flag(parent).get("archived", False))
        self.bridge.archive(parent, {"archived": True})
        self.assertTrue(self.flag(parent)["archived"])
        self.assertEqual(self.flag(parent)["archivedBy"], "manual")
        self.assertTrue(self.flag(child)["archived"])
        self.assertEqual(self.flag(child)["archivedBy"], "manual")
        self.bridge.archive(parent, {"archived": False})
        self.assertFalse(self.value(parent)["autoArchiveEligible"])
        # A restore starts a new five-minute window, also across a restart.
        self.clock += 240
        self.scan()
        self.assertFalse(self.flag(parent)["archived"])
        self.bridge.close()
        self.open()
        self.clock += 120
        self.scan()
        self.assertTrue(self.flag(child)["archived"])
        # The restored parent archives after its own five-minute window.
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

    def test_handoff_archive_uses_existing_direct_child_across_backends_and_scopes(self):
        for parent_backend, child_backend in (("claude", "claude"), ("claude", "antigravity"),
                                               ("claude", "opencode"), ("antigravity", "claude"),
                                               ("antigravity", "antigravity"), ("antigravity", "opencode")):
            with self.subTest(parent=parent_backend, child=child_backend):
                parent = (self.transcript(age=1000)[0] if parent_backend == "claude" else
                          self.bridge.create({"backend": parent_backend, "directory": str(self.work)})["id"])
                child = ("ses_takeover_" + parent_backend if child_backend == "opencode" else
                         self.transcript(age=0)[0] if child_backend == "claude" else
                         self.bridge.create({"backend": child_backend, "directory": str(self.work)})["id"])
                root = self.bridge.relation_key(parent_backend, parent)
                opened = self.bridge.relation_key(child_backend, child)
                self.bridge.session_links.add(root, opened)
                self.bridge.session_links.add(opened, opened + ":descendant")
                self.bridge.session_links.protect(opened, True, None)
                before = self.bridge.relation_snapshot()["edges"]
                # Unscoped Claude UUIDs must address the same ledger node as the app ID.
                takeover = {"backend": child_backend,
                            "id": child.split(":")[-1] if child_backend == "claude" else child}
                status, check = self.request("POST", "/session-links/check", {
                    "session": {"backend": parent_backend, "id": parent}, "takeover": takeover})
                self.assertEqual(status, 200)
                self.assertFalse(check["blocked"])
                status, result = self.archive_request(parent, reason="handoff", takeover=takeover)
                self.assertEqual(status, 200, result)
                self.assertTrue(result["archived"])
                self.assertEqual(self.flag(parent)["archiveReason"], "handoff")
                self.assertEqual(self.flag(parent)["archivedBy"], "auto")
                self.assertEqual(self.bridge.relation_snapshot()["edges"], before)
                self.assertFalse(self.flag(child).get("archived", False))

    def test_new_handoff_without_ownership_edge_archives_only_a_leaf_and_keeps_ledger(self):
        leaf, _ = self.transcript(age=1000)
        parent, _ = self.transcript(age=1000)
        child, _ = self.transcript(age=0)
        self.bridge.session_links.add(self.bridge.relation_key("claude", parent), self.bridge.relation_key("claude", child))
        before = self.bridge.relation_snapshot()["edges"]
        status, result = self.archive_request(leaf, reason="handoff")
        self.assertEqual(status, 200, result)
        self.assertTrue(result["archived"])
        status, result = self.archive_request(parent, reason="handoff")
        self.assertEqual((status, result["error"]["code"]), (409, "session_children_open"))
        self.assertEqual(self.bridge.relation_snapshot()["edges"], before)

    def test_handoff_keeps_siblings_other_descendants_and_their_quiet_window(self):
        parent, _ = self.transcript(age=1000)
        child, _ = self.transcript(age=0)
        sibling, _ = self.transcript(age=0)
        grandchild, _ = self.transcript(age=0)
        root = self.bridge.relation_key("claude", parent)
        opened = self.bridge.relation_key("claude", child)
        other = self.bridge.relation_key("claude", sibling)
        self.bridge.session_links.add(root, opened)
        self.bridge.session_links.add(root, other)
        self.bridge.session_links.add(other, self.bridge.relation_key("claude", grandchild))
        self.bridge.session_links.protect(opened, True, None)
        before = self.bridge.relation_snapshot()["edges"]
        for target in (child, grandchild, parent, "00000000-0000-0000-0000-000000000086"):
            status, result = self.archive_request(parent, reason="handoff", takeover={"backend": "claude", "id": target})
            self.assertEqual((status, result["error"]["code"]), (409, "session_children_open"))
            self.assertFalse(self.flag(parent).get("archived", False))
        self.bridge.archive(sibling, {"archived": True})
        takeover = {"backend": "claude", "id": child}
        self.assertEqual(self.archive_request(parent, reason="handoff", takeover=takeover)[0], 409)
        self.bridge.archive(grandchild, {"archived": True})
        self.assertEqual(self.archive_request(parent, reason="handoff", takeover=takeover)[0], 409)
        self.clock += 299
        self.assertEqual(self.archive_request(parent, reason="handoff", takeover=takeover)[0], 409)
        self.clock += 1
        self.assertEqual(self.archive_request(parent, reason="handoff", takeover=takeover)[0], 200)
        self.assertEqual(self.bridge.relation_snapshot()["edges"], before)

    def test_handoff_takeover_does_not_bypass_busy_or_permission(self):
        parent, _ = self.transcript(age=1000)
        child, _ = self.transcript(age=0)
        root, opened = self.bridge.relation_key("claude", parent), self.bridge.relation_key("claude", child)
        self.bridge.session_links.add(root, opened)
        self.bridge.session_links.protect(opened, True, None)
        takeover = {"backend": "claude", "id": child}
        try:
            with self.bridge.lock:
                self.bridge.runtimes[parent] = mock.Mock(status="busy", process=None, stopping=False)
            status, result = self.archive_request(parent, reason="handoff", takeover=takeover)
            self.assertEqual((status, result["error"]["code"]), (409, "session_busy"))
            with self.bridge.lock:
                self.bridge.runtimes.pop(parent)
                self.bridge.pending["fixture"] = {"request": {"sessionId": parent}}
            status, result = self.archive_request(parent, reason="handoff", takeover=takeover)
            self.assertEqual((status, result["error"]["code"]), (409, "session_busy"))
        finally:
            with self.bridge.lock:
                self.bridge.runtimes.pop(parent, None)
                self.bridge.pending.pop("fixture", None)
        self.assertFalse(self.flag(parent).get("archived", False))

    def test_handoff_keeps_source_pin_and_presence_protection(self):
        parent, _ = self.transcript(age=1000)
        child, _ = self.transcript(age=0)
        root = self.bridge.relation_key("claude", parent)
        self.bridge.session_links.add(root, self.bridge.relation_key("claude", child))
        for pinned, until in ((True, None), (False, self.clock + 60)):
            with self.subTest(pinned=pinned, until=until):
                self.bridge.session_links.protect(root, pinned, until)
                status, result = self.archive_request(parent, reason="handoff", takeover={"backend": "claude", "id": child})
                self.assertEqual((status, result["error"]["code"]), (409, "session_children_open"))
                self.assertFalse(self.flag(parent).get("archived", False))

    def test_only_handoff_uses_takeover_and_invalid_references_never_create_edges(self):
        parent, _ = self.transcript(age=1000)
        child, _ = self.transcript(age=0)
        self.bridge.session_links.add(self.bridge.relation_key("claude", parent), self.bridge.relation_key("claude", child))
        self.bridge.session_links.protect(self.bridge.relation_key("claude", child), True, None)
        takeover = {"backend": "claude", "id": child}
        before = self.bridge.relation_snapshot()["edges"]
        for reason, code in (("bulk", "session_children_open"), ("completed", "session_busy")):
            status, result = self.archive_request(parent, reason=reason, takeover=takeover,
                                                  expectedUpdatedAt=self.value(parent)["updatedAt"])
            self.assertEqual((status, result["error"]["code"]), (409, code))
            self.assertFalse(self.flag(parent).get("archived", False))
        for target in (child, child.split(":")[-1]):
            self.assertEqual(self.archive_request(parent, takeover={"backend": "claude", "id": target})[0], 200)
            self.assertEqual(self.flag(parent)["archivedBy"], "manual")
            self.bridge.archive(parent, {"archived": False})
        for invalid in (None, child, {"backend": "unknown", "id": child}, {"backend": "claude"},
                        {"backend": "claude", "id": child, "extra": True},
                        *({"backend": "claude", "id": value} for value in (None, 86, True, [], {}))):
            status, result = self.archive_request(parent, reason="handoff", takeover=invalid)
            self.assertEqual((status, result["error"]["code"]), (400, "invalid_relationship"))
        leaf, _ = self.transcript(age=0)
        status, result = self.archive_request(leaf, reason="handoff", takeover=takeover)
        self.assertEqual((status, result["error"]["code"]), (409, "session_children_open"))
        self.assertFalse(self.flag(leaf).get("archived", False))
        self.assertEqual(self.bridge.relation_snapshot()["edges"], before)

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

    def test_paged_parent_metadata_uses_batch_and_preserves_cross_backend_and_same_backend(self):
        self.bridge.auto_archive_minutes = 0
        # 157: a headless child in the opener's workspace is a progress card, not a
        # row, so this tree/metadata test uses interactive children.
        parent, _ = self.transcript(automated=False)
        child, _ = self.transcript(automated=False)
        cross, _ = self.transcript(automated=False)
        root = self.bridge.relation_key("claude", parent)
        self.bridge.session_links.add(root, self.bridge.relation_key("claude", child))
        self.bridge.session_links.add("antigravity:agy:external", self.bridge.relation_key("claude", cross))
        self.scan()
        links = self.bridge.session_links
        with mock.patch.object(links, "parent", side_effect=AssertionError("Per-session parent lookup")), \
                mock.patch.object(links, "parents", wraps=links.parents) as parents:
            rows, cursor = self.bridge.session_page(archived=None)
            self.assertIsNone(cursor)
            self.assertEqual(parents.call_count, 1)
        result = {row["id"]: row.get("parentSessionId") for row in rows}
        self.assertEqual(result, {parent: None, child: parent, cross: "antigravity:agy:external"})

    def test_native_discovery_io_failure_keeps_list_and_archive_gate_until_successful_scan(self):
        parent, transcript = self.transcript(age=1000)
        directory = transcript.parent / transcript.stem / "subagents"
        directory.mkdir(parents=True)
        path = directory / "agent-pending.jsonl"
        path.write_text('{"type":"assistant","message":{"content":[{"type":"tool_use","id":"pending"}]}}\n')
        self.scan()
        child = self.bridge.relation_key("claude", parent) + ":agent-pending"
        self.assertFalse(self.bridge.relation_closed(child))
        original_scan, original_discover = rc.os.scandir, self.bridge.discover_native_children
        for location in (transcript.parent, transcript.parent / transcript.stem, directory):
            for error in (FileNotFoundError, PermissionError):
                with self.subTest(location=location.name, error=error):
                    def scandir(value):
                        if Path(value) == location:
                            raise error("Synthetic scan failure")
                        return original_scan(value)

                    def discover(indexes):
                        with mock.patch.object(rc.os, "scandir", side_effect=scandir):
                            return original_discover(indexes)

                    with mock.patch.object(self.bridge, "discover_native_children", side_effect=discover):
                        self.scan()
                        self.assertIn(parent, {row["id"] for row in self.bridge.sessions(archived=None)})
                        status, result = self.archive_request(parent, reason="handoff")
                        self.assertEqual((status, result["error"]["code"]), (409, "session_children_open"))
                    self.assertTrue(self.bridge.relation_snapshot()["degraded"])
                    self.bridge.discover_native_children({})
                    self.assertTrue(self.bridge.relation_snapshot()["degraded"])
                    self.scan()
                    self.assertFalse(self.bridge.relation_snapshot()["degraded"])
        self.assertFalse(self.flag(parent).get("archived", False))
        path.write_text('{"type":"result","subtype":"success"}\n')
        self.scan()
        self.clock += 300
        self.scan()
        self.assertTrue(self.flag(parent)["archived"])

    def test_missing_native_file_needs_accessible_containing_directory_as_deletion_evidence(self):
        parent, transcript = self.transcript()
        directory = transcript.parent / transcript.stem / "subagents"
        directory.mkdir(parents=True)
        path = directory / "agent-pending.jsonl"
        path.write_text('{"type":"assistant"}\n')
        self.scan()
        child = self.bridge.relation_key("claude", parent) + ":agent-pending"
        renamed = directory.with_name("unavailable")
        directory.rename(renamed)
        self.assertIsNone(self.bridge.relation_closed(child))
        directory.parent.mkdir(exist_ok=True)
        renamed.rename(directory)
        path.unlink()
        self.assertTrue(self.bridge.relation_closed(child))


if __name__ == "__main__":
    unittest.main()
