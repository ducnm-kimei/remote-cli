"""128: daemon-owned `claude --bg` sessions get one controllable rcc attach."""

import json
import importlib.machinery
import importlib.util
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import uuid
from unittest import mock

from test_bridge import ROOT, rc

UUID = "22222222-2222-2222-2222-222222222222"
SHORT = UUID[:8]


class Harness(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="bg-", dir=ROOT / "bridge")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.home = self.root / "home"
        self.config = self.home / ".claude"
        (self.config / "sessions").mkdir(parents=True)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.rcc_dir = self.root / "rcc-bin"
        self.rcc_dir.mkdir()
        self.attach_record = self.root / "attach.txt"
        self.claude_record = self.root / "claude.txt"
        self.fake_claude = self.bin / "claude"
        self.fake_claude.write_text(
            "#!/bin/sh\n"
            'printf "%s\\n" "$*" >> "$CLAUDE_RECORD"\n'
            'if [ "$1" = "agents" ]; then printf "%s\\n" "${FAKE_AGENTS:-[]}"; exit 0; fi\n'
            'if [ "$1" = "stop" ]; then exit 0; fi\n'
            'if [ "$1" = "--bg" ]; then printf "started %s\\n" "$FAKE_BG_ID"; exit 0; fi\n'
            'if [ "$1" = "attach" ]; then\n'
            '  case "$2" in *-*-*-*) exit 1;; *) exit 0;; esac\n'
            'fi\n'
            "exit 0\n")
        self.fake_claude.chmod(0o755)
        self.fake_rcc = self.rcc_dir / "rcc"
        self.fake_rcc.write_text(
            "#!/bin/sh\n"
            "# remote-cli rcc test fake\n"
            'printf "%s\\n" "$*" >> "$ATTACH_RECORD"\n'
            'case "$3" in *-*-*-*) exit 1;; esac\n'
            'if [ -n "${FAKE_RCC_SLEEP:-}" ]; then sleep "$FAKE_RCC_SLEEP"; fi\n'
            'exit "${FAKE_RCC_EXIT:-0}"\n')
        self.fake_rcc.chmod(0o755)
        self.environment = {"PATH": str(self.rcc_dir) + os.pathsep + os.environ.get("PATH", ""),
                            "HOME": str(self.home), "CLAUDE_CONFIG_DIR": str(self.config),
                            "ATTACH_RECORD": str(self.attach_record), "CLAUDE_RECORD": str(self.claude_record)}
        patch = mock.patch.dict(os.environ, self.environment, clear=False)
        patch.start()
        self.addCleanup(patch.stop)
        self.addCleanup(self.reap)
        self.spawned = []
        worker = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"])
        self.spawned.append(worker)
        deadline = time.monotonic() + 5
        self.worker_started = None
        while self.worker_started is None and time.monotonic() < deadline:
            self.worker_started = rc.process_started(worker.pid)
            time.sleep(0.01)
        self.worker_pid = worker.pid

    def reap(self):
        for process in self.spawned:
            try:
                if process.poll() is None:
                    process.kill()
                    process.wait(timeout=2)
            except OSError:
                pass

    def bridge(self):
        bridge = mock.Mock()
        bridge.accounts = {"acct": {"id": "acct", "configDir": str(self.config), "hidden": False}}
        bridge.claude_signals = {"acct": rc.ClaudeSignals(self.config)}
        bridge.binary = str(self.fake_claude)
        bridge.claude_disabled = False
        bridge.signal_snapshots = {}
        bridge.terminal_queue = mock.Mock(directory=self.home / ".remotecli" / "pty")
        bridge.session_links = rc.SessionLinks(self.home / "state")
        bridge.account_environment = lambda aid: dict(os.environ)
        bridge.account_for = lambda session: "acct"
        bridge.log = mock.Mock()
        return bridge

    def registry(self, native, pid=None, kind="bg", started=None, **extra):
        pid = self.worker_pid if pid is None else pid
        (self.config / "sessions" / (str(pid) + ".json")).write_text(json.dumps(dict(
            {"pid": pid, "procStart": self.worker_started if started is None else started,
             "sessionId": native, "status": "idle", "kind": kind,
             "cwd": str(self.root)}, **extra)))

    def lines(self, path):
        return path.read_text().splitlines() if path.exists() else []

    def wait_for(self, predicate, seconds=5):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if predicate():
                return
            time.sleep(0.02)
        self.fail("condition not met")


class AttachTest(Harness):
    def test_bg_without_attach_spawns_once_and_does_not_duplicate(self):
        self.registry(UUID)
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
            attachments.sync()
            attachments.sync()
            attachments.sync()
            self.wait_for(lambda: self.lines(self.attach_record))
        self.assertEqual(self.lines(self.attach_record), ["claude attach " + SHORT])
        attachments.close()

    def test_dead_attach_is_spawned_again(self):
        self.registry(UUID)
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
            attachments.sync()
            self.wait_for(lambda: self.lines(self.attach_record))
            record = attachments.children[("acct", UUID)]
            record["process"].kill()
            record["process"].wait(timeout=2)
            record["started"] -= 10  # It ran long enough to be a real failure, not a bad CLI.
            attachments.sync()
            self.wait_for(lambda: len(self.lines(self.attach_record)) == 2)
        self.assertEqual(self.lines(self.attach_record), ["claude attach " + SHORT] * 2)
        attachments.close()

    def test_quick_failure_retries_are_bounded_and_logged(self):
        self.registry(UUID)
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        attachments.retry_base = 0.05
        with mock.patch.dict(os.environ, {"FAKE_RCC_EXIT": "1"}):
            attachments.sync()
            self.wait_for(lambda: len(self.lines(self.attach_record)) >= 4, seconds=5)
            count = len(self.lines(self.attach_record))
            attachments.sync()
            time.sleep(0.3)
        self.assertEqual(len(self.lines(self.attach_record)), count)
        self.assertEqual(count, 4)
        logs = bridge.log.info.call_args_list
        self.assertTrue(any(call.args == ("sessions.bg_attach status=failed code=%d reason=%s",
                                          1, "other")
                            for call in logs))
        self.assertFalse(any("status=started" in str(call) for call in logs))
        attachments.close()

    def test_bridge_puts_the_found_cli_directory_on_path(self):
        self.fake_rcc.write_text(
            "#!/bin/sh\n"
            "# remote-cli rcc test fake\n"
            'command -v claude > "$ATTACH_RECORD" || exit 65\n'
            'if [ -n "${FAKE_RCC_SLEEP:-}" ]; then sleep "$FAKE_RCC_SLEEP"; fi\n')
        self.fake_rcc.chmod(0o755)
        self.registry(UUID)
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
            attachments.sync()
            self.wait_for(lambda: self.lines(self.attach_record))
            self.assertEqual(attachments.children[("acct", UUID)]["process"].poll(), None)
        self.assertEqual(self.lines(self.attach_record), [str(self.fake_claude)])
        attachments.close()

    def test_cli_not_found_is_logged_and_stops_retrying(self):
        self.registry(UUID)
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        attachments.retry_base = 0.05
        with mock.patch.dict(os.environ, {"FAKE_RCC_EXIT": "65"}):
            attachments.sync()
            self.wait_for(lambda: ("acct", UUID) in attachments.missing)
            time.sleep(0.3)
        self.assertEqual(len(self.lines(self.attach_record)), 1)
        self.assertTrue(any(call.args == ("sessions.bg_attach status=failed code=%d reason=%s",
                                          65, "cli_not_found")
                            for call in bridge.log.info.call_args_list))
        self.assertEqual(attachments.missing[("acct", UUID)], str(self.fake_claude))
        attachments.close()

    def test_cli_not_found_retries_after_the_path_changes(self):
        self.registry(UUID)
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        with mock.patch.dict(os.environ, {"FAKE_RCC_EXIT": "65"}):
            attachments.sync()
            self.wait_for(lambda: ("acct", UUID) in attachments.missing)
        moved = self.root / "moved" / "claude"
        moved.parent.mkdir()
        moved.write_text("#!/bin/sh\nexit 0\n")
        moved.chmod(0o755)
        bridge.binary = str(moved)
        with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
            attachments.sync()
            self.wait_for(lambda: len(self.lines(self.attach_record)) == 2)
            self.assertNotIn(("acct", UUID), attachments.missing)
        attachments.close()

    def test_agents_json_also_creates_an_attach(self):
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        agents = [{"kind": "background", "id": "abc12345", "sessionId": UUID,
                   "pid": self.worker_pid, "cwd": str(self.root),
                   "startedAt": self.worker_started, "name": "fixture", "state": "working"}]
        with mock.patch.dict(os.environ, {"FAKE_AGENTS": json.dumps(agents)}):
            attachments.sync()
            self.wait_for(lambda: self.lines(self.attach_record))
        self.assertEqual(self.lines(self.attach_record), ["claude attach abc12345"])
        attachments.close()

    def test_duplicate_short_ids_are_skipped_not_guessed(self):
        first = "55555555-1111-1111-1111-111111111111"
        second = "55555555-2222-2222-2222-222222222222"
        agents = [
            {"kind": "background", "sessionId": first, "pid": self.worker_pid, "cwd": str(self.root)},
            {"kind": "background", "sessionId": second, "pid": self.worker_pid, "cwd": str(self.root)},
        ]
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        with mock.patch.dict(os.environ, {"FAKE_AGENTS": json.dumps(agents)}):
            attachments.sync()
            attachments.sync()
        time.sleep(0.1)
        self.assertEqual(self.lines(self.attach_record), [])
        self.assertTrue(any(call.args == ("sessions.bg_attach status=ambiguous",)
                            for call in bridge.log.info.call_args_list))
        attachments.close()

    def test_rcc_resolves_short_id_to_full_uuid(self):
        loader = importlib.machinery.SourceFileLoader("rcc_under_test", str(ROOT / "bridge" / "rcc"))
        spec = importlib.util.spec_from_loader(loader.name, loader)
        module = importlib.util.module_from_spec(spec)
        loader.exec_module(module)
        agents = [{"kind": "background", "id": "abc12345", "sessionId": UUID,
                   "pid": self.worker_pid, "cwd": str(self.root)}]
        with mock.patch.dict(os.environ, {"FAKE_AGENTS": json.dumps(agents)}):
            self.assertEqual(module.resolve_short_session(str(self.fake_claude), str(self.config),
                                                          "abc12345"), UUID)
            self.assertEqual(module.resolve_short_session(str(self.fake_claude), str(self.config),
                                                          UUID), UUID)
        agents[0].pop("id")
        with mock.patch.dict(os.environ, {"FAKE_AGENTS": json.dumps(agents)}):
            self.assertEqual(module.resolve_short_session(str(self.fake_claude), str(self.config),
                                                          UUID[:8]), UUID)

    def test_started_logged_only_after_the_process_survives(self):
        self.registry(UUID)
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        attachments.started_after = 0.2
        started = lambda: any(call.args == ("sessions.bg_attach account=%s status=started", "acct")
                              for call in bridge.log.info.call_args_list)
        with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
            attachments.sync()
            self.wait_for(lambda: self.lines(self.attach_record))
            attachments.sync()
            time.sleep(0.1)
            self.assertFalse(started())
            self.wait_for(started, seconds=3)
        attachments.close()

    def test_only_live_background_agents_are_attached(self):
        attached = UUID
        blocked = "33333333-3333-3333-3333-333333333333"
        interactive = "44444444-4444-4444-4444-444444444444"
        agents = [
            {"kind": "background", "id": "live0001", "sessionId": attached, "pid": self.worker_pid,
             "cwd": str(self.root), "state": "working", "status": "idle"},
            {"kind": "background", "id": "blocked1", "sessionId": blocked,
             "cwd": str(self.root), "state": "blocked", "startedAt": self.worker_started - 86400 * 40},
            {"kind": "interactive", "id": "interact", "sessionId": interactive, "pid": self.worker_pid,
             "cwd": str(self.root), "state": "working"},
        ]
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        with mock.patch.dict(os.environ, {"FAKE_AGENTS": json.dumps(agents)}):
            attachments.sync()
            self.wait_for(lambda: self.lines(self.attach_record))
        self.assertEqual(self.lines(self.attach_record), ["claude attach live0001"])
        self.assertTrue(any(call.args == ("sessions.bg_attach status=skipped count=%d", 1)
                            for call in bridge.log.info.call_args_list))
        attachments.close()

    def test_registry_without_a_live_process_is_not_attached(self):
        self.registry(UUID, pid=999999, started=1)
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        attachments.sync()
        time.sleep(0.1)
        self.assertEqual(self.lines(self.attach_record), [])
        self.assertTrue(any(call.args == ("sessions.bg_attach status=skipped count=%d", 1)
                            for call in bridge.log.info.call_args_list))
        attachments.close()

    def test_registry_parent_becomes_the_child_relation(self):
        parent = str(uuid.uuid4())
        self.registry(UUID, parentSessionId=parent)
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        attachments.sync()
        self.assertEqual(bridge.session_links.parent("claude:acct:" + UUID), "claude:acct:" + parent)
        attachments.close()


class PolicyTest(Harness):
    def sync_with(self, directory, policy=None):
        self.registry(UUID, cwd=str(self.root / directory))
        bridge = self.bridge()
        if policy is not None:
            bridge.attach_policy = policy
        attachments = rc.BackgroundAttachments(bridge)
        try:
            with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
                attachments.sync()
                # sync() spawns synchronously; children is the authoritative
                # state, so a slow fake launcher cannot change the outcome.
                if attachments.children.get(("acct", UUID)) is not None:
                    self.wait_for(lambda: self.lines(self.attach_record))
            return self.lines(self.attach_record)
        finally:
            attachments.close()

    def test_leader_directory_attaches(self):
        self.assertEqual(self.sync_with("wcrm-cook2-S25"), ["claude attach " + SHORT])

    def test_task_directory_is_not_auto_attached(self):
        self.assertEqual(self.sync_with("wcrm-cook2-S25-07"), [])

    def test_unmatched_directory_attaches(self):
        self.assertEqual(self.sync_with("plain-project"), ["claude attach " + SHORT])

    def test_all_policy_attaches_task_directories(self):
        self.assertEqual(self.sync_with("wcrm-cook2-S25-07", rc.AttachPolicy(policy="all")),
                         ["claude attach " + SHORT])

    def test_none_policy_attaches_nothing(self):
        self.assertEqual(self.sync_with("wcrm-cook2-S25", rc.AttachPolicy(policy="none")), [])

    def test_invalid_regex_config_falls_back_to_defaults(self):
        config = self.home / ".config" / "remote-cli"
        config.mkdir(parents=True)
        path = config / "attach.json"
        path.write_text(json.dumps({"policy": "none", "leaderDirectoryPattern": "("}))
        path.chmod(0o600)
        log = mock.Mock()
        policy = rc.load_attach_policy(self.home, log)
        self.assertEqual(policy.policy, "leaders")
        self.assertTrue(policy.auto_attach("/work/wcrm-cook2-S25"))
        self.assertFalse(policy.auto_attach("/work/wcrm-cook2-S25-07"))
        log.info.assert_called_once()

    def test_config_file_is_read(self):
        config = self.home / ".config" / "remote-cli"
        config.mkdir(parents=True)
        path = config / "attach.json"
        path.write_text(json.dumps({"policy": "all"}))
        path.chmod(0o600)
        policy = rc.load_attach_policy(self.home)
        self.assertTrue(policy.auto_attach("/work/wcrm-cook2-S25-07"))


class ManualAttachTest(Harness):
    def session(self):
        return {"id": "claude:acct:" + UUID, "nativeId": UUID, "backend": "claude",
                "account": "acct", "directory": str(self.root / "wcrm-cook2-S25-07")}

    def manual(self, policy=rc.AttachPolicy(policy="none")):
        self.registry(UUID)
        bridge = self.bridge()
        bridge.attach_policy = policy
        attachments = rc.BackgroundAttachments(bridge)
        return attachments

    def test_attach_spawns_once_even_for_a_task(self):
        attachments = self.manual()
        try:
            with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
                first = attachments.attach(self.session())
                self.wait_for(lambda: self.lines(self.attach_record))
                second = attachments.attach(self.session())
            self.assertEqual(first["status"], "started")
            self.assertEqual(second["status"], "already")
            self.assertEqual(self.lines(self.attach_record), ["claude attach " + SHORT])
        finally:
            attachments.close()

    def test_attach_rejects_a_dead_session(self):
        self.registry(UUID, pid=999999, started=1)
        bridge = self.bridge()
        bridge.attach_policy = rc.AttachPolicy(policy="none")
        attachments = rc.BackgroundAttachments(bridge)
        try:
            with self.assertRaises(rc.ApiError):
                attachments.attach(self.session())
            self.assertEqual(self.lines(self.attach_record), [])
        finally:
            attachments.close()

    def test_detach_stops_bridge_attach_and_does_not_rebuild(self):
        attachments = self.manual()
        try:
            with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
                attachments.attach(self.session())
                self.wait_for(lambda: self.lines(self.attach_record))
                result = attachments.detach(self.session())
                self.assertTrue(result["detached"])
                attachments.sync()
                # sync() would attach synchronously; no child means no rebuild.
                self.assertNotIn(("acct", UUID), attachments.children)
            self.assertEqual(self.lines(self.attach_record), ["claude attach " + SHORT])
        finally:
            attachments.close()

    def test_detach_without_a_bridge_attach_is_reported(self):
        attachments = self.manual()
        try:
            result = attachments.detach(self.session())
            self.assertFalse(result["detached"])
        finally:
            attachments.close()


class WatcherAttachTest(Harness):
    def bridge_object(self):
        bridge = rc.Bridge("fixture", state=self.root / "state", home=self.home,
                           alias_output="", binary=str(self.fake_claude), agy_binary=False)
        self.addCleanup(bridge.close)
        self.wait_for(lambda: bridge.live_watcher.state)
        return bridge

    def test_new_bg_registry_is_attached_by_the_watcher(self):
        self.bridge_object()
        with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
            self.registry(UUID)
            self.wait_for(lambda: self.lines(self.attach_record), seconds=3)
        self.assertEqual(self.lines(self.attach_record), ["claude attach " + SHORT])

    def test_existing_attach_is_not_rebuilt_by_a_registry_change(self):
        self.bridge_object()
        with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
            self.registry(UUID)
            self.wait_for(lambda: self.lines(self.attach_record), seconds=3)
            self.registry(UUID, status="busy")
            time.sleep(2.0)
        self.assertEqual(self.lines(self.attach_record), ["claude attach " + SHORT])

    def test_dead_registry_pid_is_never_attached(self):
        self.bridge_object()
        self.registry(UUID, pid=999999, started=1)
        time.sleep(2.0)
        self.assertEqual(self.lines(self.attach_record), [])

    def test_many_sessions_share_one_agents_call(self):
        first = str(uuid.uuid4())
        second = str(uuid.uuid4())
        agents = [
            {"kind": "bg", "id": "aaa11111", "sessionId": first,
             "pid": self.worker_pid, "cwd": str(self.root)},
            {"kind": "bg", "id": "bbb22222", "sessionId": second,
             "pid": os.getpid(), "cwd": str(self.root)},
        ]
        self.bridge_object()
        with mock.patch.dict(os.environ, {"FAKE_AGENTS": json.dumps(agents),
                                          "FAKE_RCC_SLEEP": "30"}):
            self.registry(first)
            self.registry(second, pid=os.getpid(), started=rc.process_started(os.getpid()))
            self.wait_for(lambda: len(self.lines(self.attach_record)) == 2, seconds=4)
            calls = [line for line in self.lines(self.claude_record) if line.startswith("agents --json")]
        self.assertEqual(len(calls), 1)

    def test_hanging_agents_json_does_not_hold_the_bridge_lock(self):
        entered = threading.Event()

        def slow_agents(*args, **kwargs):
            entered.set()
            time.sleep(1.5)
            return {}

        bridge = self.bridge_object()
        with mock.patch.object(rc, "claude_background_agents", side_effect=slow_agents), \
                mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
            self.registry(UUID)
            self.assertTrue(entered.wait(3))
            started = time.monotonic()
            with bridge.lock:
                pass
            self.assertLess(time.monotonic() - started, 0.5)
            self.wait_for(lambda: self.lines(self.attach_record), seconds=5)
        self.assertEqual(self.lines(self.attach_record), ["claude attach " + SHORT])


class WrapperTest(Harness):
    def test_wrapped_claude_bg_spawns_attach_and_links_opener(self):
        parent = str(uuid.uuid4())
        account = rc.account_id(self.config.resolve())
        with mock.patch.dict(os.environ, {"FAKE_BG_ID": UUID}):
            code = rc.track_background(["--bg", "PRIVATE PROMPT"], str(self.fake_claude), "claude:" + parent,
                                       str(self.home / "state"))
        self.assertEqual(code, 0)
        self.wait_for(lambda: self.lines(self.attach_record) == ["claude attach " + SHORT])
        self.assertEqual(rc.SessionLinks(self.home / "state").parent("claude:" + account + ":" + UUID),
                         "claude:" + account + ":" + parent)
        self.assertNotIn("PRIVATE PROMPT", "".join(self.lines(self.attach_record)))

    def test_wrapped_claude_bg_links_opencode_parent(self):
        parent = "opencode:ses_parent"
        account = rc.account_id(self.config.resolve())
        state = self.home / "state"
        with mock.patch.dict(os.environ, {"FAKE_BG_ID": UUID}):
            code = rc.track_background(["--bg", "prompt"], str(self.fake_claude), parent, str(state))
        self.assertEqual(code, 0)
        self.assertEqual(rc.SessionLinks(state).parent("claude:" + account + ":" + UUID), parent)


class StopTest(Harness):
    def setUp(self):
        super().setUp()
        self.processes = {}
        for patch in (mock.patch.object(rc, "process_snapshot", side_effect=lambda: self.processes),):
            patch.start()
            self.addCleanup(patch.stop)

    def test_closing_a_bg_session_uses_claude_stop_not_a_signal(self):
        native = str(uuid.uuid4())
        bridge = rc.Bridge("fixture", state=self.root / "state", home=self.home,
                           alias_output="", binary=str(self.fake_claude), agy_binary=False)
        self.addCleanup(bridge.close)
        aid = bridge.default_account
        sid = aid + ":" + native
        value = {"id": sid, "backend": "claude", "title": "Bg", "directory": str(self.root),
                 "createdAt": rc.now(), "updatedAt": rc.now(), "nativeId": native,
                 "origin": "desktop", "status": "idle", "state": "idle", "account": aid}
        with bridge.lock, bridge.db:
            bridge.db.execute("INSERT OR REPLACE INTO sessions VALUES (?,?)", (sid, rc.encode(value)))
        with mock.patch.object(bridge.bg_attachments, "is_background", return_value=True), \
                mock.patch.object(bridge, "_force_stop_external") as external:
            bridge.force_archive(sid)
        external.assert_not_called()
        self.assertIn("stop " + native, self.lines(self.claude_record))
        self.assertTrue(bridge.flag(sid)["archived"])


class FreshAttachTest(Harness):
    def snapshots(self, native):
        return {"acct": (True, {native: {"liveKind": "bg"}}, {})}

    def processes(self):
        return {self.worker_pid: {"ppid": 1, "started": self.worker_started,
                                  "backend": "claude", "nativeId": UUID}}

    def test_stale_snapshot_cannot_reopen_a_stopped_session(self):
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        try:
            with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
                attachments.sync(self.snapshots(UUID), self.processes())
                attachments.sync(self.snapshots(UUID), self.processes())
            time.sleep(0.2)
            self.assertEqual(self.lines(self.attach_record), [])
        finally:
            attachments.close()

    def test_automatic_attach_currently_needs_a_fresh_directory(self):
        self.registry(UUID, cwd=None)
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        try:
            with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
                attachments.sync(self.snapshots(UUID), self.processes())
            time.sleep(0.2)
            self.assertEqual(self.lines(self.attach_record), [])
        finally:
            attachments.close()

    def test_live_registry_with_a_directory_still_attaches_from_a_stale_snapshot(self):
        self.registry(UUID)
        bridge = self.bridge()
        attachments = rc.BackgroundAttachments(bridge)
        try:
            with mock.patch.dict(os.environ, {"FAKE_RCC_SLEEP": "30"}):
                attachments.sync(self.snapshots(UUID), self.processes())
                self.wait_for(lambda: self.lines(self.attach_record))
            self.assertEqual(self.lines(self.attach_record), ["claude attach " + SHORT])
        finally:
            attachments.close()


class CliPathTest(unittest.TestCase):
    def test_cli_directory_and_local_bin_lead_without_duplicates(self):
        with tempfile.TemporaryDirectory(prefix="cli-path-") as temp:
            root = Path(temp)
            home = root / "home"
            local_bin = home / ".local" / "bin"
            local_bin.mkdir(parents=True)
            binary = root / "elsewhere" / "claude"
            binary.parent.mkdir()
            binary.write_text("#!/bin/sh\n")
            environment = {"PATH": os.pathsep.join(
                ["/usr/bin", str(binary.parent), "/bin", "/bin"])}
            with mock.patch.dict(os.environ, {"HOME": str(home)}):
                result = rc.cli_environment(environment, str(binary))
        parts = result["PATH"].split(os.pathsep)
        self.assertEqual(parts[:2], [str(binary.parent), str(local_bin)])
        self.assertIn("/usr/bin", parts)
        self.assertEqual(parts.count("/bin"), 1)
        self.assertEqual(len(parts), len(set(parts)))
        self.assertEqual(result["RCC_CLI_DIR"], str(binary.parent))

    def test_missing_local_bin_is_not_added(self):
        with tempfile.TemporaryDirectory(prefix="cli-path-") as temp:
            root = Path(temp)
            binary = root / "bin" / "claude"
            binary.parent.mkdir()
            binary.write_text("#!/bin/sh\n")
            with mock.patch.dict(os.environ, {"HOME": str(root / "home")}):
                result = rc.cli_environment({"PATH": "/usr/bin"}, str(binary))
        self.assertEqual(result["PATH"].split(os.pathsep)[0], str(binary.parent))


if __name__ == "__main__":
    unittest.main()
