"""072: rcc types into a terminal session only when that is certainly safe."""

import importlib.machinery
import importlib.util
import json
import os
from pathlib import Path
import pty
import select
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import termios
import time
import unittest

import isolate_env  # noqa: F401

RCC = Path(__file__).resolve().parents[1] / "rcc"
loader = importlib.machinery.SourceFileLoader("rcc", str(RCC))
rcc = importlib.util.module_from_spec(importlib.util.spec_from_loader("rcc", loader))
sys.dont_write_bytecode, previous = True, sys.dont_write_bytecode
loader.exec_module(rcc)
sys.dont_write_bytecode = previous

# Records what reaches its stdin and reports state like Claude's session file.
# It always ends: on EOF, on "quit", or after a hard timeout.
FAKE_CLI = r'''#!/usr/bin/env python3
import json, os, select, sys, time, tty
config = os.environ["CLAUDE_CONFIG_DIR"]
control = os.environ["FAKE_STATE"]
record = open(os.environ["FAKE_RECORD"], "ab", buffering=0)
os.makedirs(os.path.join(config, "sessions"), exist_ok=True)
tty.setraw(0)
end, data = time.time() + 30, b""
def report():
    try:
        state = open(control).read().strip() or "idle"
    except OSError:
        state = "idle"
    path = os.path.join(config, "sessions", "%d.json" % os.getpid())
    if state == "missing":
        if os.path.exists(path):
            os.unlink(path)
        return
    with open(path + ".tmp", "w") as stream:
        json.dump({"pid": os.getpid(), "sessionId": "fake-session", "status": state}, stream)
    os.replace(path + ".tmp", path)
report()
os.write(1, b"ready\r\n")
while time.time() < end:
    if select.select([0], [], [], 0.02)[0]:
        chunk = os.read(0, 4096)
        if not chunk:
            break
        record.write(chunk)
        data += chunk
        if os.environ.get("FAKE_BUSY_ON_PASTE") and b"\x1b[201~" in data:
            open(control + ".next", "w").write("waiting"); os.replace(control + ".next", control)
        if b"quit" in data:
            break
    report()
sys.exit(7)
'''


class SanitizeAndDraftTest(unittest.TestCase):
    def test_control_characters_cannot_leave_the_paste(self):
        self.assertEqual(rcc.sanitize("a\x1b[201~\rb\x03\x00\x7f\x9bc\td\r\ne"), "a[201~\nbc\td\ne")

    def test_terminal_replies_are_not_typing(self):
        draft = rcc.Draft()
        draft.typed(b"\x1b[12;40R\x1b[I\x1b[O\x1b[?62;22c\x1b[?2026;2$y\x1b]11;rgb:0/0/0\x07", "idle")
        self.assertFalse(draft.dirty)

    def test_text_arrows_and_paste_are_drafts(self):
        for data in (b"h", b"\x1b[A", b"\x1bOA", b"\x1b[B", b"\x1bOB", b"\t",
                     b"\x1b[200~x\x1b[201~", b"\x1b\r"):
            draft = rcc.Draft()
            draft.typed(data, "idle")
            self.assertTrue(draft.dirty, data)

    def test_backspace_and_delete_only_keep_an_existing_draft(self):
        for data in (b"\x7f", b"\x08", b"\x1b[3~"):
            draft = rcc.Draft()
            draft.typed(data, "idle")
            self.assertFalse(draft.dirty, data)
            draft.typed(b"abc", "idle")
            draft.typed(data, "idle")
            self.assertTrue(draft.dirty, data)

    def test_mouse_terminal_replies_and_control_keys_are_not_typing(self):
        cases = (
            b"\x1b[<64;10;5M", b"\x1b[<64;10;5m", b"\x1b[M !!",
            b"\x1b[8;40;120t", b"\x1b[6;18;9t", b"\x1b[4;10;20t", b"\x1b[?997;1n",
            b"\x1b_Gi=31;OK\x1b\\", b"\x1b", b"\x1b[Z",
            b"\x1b[D", b"\x1b[C", b"\x1b[H", b"\x1b[F", b"\x1b[1~", b"\x1b[4~",
            b"\x1b[5~", b"\x1b[6~", b"\x1b[2~", b"\x1b[15~", b"\x1b[1;2P",
            b"\x1b[1;5D", b"\x1bOP", b"\x1bOQ",
        )
        for data in cases:
            draft = rcc.Draft()
            draft.typed(data, "idle")
            self.assertFalse(draft.dirty, data)
            self.assertFalse(draft.entered, data)

    def test_split_sequences_never_look_like_typing(self):
        cases = (
            (b"\x1b[<64;", b"10;5M"),
            (b"\x1b[", b"Z"),
            (b"\x1b", b"[M !!"),
            (b"\x1b[?997", b";1n"),
            (b"\x1b", b"\x1b[I"),
        )
        for chunks in cases:
            draft = rcc.Draft()
            for chunk in chunks:
                draft.typed(chunk, "idle")
            self.assertFalse(draft.dirty, chunks)
        draft = rcc.Draft()
        draft.typed(b"\x1b[200~one", "idle")
        draft.typed(b" two\x1b[201~", "idle")
        self.assertTrue(draft.dirty)

    def test_unrecognised_sequences_are_still_treated_as_typing(self):
        for data in (b"\x1b[999z", b"\x1bOX", b"\x1b[1;2K"):
            draft = rcc.Draft()
            draft.typed(data, "idle")
            self.assertTrue(draft.dirty, data)

    def test_kitty_protocol_separates_typing_from_control_keys(self):
        for data in (b"\x1b[97u", b"\x1b[97;2u", b"\x1b[9u"):
            draft = rcc.Draft()
            draft.typed(data, "idle")
            self.assertTrue(draft.dirty, data)
        for data in (b"\x1b[27u", b"\x1b[99;5u", b"\x1b[1;5C", b"\x1b[127u", b"\x1b[57364u"):
            draft = rcc.Draft()
            draft.typed(data, "idle")
            self.assertFalse(draft.dirty, data)

    def test_enter_clears_only_after_a_turn_starts(self):
        draft = rcc.Draft()
        draft.typed(b"hello\r", "idle")
        self.assertTrue(draft.dirty)  # Enter may only have picked a menu entry.
        draft.observe("idle")
        self.assertTrue(draft.dirty)
        draft.observe("busy")
        self.assertFalse(draft.dirty)

    def test_enter_inside_paste_or_during_a_turn_does_not_send(self):
        draft = rcc.Draft()
        draft.typed(b"\x1b[200~one\rtwo\x1b[201~", "idle")
        draft.observe("busy")
        self.assertTrue(draft.dirty)
        draft = rcc.Draft()
        draft.typed(b"later\r", "busy")
        draft.observe("busy")
        self.assertTrue(draft.dirty)

    def test_startup_dialog_keys_do_not_dirty_before_the_first_known_state(self):
        draft = rcc.Draft()
        for data in (b"\x1bP>|iTerm2 3.4.20\x1b\\\x1b[?5u\x1b[?62;4c",
                     b"\x1b[?2026;4$y", b"\x1b[?1016;4$y\x1b[?62;4c", b"\x1b[B", b"\r"):
            draft.typed(data, "unknown")
        self.assertFalse(draft.dirty)
        self.assertFalse(draft.entered)

    def test_unknown_after_a_known_state_still_treats_arrows_as_a_draft(self):
        draft = rcc.Draft()
        draft.typed(b"\x1b[B", "idle")  # First real state: Down recalls history.
        self.assertTrue(draft.dirty)
        draft.typed(b"\x03", "idle")
        self.assertFalse(draft.dirty)
        draft.typed(b"\x1b[B", "unknown")
        self.assertTrue(draft.dirty)

    def test_startup_text_and_paste_are_still_drafts(self):
        for data in (b"x", b"\x1b[200~one\x1b[201~"):
            draft = rcc.Draft()
            draft.typed(data, "unknown")
            self.assertTrue(draft.dirty, data)

    def test_keys_that_answer_a_card_are_not_a_draft(self):
        draft = rcc.Draft()
        for data in (b"\x1b", b"\x1b[B", b"\r", b"2"):
            draft.typed(data, "waiting")
        self.assertFalse(draft.dirty)
        draft.typed(b"wait, do this", "waiting")
        self.assertTrue(draft.dirty)

    def test_ctrl_c_clears_only_while_idle(self):
        draft = rcc.Draft()
        draft.typed(b"abc\x03", "busy")
        self.assertTrue(draft.dirty)
        draft.typed(b"\x03", "idle")
        self.assertFalse(draft.dirty)


class WrappedTerminalTest(unittest.TestCase):
    def setUp(self):
        # Unix socket paths are limited to about 104 bytes, so stay near the root.
        temp = tempfile.TemporaryDirectory(prefix="rcc-", dir="/tmp")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        (self.root / "bin").mkdir()
        fake = self.root / "bin/claude"
        fake.write_text(FAKE_CLI.replace("/usr/bin/env python3", sys.executable, 1))
        fake.chmod(0o755)
        self.state = self.root / "state"
        self.record = self.root / "record"
        self.record.write_bytes(b"")
        self.directory = self.root / "pty"
        self.output = b""
        self.master = None
        self.pid = None
        self.addCleanup(self.stop)

    def start(self, arguments=(), **extra):
        environment = dict(os.environ, PATH="%s:%s" % (self.root / "bin", os.environ["PATH"]),
                           CLAUDE_CONFIG_DIR=str(self.root / "config"), RCC_DIR=str(self.directory),
                           FAKE_STATE=str(self.state), FAKE_RECORD=str(self.record), **extra)
        self.pid, self.master = pty.fork()
        if self.pid == 0:
            os.execve(sys.executable, [sys.executable, "-B", str(RCC), "claude"] + list(arguments), environment)
        self.wait(lambda: b"ready" in self.output and list(self.directory.glob("*.sock")))
        self.sock = next(self.directory.glob("*.sock"))

    def pump(self, seconds=0.05):
        if self.master is not None and select.select([self.master], [], [], seconds)[0]:
            try:
                self.output += os.read(self.master, 65536)
            except OSError:
                time.sleep(seconds)

    def wait(self, condition, seconds=10):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            if condition():
                return
            self.pump()
        self.fail("Timed out; terminal output: %r" % self.output[-400:])

    def stop(self):
        if self.pid:
            try:
                if os.waitpid(self.pid, os.WNOHANG)[0] == 0:
                    os.kill(self.pid, signal.SIGTERM)
                    end = time.monotonic() + 5
                    while os.waitpid(self.pid, os.WNOHANG)[0] == 0:
                        if time.monotonic() > end:
                            os.kill(self.pid, signal.SIGKILL)
                            os.waitpid(self.pid, 0)
                            break
                        self.pump()
            except ChildProcessError:
                pass
        if self.master is not None:
            os.close(self.master)
            self.master = None

    def request(self, **value):
        client = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        with client:
            client.settimeout(10)
            client.connect(str(self.sock))
            client.sendall(json.dumps(dict({"v": 1}, **value)).encode() + b"\n")
            data = b""
            end = time.monotonic() + 10
            while b"\n" not in data and time.monotonic() < end:
                self.pump(0.01)
                if select.select([client], [], [], 0.01)[0]:
                    chunk = client.recv(65536)
                    if not chunk:
                        break
                    data += chunk
        return json.loads(data)

    def write_state(self, value):
        # Atomic, so the fake never reads an empty file and reports idle.
        temporary = self.state.with_suffix(".tmp")
        temporary.write_text(value)
        temporary.replace(self.state)

    def set_state(self, value):
        self.write_state(value)
        self.wait(lambda: self.request(op="status")["state"] == (value if value != "missing" else "unknown"))

    def received(self):
        return self.record.read_bytes()

    def link_record(self, links, seconds=10):
        end = time.monotonic() + seconds
        while time.monotonic() < end:
            paths = list(links.glob("*.json"))
            if paths:
                return json.loads(paths[0].read_text())
            self.pump()
        self.fail("Timed out waiting for a link record")

    def test_child_link_uses_the_child_session_id_not_the_opener(self):
        state = self.root / "linkstate"
        links = state / "links"
        self.start(RC_RCC_LINK="1", RC_OPENER="claude:acct:parent-id",
                   RC_LINK_STATE=str(state), RC_CLAUDE_ACCOUNT="acct")
        value = self.link_record(links)
        self.assertEqual(value["opened"], {"backend": "claude", "id": "acct:fake-session"})
        self.assertEqual(value["opener"], {"backend": "claude", "id": "acct:parent-id"})
        self.assertEqual(type(value["pid"]), int)

    def test_forked_resume_links_the_new_child_session_not_the_resumed_id(self):
        state = self.root / "linkstate"
        links = state / "links"
        self.start(["--resume", "11111111-1111-1111-1111-111111111111", "--fork-session"],
                   RC_RCC_LINK="1", RC_OPENER="claude:acct:parent-id",
                   RC_LINK_STATE=str(state), RC_CLAUDE_ACCOUNT="acct")
        value = self.link_record(links)
        self.assertEqual(value["opened"], {"backend": "claude", "id": "acct:fake-session"})
        self.assertNotIn("11111111", value["opened"]["id"])

    def test_multi_line_message_is_pasted_then_entered(self):
        self.start()
        self.assertEqual(self.request(op="send", text="một\nhai\x1b[201~"), {"ok": True, "session": "fake-session"})
        self.wait(lambda: self.received().endswith(b"\r"))
        self.assertEqual(self.received(), "\x1b[200~một\nhai[201~\x1b[201~\r".encode())

    def test_socket_and_meta_are_private_and_removed_on_exit(self):
        self.start()
        self.assertEqual(stat.S_IMODE(self.directory.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(self.sock.stat().st_mode), 0o600)
        meta = json.loads(self.sock.with_suffix(".json").read_text())
        self.assertEqual((meta["backend"], meta["protocol"], str(meta["pid"])), ("claude", 1, self.sock.stem))
        os.write(self.master, b"quit")
        status = []
        def ended():
            pid, code = os.waitpid(self.pid, os.WNOHANG)
            status.append(code)
            return pid != 0
        self.wait(ended)
        self.assertEqual(os.WEXITSTATUS(status[-1]), 7)
        self.pid = None
        self.assertEqual(list(self.directory.iterdir()), [])

    def test_busy_waiting_and_missing_state_refuse_without_typing(self):
        self.start()
        for state in ("busy", "waiting", "missing", "something-new"):
            self.write_state(state)
            expected = state if state in ("busy", "waiting") else "unknown"
            self.wait(lambda: self.request(op="status")["state"] == expected)
            self.assertEqual(self.request(op="send", text="no"),
                             {"ok": False, "error": "terminal_busy", "typed": False})
        self.assertEqual(self.received(), b"")

    def test_user_draft_refuses_without_typing(self):
        self.start()
        os.write(self.master, b"half")
        self.wait(lambda: self.received() == b"half")
        self.assertEqual(self.request(op="send", text="no")["error"], "terminal_draft")
        self.assertEqual(self.received(), b"half")

    def test_card_appearing_after_paste_never_gets_enter(self):
        self.start(FAKE_BUSY_ON_PASTE="1")
        reply = self.request(op="send", text="hello")
        self.assertEqual(reply, {"ok": False, "error": "terminal_busy", "typed": True})
        self.pump(0.2)
        self.assertNotIn(b"\r", self.received())
        self.set_state("idle")
        self.assertEqual(self.request(op="send", text="again")["error"], "terminal_draft")

    def test_escape_only_stops_a_running_turn(self):
        self.start()
        self.assertEqual(self.request(op="interrupt")["error"], "terminal_idle")
        self.set_state("waiting")
        self.assertFalse(self.request(op="interrupt")["ok"])
        self.assertEqual(self.received(), b"")
        self.set_state("busy")
        self.assertTrue(self.request(op="interrupt")["ok"])
        self.wait(lambda: self.received() == b"\x1b")

    def test_unknown_protocol_is_rejected(self):
        self.start()
        self.assertEqual(self.request(v=99, op="send", text="x")["error"], "unsupported_protocol")
        self.assertEqual(self.received(), b"")


class DirectPassThroughTest(unittest.TestCase):
    """Without a tty rcc must exec the real CLI unchanged, never a wrapper."""

    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="rcc-", dir="/tmp")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bin = self.root / "bin"
        self.bin.mkdir()
        body = "#!/bin/sh\nprintf 'name=%s\\n' \"$(basename \"$0\")\"\nprintf 'args=%s\\n' \"$*\"\ncat\n"
        for name in ("claude", "agy", "opencode"):
            path = self.bin / name
            path.write_text(body)
            path.chmod(0o755)
        self.queue = self.root / "queue"

    def run_rcc(self, backend, arguments, data=b"", extra=None):
        environment = dict(os.environ, PATH="%s:%s" % (self.bin, os.environ["PATH"]),
                           RCC_DIR=str(self.queue), **(extra or {}))
        return subprocess.run([sys.executable, "-B", str(RCC), backend] + list(arguments),
                              input=data, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=environment, timeout=10)

    def test_direct_flags_and_admin_commands_keep_argv_stdin_and_exit_code(self):
        cases = {
            "claude": (["-p"], ["--print"], ["--version"], ["--help"], ["mcp", "list"],
                       ["config", "get", "x"], ["update"], ["doctor"], ["auth", "status"]),
            "opencode": (["auth", "login"], ["--version"], ["--help"], ["run", "x"]),
            "agy": (["--version"], ["--help"], ["models"], ["config"], ["update"]),
        }
        for backend, argument_sets in cases.items():
            for arguments in argument_sets:
                with self.subTest(backend=backend, arguments=arguments):
                    done = self.run_rcc(backend, arguments, data=b"typed\n")
                    self.assertEqual(done.returncode, 0, done.stderr)
                    self.assertIn(("name=%s\n" % backend).encode(), done.stdout)
                    self.assertIn(("args=%s\n" % " ".join(arguments)).encode(), done.stdout)
                    self.assertIn(b"typed\n", done.stdout)
        self.assertFalse(self.queue.exists())

    def test_exit_code_survives_an_alias(self):
        fake = self.bin / "claude"
        fake.write_text("#!/bin/sh\nexit 3\n")
        done = self.run_rcc("claude", ["-p"])
        self.assertEqual(done.returncode, 3)

    def test_cli_outside_path_is_found_from_the_bridge_hint(self):
        outside = self.root / "outside"
        outside.mkdir()
        cli = outside / "claude"
        cli.write_text("#!/bin/sh\nprintf 'fallback\\n'\n")
        cli.chmod(0o755)
        (self.bin / "claude").unlink()
        environment = dict(os.environ, PATH="/nonexistent", RCC_DIR=str(self.queue),
                           RCC_CLI_DIR=str(outside))
        done = subprocess.run([sys.executable, "-B", str(RCC), "claude", "-p"],
                              input=b"", stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=environment, timeout=10)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn(b"fallback", done.stdout)

    def test_cli_is_found_in_local_bin_when_path_is_empty(self):
        home = self.root / "home"
        local = home / ".local" / "bin"
        local.mkdir(parents=True)
        cli = local / "claude"
        cli.write_text("#!/bin/sh\nprintf 'local\\n'\n")
        cli.chmod(0o755)
        environment = dict(os.environ, PATH="/nonexistent", HOME=str(home),
                           RCC_DIR=str(self.queue), RCC_CLI_DIR="")
        done = subprocess.run([sys.executable, "-B", str(RCC), "claude", "-p"],
                              input=b"", stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=environment, timeout=10)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn(b"local", done.stdout)

    def test_missing_cli_exits_65_with_one_short_line(self):
        (self.bin / "claude").unlink()
        environment = dict(os.environ, PATH="/nonexistent", HOME=str(self.root / "nohome"),
                           RCC_DIR=str(self.queue), RCC_CLI_DIR="")
        done = subprocess.run([sys.executable, "-B", str(RCC), "claude", "-p"],
                              input=b"", stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              env=environment, timeout=10)
        self.assertEqual(done.returncode, 65)
        self.assertEqual(done.stderr.decode().strip(), "rcc: không tìm thấy claude.")

    def test_a_missing_queue_falls_back_to_the_cli(self):
        cli = self.bin / "claude"
        cli.write_text("#!/bin/sh\nprintf 'direct\\n'\nexit 4\n")
        cli.chmod(0o755)
        not_a_directory = self.root / "queue-is-a-file"
        not_a_directory.write_text("")
        environment = dict(os.environ, PATH="%s:%s" % (self.bin, os.environ["PATH"]),
                           RCC_DIR=str(not_a_directory))
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        child = subprocess.Popen([sys.executable, "-B", str(RCC), "claude"],
                                 stdin=slave, stdout=slave, stderr=slave, env=environment)
        os.close(slave)
        output, deadline = b"", time.monotonic() + 10
        try:
            while child.poll() is None and time.monotonic() < deadline:
                if select.select([master], [], [], 0.05)[0]:
                    try:
                        output += os.read(master, 65536)
                    except OSError:
                        break
            self.assertEqual(child.wait(timeout=2), 4)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
        self.assertIn(b"direct", output)


class TermiosTest(unittest.TestCase):
    def test_terminal_mode_is_restored(self):
        temp = tempfile.TemporaryDirectory(prefix="rcc-", dir="/tmp")
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        fake = root / "claude"
        fake.write_text("#!/bin/sh\nexit 0\n")
        fake.chmod(0o755)
        master, slave = pty.openpty()
        self.addCleanup(os.close, master)
        self.addCleanup(os.close, slave)
        before = termios.tcgetattr(slave)
        import subprocess
        child = subprocess.Popen([sys.executable, "-B", str(RCC), "claude"], stdin=slave, stdout=slave,
                                 stderr=slave, env=dict(os.environ, PATH="%s:%s" % (root, os.environ["PATH"]),
                                                        RCC_DIR=str(root / "pty")))
        try:
            self.assertEqual(child.wait(timeout=10), 0)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait()
        self.assertEqual(termios.tcgetattr(slave)[:4], before[:4])


class AgyTranscriptStateTest(unittest.TestCase):
    def test_agy_transcript_state_tracks_tools_generic_canceled_and_checkpoint(self):
        import importlib.machinery
        import importlib.util
        loader = importlib.machinery.SourceFileLoader("rcc_mod", str(RCC))
        spec = importlib.util.spec_from_loader("rcc_mod", loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)

        temp = tempfile.TemporaryDirectory(prefix="rcc-agy-", dir="/tmp")
        self.addCleanup(temp.cleanup)
        sid = "22222222-2222-2222-2222-222222222222"
        transcript = Path(temp.name) / ".gemini" / "antigravity-cli" / "brain" / sid / ".system_generated" / "logs" / "transcript.jsonl"
        transcript.parent.mkdir(parents=True, exist_ok=True)

        old_home = os.environ.get("HOME")
        os.environ["HOME"] = temp.name
        try:
            # Tool call PLANNER_RESPONSE must be busy so Esc interrupt works mid-turn.
            transcript.write_text(json.dumps({
                "type": "PLANNER_RESPONSE", "status": "DONE",
                "tool_calls": [{"name": "run_command"}], "content": "",
            }) + "\n", encoding="utf-8")
            self.assertEqual(mod._agy_transcript_state(sid), "busy")

            # GENERIC tool output must also stay busy until final assistant text.
            with transcript.open("a", encoding="utf-8") as f:
                f.write(json.dumps({"type": "GENERIC", "status": "DONE", "content": "ok"}) + "\n")
            self.assertEqual(mod._agy_transcript_state(sid), "busy")

            # ask_question tool call is waiting.
            with transcript.open("a", encoding="utf-8") as f:
                f.write(json.dumps({
                    "type": "PLANNER_RESPONSE", "status": "DONE",
                    "tool_calls": [{"name": "ask_question"}], "content": "",
                }) + "\n")
            self.assertEqual(mod._agy_transcript_state(sid), "waiting")

            # Canceled turn is idle.
            with transcript.open("a", encoding="utf-8") as f:
                f.write(json.dumps({"type": "PLANNER_RESPONSE", "status": "CANCELED", "content": ""}) + "\n")
            self.assertEqual(mod._agy_transcript_state(sid), "idle")

            # Compaction checkpoint is idle.
            with transcript.open("a", encoding="utf-8") as f:
                f.write(json.dumps({"type": "USER_INPUT", "status": "DONE", "content": "/compact"}) + "\n")
                f.write(json.dumps({"type": "CHECKPOINT", "status": "DONE"}) + "\n")
            self.assertEqual(mod._agy_transcript_state(sid), "idle")
        finally:
            if old_home is None:
                os.environ.pop("HOME", None)
            else:
                os.environ["HOME"] = old_home


if __name__ == "__main__":
    unittest.main()
