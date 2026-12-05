#!/usr/bin/env python3
"""rc-bridge v1. Python 3.8+, standard library only; also its own MCP helper."""

import argparse
import base64
import datetime
import hashlib
import hmac
import json
import logging
import logging.handlers
import os
from pathlib import Path
import queue
import re
import shlex
import shutil
import signal
import stat
import socket
import socketserver
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, unquote, urlsplit

VERSION = "1.0.0"
MAX_RECORD = 4 * 1024 * 1024


def now():
    return datetime.datetime.now(datetime.timezone.utc).isoformat().replace("+00:00", "Z")


def timestamp(seconds):
    return datetime.datetime.fromtimestamp(seconds, datetime.timezone.utc).isoformat().replace("+00:00", "Z")


def encode(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"))


class ApiError(Exception):
    def __init__(self, status, code, message):
        self.status, self.code, self.message = status, code, message


def private_file(path, data):
    path = Path(path)
    fd, temporary = tempfile.mkstemp(dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as stream:
            stream.write(data)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temporary, str(path))
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


class BackendCredentials:
    """Only this server owns keys. Never return them through HTTP or diagnostics."""
    VARIABLES = {"claude": "ANTHROPIC_API_KEY", "antigravity": "GEMINI_API_KEY"}

    def __init__(self, directory=None):
        self.directory = Path(directory or Path.home() / ".config/remote-cli/credentials")
        self.agy_settings = (self.directory.parent / "agy-settings.json" if directory is not None
                             else Path.home() / ".gemini/antigravity-cli/settings.json")

    def path(self, backend):
        if backend not in self.VARIABLES:
            raise ValueError("Backend không được hỗ trợ.")
        return self.directory / (backend + ".json")

    def signature(self, backend):
        try:
            value = self.path(backend).lstat()
            return value.st_ino, value.st_mtime_ns, value.st_size
        except FileNotFoundError:
            return None

    def read(self, backend):
        path = self.path(backend)
        try:
            fd = os.open(str(path), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        except FileNotFoundError:
            return {}
        with os.fdopen(fd, "r", encoding="utf-8") as stream:
            mode = os.fstat(stream.fileno())
            if (not stat.S_ISREG(mode.st_mode) or mode.st_uid != os.getuid()
                    or stat.S_IMODE(mode.st_mode) != 0o600 or mode.st_size > 16384):
                raise ValueError("File xác thực phải là file riêng quyền 600 của người dùng SSH.")
            value = json.load(stream)
        if not isinstance(value, dict) or value.get("method") not in ("account", "apiKey"):
            raise ValueError("Cấu hình xác thực không hợp lệ.")
        if value.get("method") == "apiKey":
            environment = value.get("env")
            key = environment.get(self.VARIABLES[backend]) if isinstance(environment, dict) else None
            if (not isinstance(key, str) or not key or len(key) > 8192
                    or any(ord(c) < 33 or ord(c) == 127 for c in key)):
                raise ValueError("Cấu hình API key không hợp lệ.")
        return value

    def save(self, backend, key=None):
        path = self.path(backend)
        if key is not None and (not isinstance(key, str) or not key.strip() or len(key) > 8192
                                or any(ord(c) < 33 or ord(c) == 127 for c in key)):
            raise ValueError("API key không hợp lệ.")
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        if self.directory.is_symlink() or self.directory.stat().st_uid != os.getuid():
            raise ValueError("Thư mục xác thực không an toàn.")
        os.chmod(str(self.directory), 0o700)
        if backend == "antigravity":
            self.set_agy_provider("gemini" if key is not None else "")
        private_file(path, encode({"method": "account"} if key is None else {
            "method": "apiKey", "env": {self.VARIABLES[backend]: key},
            **({"modelProvider": "gemini"} if backend == "antigravity" else {})}))

    def set_agy_provider(self, provider):
        path = self.agy_settings
        value = {}
        if path.is_symlink():
            raise ValueError("File cấu hình Antigravity không an toàn.")
        if path.exists():
            with path.open("r", encoding="utf-8") as stream:
                value = json.loads(stream.read(1024 * 1024 + 1))
            if not isinstance(value, dict):
                raise ValueError("Cấu hình Antigravity không hợp lệ.")
        value["modelProvider"] = provider
        path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
        private_file(path, encode(value))

    def environment(self, backend):
        environment = dict(os.environ)
        value = self.read(backend)
        if value:
            environment.pop(self.VARIABLES[backend], None)
            if backend == "claude":
                environment.pop("CLAUDE_CODE_OAUTH_TOKEN", None)
        if value.get("method") == "apiKey":
            key = value.get("env", {}).get(self.VARIABLES[backend])
            if not isinstance(key, str) or not key or len(key) > 8192:
                raise ValueError("Cấu hình API key không hợp lệ.")
            environment[self.VARIABLES[backend]] = key
        return environment

    def command(self, backend, binary, login=False):
        if backend == "claude":
            return [binary, "auth", "login"] if login else [binary, "auth", "status", "--json"]
        return [binary]

    def status(self, backend, binary):
        environment = self.environment(backend)
        if self.read(backend).get("method") == "apiKey":
            # Configured is not a billable provider/API validation request.
            return {"loggedIn": True, "method": "apiKey"}
        if backend == "claude":
            result = subprocess.run(self.command(backend, binary), env=environment,
                                    capture_output=True, text=True, timeout=8)
            value = json.loads(result.stdout)
            return {"loggedIn": value.get("loggedIn") if isinstance(value.get("loggedIn"), bool) else None}
        return {"loggedIn": agy_login_status(binary, environment)}


def agy_login_status(binary, environment):
    """Reopen the real interactive CLI without sending a prompt or billing tokens.

    agy has no documented machine-readable auth status command. Only an explicit
    authenticated banner is proof; an unfamiliar renderer returns unknown.
    """
    import pty
    import select
    master, slave = pty.openpty()
    process = None
    output = ""
    try:
        process = subprocess.Popen([binary], stdin=slave, stdout=slave, stderr=slave,
                                   env={**environment, "BROWSER": "false", "NO_COLOR": "1"},
                                   start_new_session=True)
        os.close(slave)
        slave = None
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline and len(output) < 65536:
            if not select.select([master], [], [], 0.2)[0]:
                if process.poll() is not None:
                    break
                continue
            try:
                chunk = os.read(master, 4096)
            except OSError:
                break
            if not chunk:
                break
            output += chunk.decode("utf-8", errors="replace")
            plain = re.sub(r"\x1b\[[0-?]*[ -/]*[@-~]", "", output)
            if re.search(r"(?:logged|signed)\s+in\s+as\b|authenticated\s+as\b", plain, re.I):
                return True
            if re.search(r"[\w.%+-]+@[\w.-]+\.[a-z]{2,}\s*\((?:Google AI |Free|Personal|Business|Enterprise)[^)]*\)", plain, re.I):
                return True
            if re.search(r"https://\S*(?:oauth|accounts\.google)|sign in to continue|select.*auth.*method", plain, re.I):
                return False
        return None
    finally:
        os.close(master)
        if slave is not None:
            os.close(slave)
        if process is not None:
            try:
                os.killpg(process.pid, signal.SIGTERM)
                process.wait(timeout=1)
            except ProcessLookupError:
                process.wait()
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()


def auth_cli(args):
    """SSH-only helper: status is a boolean; secrets travel exclusively via stdin."""
    try:
        credentials = BackendCredentials()
        if args.auth_action == "save":
            credentials.save(args.auth_backend, sys.stdin.read(8194).strip())
            print('{"ok":true}')
            return 0
        binary = args.auth_binary or (find_claude() if args.auth_backend == "claude"
                                      else shutil.which("agy") or str(Path.home() / ".local/bin/agy"))
        if args.auth_action == "status":
            print(encode(credentials.status(args.auth_backend, binary)))
            return 0
        credentials.save(args.auth_backend)  # Explicitly switch away from API key.
        environment = credentials.environment(args.auth_backend)
        environment.update(BROWSER="false", NO_COLOR="1", TERM="xterm-256color")
        os.execvpe(binary, credentials.command(args.auth_backend, binary, login=True), environment)
    except (OSError, ValueError, AttributeError, subprocess.TimeoutExpired):
        # No exception text, auth stdout, key or OAuth code may reach a log.
        print('{"error":"Không xác minh được đăng nhập. Hãy kiểm tra CLI hoặc thử lại."}')
        return 1


def make_logger(state):
    state.mkdir(parents=True, exist_ok=True, mode=0o700)
    path = state / "bridge.log"
    fd = os.open(str(path), os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    os.fchmod(fd, 0o600)
    os.close(fd)
    logger = logging.getLogger("rc_bridge." + uuid.uuid4().hex)
    logger.setLevel(logging.INFO)
    logger.propagate = False
    handler = logging.handlers.RotatingFileHandler(str(path), maxBytes=1024 * 1024, backupCount=2)
    handler.setFormatter(logging.Formatter("%(asctime)s %(message)s"))
    logger.addHandler(handler)
    return logger


def json_rows(path, reverse=False):
    """Stream bounded records; reverse history needs only the requested tail page."""
    try:
        with Path(path).open("rb") as stream:
            if not reverse:
                while True:
                    line = stream.readline(MAX_RECORD + 1)
                    if not line:
                        break
                    if len(line) > MAX_RECORD:
                        while line and not line.endswith(b"\n"):
                            line = stream.readline(MAX_RECORD + 1)
                        continue
                    if not line.endswith(b"\n"):
                        continue
                    try:
                        value = json.loads(line)
                        if isinstance(value, dict):
                            yield value
                    except (ValueError, UnicodeError):
                        pass
            else:
                position = stream.seek(0, 2)
                pending = b""
                first = True
                dropping = False
                while position:
                    size = min(position, 65536)
                    position -= size
                    stream.seek(position)
                    pieces = (stream.read(size) + pending).split(b"\n")
                    pending = pieces.pop(0)
                    if first:
                        pieces.pop()  # Ignore an unfinished last record.
                        first = False
                    for line in reversed(pieces):
                        if dropping:
                            dropping = False
                            continue
                        if len(line) <= MAX_RECORD:
                            try:
                                value = json.loads(line)
                                if isinstance(value, dict):
                                    yield value
                            except (ValueError, UnicodeError):
                                pass
                    if len(pending) > MAX_RECORD:
                        pending = b""
                        dropping = True
                if pending and not dropping:
                    try:
                        value = json.loads(pending)
                        if isinstance(value, dict):
                            yield value
                    except (ValueError, UnicodeError):
                        pass
    except OSError:
        return


def content_of(row):
    content = row.get("message", {}).get("content", [])
    if isinstance(content, str):
        return [{"type": "text", "text": content}]
    return [part for part in content if isinstance(part, dict)] if isinstance(content, list) else []


def message_id(row):
    return str(row.get("message", {}).get("id") or row.get("uuid") or "")


def normal_message(row, outputs=None):
    role = row.get("type")
    if role not in ("user", "assistant") or row.get("isSidechain") or row.get("isMeta"):
        return None
    mid = message_id(row)
    if not mid:
        return None
    parts = []
    for index, block in enumerate(content_of(row)):
        kind = block.get("type")
        part = {"id": mid + ":" + str(index)}
        if kind in ("text", "thinking"):
            part.update(type="reasoning" if kind == "thinking" else "text",
                        text=block.get("thinking" if kind == "thinking" else "text", ""))
        elif kind == "tool_use":
            tool_id = block.get("id", part["id"])
            result = (outputs or {}).get(tool_id)
            part.update(id=tool_id, type="tool", tool=block.get("name", ""),
                        input=block.get("input", {}), status="running")
            if result is not None:
                part.update(output=result.get("content", ""),
                            status="error" if result.get("is_error") else "completed")
        else:
            continue
        parts.append(part)
    if not parts:
        return None
    return {"id": mid, "role": role, "createdAt": row.get("timestamp") or now(), "parts": parts}


class ClaudeFiles:
    def __init__(self, projects):
        self.projects = Path(projects)
        self.cache = {}

    def sessions(self):
        found = {}
        # Only top-level session files, never subagent transcripts.
        for path in self.projects.glob("*/*.jsonl"):
            try:
                stat = path.stat()
                if not re.fullmatch(r"[0-9a-fA-F-]{36}", path.stem):
                    continue
                signature = (stat.st_mtime_ns, stat.st_size)
                cached = self.cache.get(str(path))
                if cached and cached[0] == signature:
                    session = dict(cached[1])
                else:
                    directory, title, created, model = "", "", None, None
                    # Metadata is bounded even for multi-GB transcripts.
                    with path.open("rb") as stream:
                        head = stream.read(65536)
                        stream.seek(max(0, stat.st_size - 65536))
                        tail = stream.read(65536)
                    for raw in head.splitlines() + tail.splitlines():
                        try:
                            row = json.loads(raw)
                            if not isinstance(row, dict) or row.get("isSidechain"):
                                continue
                            directory = directory or row.get("cwd", "")
                            created = created or row.get("timestamp")
                            if row.get("type") == "summary":
                                title = row.get("summary") or title
                            elif row.get("type") == "user" and not title:
                                title = next((p.get("text", "")[:120] for p in content_of(row)
                                              if p.get("type") == "text"), "")
                            model = row.get("message", {}).get("model") or model
                        except (ValueError, UnicodeError, AttributeError):
                            pass
                    if not directory:
                        continue
                    session = {"id": path.stem, "backend": "claude", "title": title or "Claude Code",
                               "directory": directory, "createdAt": created or timestamp(stat.st_mtime),
                               "updatedAt": timestamp(stat.st_mtime), "status": "idle"}
                    if model:
                        session["model"] = model
                    self.cache[str(path)] = (signature, dict(session))
                found[path.stem] = (session, path)
            except OSError:
                continue
        return found

    def messages(self, path, limit, before=None):
        outputs, result, seen = {}, [], set()
        waiting = before is not None
        for row in json_rows(path, reverse=True):
            for part in content_of(row):
                if part.get("type") == "tool_result":
                    outputs[part.get("tool_use_id")] = part
            message = normal_message(row, outputs)
            if message is None:
                continue
            mid = message["id"]
            if waiting:
                if mid == before:
                    waiting = False
                continue
            if mid == before:
                continue
            if mid in seen:
                # Claude can persist one assistant record per content block.
                existing = next(item for item in result if item["id"] == mid)
                existing["parts"] = message["parts"] + existing["parts"]
                continue
            if len(result) >= limit:
                break
            result.append(message)
            seen.add(mid)
        for message in result:
            for index, part in enumerate(message["parts"]):
                if part["type"] != "tool":
                    part["id"] = message["id"] + ":" + str(index)
        return list(reversed(result))


def find_claude():
    candidates = [shutil.which("claude")]
    # SSH non-interactive shells often omit the install directory from PATH.
    candidates += [str(Path.home() / ".local/bin/claude"), str(Path.home() / ".claude/local/claude")]
    for path in candidates:
        if path and os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    try:
        result = subprocess.run([os.environ.get("SHELL", "/bin/sh"), "-lc", "command -v claude"],
                                capture_output=True, text=True, timeout=5)
        path = result.stdout.strip()
        if os.path.isabs(path) and os.path.isfile(path) and os.access(path, os.X_OK):
            return path
    except (OSError, subprocess.TimeoutExpired):
        pass
    return None


class EventBus:
    def __init__(self):
        self.lock = threading.Lock()
        self.listeners = set()

    def subscribe(self):
        channel = queue.Queue(1024)
        with self.lock:
            self.listeners.add(channel)
        return channel

    def unsubscribe(self, channel):
        with self.lock:
            self.listeners.discard(channel)

    def emit(self, kind, sid, data):
        event = {"id": str(uuid.uuid4()), "type": kind, "backend": "claude",
                 "sessionId": sid, "at": now(), "data": data}
        with self.lock:
            for channel in list(self.listeners):
                try:
                    channel.put_nowait(event)
                except queue.Full:
                    # Force resync instead of silently losing deltas for a slow phone.
                    self.listeners.discard(channel)
                    while not channel.empty():
                        channel.get_nowait()
                    channel.put_nowait(None)

    def close(self):
        with self.lock:
            for channel in self.listeners:
                while not channel.empty():
                    channel.get_nowait()
                channel.put_nowait(None)
            self.listeners.clear()


class Bridge:
    def __init__(self, password, state=None, projects=None, binary=None, idle_seconds=600,
                 permission_seconds=1800, heartbeat_seconds=15):
        self.password = password
        self.state = Path(state or Path.home() / ".local/state/remote-cli")
        self.log = make_logger(self.state)
        self.lock = threading.RLock()
        self.db = sqlite3.connect(str(self.state / "bridge.sqlite3"), check_same_thread=False)
        os.chmod(str(self.state / "bridge.sqlite3"), 0o600)
        self.db.executescript("""
            CREATE TABLE IF NOT EXISTS sessions (id TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS prompts (session TEXT, id TEXT, digest TEXT, uuid TEXT,
                PRIMARY KEY(session,id));
            CREATE TABLE IF NOT EXISTS messages (session TEXT, id TEXT, value TEXT,
                PRIMARY KEY(session,id));
        """)
        self.db.commit()
        self.files = ClaudeFiles(projects or Path.home() / ".claude/projects")
        self.binary = binary or find_claude()
        self.credentials = BackendCredentials(self.state / "credentials" if state is not None else None)
        self.auth_signature = None
        self.info_cache = None
        self.info_at = 0
        self.bus = EventBus()
        self.runtimes = {}
        self.pending = {}
        self.always = set()
        self.idle_seconds, self.permission_seconds = idle_seconds, permission_seconds
        self.heartbeat_seconds = heartbeat_seconds
        self.closed = threading.Event()
        self.runtime_dir = Path(tempfile.mkdtemp(prefix="m-", dir=str(self.state)))
        self.socket_path = str(self.runtime_dir / "s")
        self.mcp = PermissionServer(self.socket_path, self)
        os.chmod(self.socket_path, 0o600)
        self.mcp_thread = threading.Thread(target=self.mcp.serve_forever, daemon=True)
        self.mcp_thread.start()
        self.reaper = threading.Thread(target=self._reap, daemon=True)
        self.reaper.start()
        self.log.info("bridge.started version=%s", VERSION)

    def info(self):
        with self.lock:
            signature = self.credentials.signature("claude")
            if (self.info_cache is not None and time.monotonic() - self.info_at < 30
                    and signature == self.auth_signature):
                return self.info_cache
            self.binary = self.binary or find_claude()
            backend = {"id": "claude", "installed": self.binary is not None}
            if self.binary:
                backend["binary"] = self.binary
                try:
                    version = subprocess.run([self.binary, "--version"], capture_output=True, text=True, timeout=8)
                    match = re.search(r"\d+\.\d+\.\d+", version.stdout)
                    if match:
                        backend["version"] = match.group()
                    value = self.credentials.status("claude", self.binary)
                    if isinstance(value.get("loggedIn"), bool):
                        backend["loggedIn"] = value["loggedIn"]
                except (OSError, ValueError, AttributeError, subprocess.TimeoutExpired):
                    pass  # Unknown is distinct from logged out; never log auth output.
            self.info_cache = {"version": VERSION, "pid": os.getpid(), "backends": [backend]}
            self.info_at = time.monotonic()
            self.auth_signature = signature
            return self.info_cache

    def sessions(self, backend=None):
        if backend not in (None, "claude"):
            raise ApiError(400, "unsupported_backend", "Backend không được hỗ trợ.")
        with self.lock:
            sessions = {sid: value[0] for sid, value in self.files.sessions().items()}
            for sid, value in self.db.execute("SELECT id,value FROM sessions"):
                stored = json.loads(value)
                # Claude's mtime wins once a native transcript exists.
                if sid in sessions:
                    stored["updatedAt"] = max(stored["updatedAt"], sessions[sid]["updatedAt"])
                    if stored["title"] == "Claude Code":
                        stored["title"] = sessions[sid]["title"]
                sessions[sid] = stored
            for sid, runtime in self.runtimes.items():
                if sid in sessions:
                    sessions[sid]["status"] = runtime.status
            return sorted(sessions.values(), key=lambda item: item["updatedAt"], reverse=True)

    def session(self, sid):
        session = next((item for item in self.sessions() if item["id"] == sid), None)
        if session is None:
            raise ApiError(404, "session_not_found", "Không tìm thấy session.")
        return session

    def create(self, body):
        if body.get("backend") != "claude":
            raise ApiError(400, "unsupported_backend", "Backend không được hỗ trợ.")
        directory = body.get("directory")
        if not isinstance(directory, str) or not os.path.isabs(directory) or not os.path.isdir(directory):
            raise ApiError(400, "invalid_directory", "Thư mục phải là đường dẫn tuyệt đối có tồn tại.")
        for key in ("model", "title"):
            if key in body and (not isinstance(body[key], str) or not body[key].strip()):
                raise ApiError(400, "invalid_request", "Model hoặc tiêu đề không hợp lệ.")
        session = {"id": str(uuid.uuid4()), "backend": "claude", "directory": directory,
                   "title": body.get("title", "Claude Code"), "createdAt": now(),
                   "updatedAt": now(), "status": "idle"}
        if "model" in body:
            session["model"] = body["model"]
        with self.lock:
            self.db.execute("INSERT INTO sessions VALUES (?,?)", (session["id"], encode(session)))
            self.db.commit()
            self.bus.emit("session.created", session["id"], session)
        return session

    def store_message(self, sid, message):
        self.db.execute("INSERT OR REPLACE INTO messages VALUES (?,?,?)", (sid, message["id"], encode(message)))
        self.db.commit()

    def messages(self, sid, limit, before):
        with self.lock:
            self.session(sid)
            native = self.files.sessions().get(sid)
            # Translate the app's idempotency ID to Claude's user UUID for paging.
            mappings = dict(self.db.execute("SELECT uuid,id FROM prompts WHERE session=?", (sid,)))
            native_before = next((key for key, value in mappings.items() if value == before), before)
            rows = self.files.messages(native[1], limit, native_before) if native else []
            for row in rows:
                if row["id"] in mappings:
                    row["id"] = mappings[row["id"]]
                    for index, part in enumerate(row["parts"]):
                        part["id"] = row["id"] + ":" + str(index)
            merged = {row["id"]: row for row in rows}
            # Bounded durable overlay covers a fresh session and delayed jsonl flushes.
            stored = [json.loads(row[0]) for row in self.db.execute(
                "SELECT value FROM messages WHERE session=? ORDER BY rowid DESC LIMIT ?", (sid, limit * 2))]
            cutoff = None
            if before:
                cutoff = next((m["createdAt"] for m in stored if m["id"] == before), None)
                if cutoff is None and native:
                    cursor = self.db.execute("SELECT value FROM messages WHERE session=? AND id=?", (sid, before)).fetchone()
                    cutoff = json.loads(cursor[0])["createdAt"] if cursor else None
            for row in stored:
                if row["id"] != before and (not before or (cutoff and row["createdAt"] < cutoff)):
                    merged[row["id"]] = row
            return sorted(merged.values(), key=lambda item: item["createdAt"])[-limit:]

    def prompt(self, sid, body):
        pid, text = body.get("id"), body.get("text")
        if not isinstance(pid, str) or not pid or len(pid) > 256 or not isinstance(text, str) or not text.strip():
            raise ApiError(400, "invalid_request", "Cần id và nội dung tin nhắn.")
        model = body.get("model")
        if model is not None and (not isinstance(model, str) or not model.strip()):
            raise ApiError(400, "invalid_request", "Model không hợp lệ.")
        digest = hashlib.sha256(encode([text, model]).encode()).hexdigest()
        with self.lock:
            session = self.session(sid)
            previous = self.db.execute("SELECT digest FROM prompts WHERE session=? AND id=?", (sid, pid)).fetchone()
            if previous:
                if previous[0] != digest:
                    raise ApiError(409, "id_conflict", "ID đã được dùng cho nội dung khác.")
                return {"id": pid, "accepted": True, "duplicate": True}
            runtime = self.runtimes.get(sid)
            if runtime and (runtime.status == "busy" or runtime.stopping):
                raise ApiError(409, "session_busy", "Session đang chạy; hãy chờ hoặc dừng lượt hiện tại.")
            if not self.binary:
                self.binary = find_claude()
            if not self.binary:
                raise ApiError(503, "claude_missing", "Không tìm thấy Claude Code; hãy cài claude 2.x.")
            requested_model = model or session.get("model")
            if runtime and (runtime.process.poll() is not None or runtime.model != requested_model
                            or runtime.auth_signature != self.credentials.signature("claude")):
                runtime.stop()
                runtime = None
            if runtime is None:
                runtime = ClaudeProcess(self, session, requested_model, sid in self.files.sessions())
                self.runtimes[sid] = runtime
            native_id = str(uuid.uuid5(uuid.NAMESPACE_URL, sid + ":" + pid))
            # Commit before writing to stdin: retries never execute the same prompt twice,
            # including after a daemon crash between acceptance and delivery.
            self.db.execute("INSERT INTO prompts VALUES (?,?,?,?)", (sid, pid, digest, native_id))
            user = {"id": pid, "role": "user", "createdAt": now(),
                    "parts": [{"id": pid + ":0", "type": "text", "text": text}]}
            self.store_message(sid, user)
            session.update(updatedAt=now(), status="idle")
            if session["title"] == "Claude Code":
                session["title"] = text[:120]
            if requested_model:
                session["model"] = requested_model
            self.db.execute("INSERT OR REPLACE INTO sessions VALUES (?,?)", (sid, encode(session)))
            self.db.commit()
            self.bus.emit("session.updated", sid, session)
            self.bus.emit("message.created", sid, user)
            runtime.begin()
            try:
                runtime.process.stdin.write(encode({"type": "user", "uuid": native_id, "session_id": sid,
                                                   "message": {"role": "user", "content": text}}) + "\n")
                runtime.process.stdin.flush()
            except (OSError, ValueError):
                runtime.fail("claude_unavailable", "Không gửi được tin nhắn cho Claude Code.")
            return {"id": pid, "accepted": True, "duplicate": False}

    def interrupt(self, sid):
        with self.lock:
            self.session(sid)
            self.reject_permissions(sid, "Lượt chạy đã dừng.")
            runtime = self.runtimes.get(sid)
            if runtime:
                # Reject concurrent prompts until the previous CLI has actually exited.
                runtime.stopping = True
                runtime.interrupted = True
                runtime.finish(interrupted=True)
        if runtime:
            runtime.stop(interrupt=True)
            with self.lock:
                if self.runtimes.get(sid) is runtime:
                    self.runtimes.pop(sid)
        return {"ok": True}

    def permissions(self):
        with self.lock:
            return [value["request"] for value in self.pending.values()]

    def reply(self, request_id, body):
        decision = body.get("decision")
        if decision not in ("once", "always", "reject") or ("message" in body and not isinstance(body["message"], str)):
            raise ApiError(400, "invalid_decision", "Quyết định quyền không hợp lệ.")
        with self.lock:
            pending = self.pending.get(request_id)
            if pending is None:
                raise ApiError(404, "permission_not_found", "Yêu cầu quyền đã kết thúc.")
            self._resolve(pending, decision, body.get("message"))
        return {"ok": True}

    def _resolve(self, pending, decision, message=None):
        request = pending["request"]
        if decision == "always":
            self.always.add(pending["rule"])
        pending["decision"] = {"behavior": "deny", "message": message or "Người dùng từ chối quyền."} if decision == "reject" else {
            "behavior": "allow", "updatedInput": request["input"]}
        self.pending.pop(request["id"], None)
        self.bus.emit("permission.resolved", request["sessionId"],
                      {"id": request["id"], "decision": decision})
        pending["ready"].set()

    def reject_permissions(self, sid, message):
        for pending in list(self.pending.values()):
            if pending["request"]["sessionId"] == sid:
                self._resolve(pending, "reject", message)

    def approve(self, sid, arguments):
        tool, tool_input = arguments.get("tool_name"), arguments.get("input")
        if not isinstance(tool, str) or not isinstance(tool_input, dict):
            return {"behavior": "deny", "message": "Yêu cầu quyền không hợp lệ."}
        rule = (sid, tool, encode(tool_input))
        with self.lock:
            runtime = self.runtimes.get(sid)
            if self.closed.is_set() or runtime is None or runtime.status != "busy":
                return {"behavior": "deny", "message": "Session không còn hoạt động."}
            if rule in self.always:
                return {"behavior": "allow", "updatedInput": tool_input}
            request = {"id": str(uuid.uuid4()), "backend": "claude", "sessionId": sid,
                       "tool": tool, "input": tool_input, "createdAt": now()}
            if arguments.get("tool_use_id"):
                request["toolUseId"] = arguments["tool_use_id"]
            pending = {"request": request, "ready": threading.Event(), "rule": rule}
            self.pending[request["id"]] = pending
            self.bus.emit("permission.requested", sid, request)
        pending["ready"].wait(self.permission_seconds)
        with self.lock:
            if not pending["ready"].is_set():
                self._resolve(pending, "reject", "Hết thời gian chờ duyệt quyền (30 phút).")
            return pending["decision"]

    def _reap(self):
        while not self.closed.wait(min(5, max(0.05, self.idle_seconds / 2))):
            expired = []
            with self.lock:
                for sid, runtime in list(self.runtimes.items()):
                    if runtime.status != "busy" and time.monotonic() - runtime.last_used >= self.idle_seconds:
                        self.runtimes.pop(sid)
                        expired.append(runtime)
            for runtime in expired:
                runtime.stop()

    def close(self):
        if self.closed.is_set():
            return
        self.closed.set()
        with self.lock:
            for pending in list(self.pending.values()):
                self._resolve(pending, "reject", "Bridge đang đóng.")
            runtimes = list(self.runtimes.values())
            self.runtimes.clear()
        for runtime in runtimes:
            runtime.stop()
        self.mcp.shutdown()
        self.mcp.server_close()
        self.mcp_thread.join(timeout=3)
        self.reaper.join(timeout=3)
        self.bus.close()
        shutil.rmtree(str(self.runtime_dir), ignore_errors=True)
        with self.lock:
            self.db.close()
        self.log.info("bridge.stopped")
        for handler in self.log.handlers[:]:
            handler.close()
            self.log.removeHandler(handler)


class ClaudeProcess:
    def __init__(self, bridge, session, model, resume):
        self.bridge, self.sid, self.model = bridge, session["id"], model
        self.auth_signature = bridge.credentials.signature("claude")
        self.status, self.last_used = "idle", time.monotonic()
        self.interrupted, self.stopping = False, False
        self.current, self.blocks, self.tools = None, {}, {}
        self.completed = set()
        config = {"mcpServers": {"rcbridge": {"command": sys.executable,
                  "args": [str(Path(__file__).resolve()), "--mcp-stdio", "--socket", bridge.socket_path,
                           "--session", self.sid]}}}
        self.config_path = bridge.runtime_dir / (self.sid + ".json")
        private_file(self.config_path, encode(config))
        command = [bridge.binary, "-p", "--input-format", "stream-json", "--output-format", "stream-json",
                   "--include-partial-messages", "--verbose", "--permission-prompt-tool", "mcp__rcbridge__approve",
                   "--mcp-config", str(self.config_path), "--strict-mcp-config",
                   "--resume" if resume else "--session-id", self.sid]
        if model:
            command += ["--model", model]
        try:
            self.process = subprocess.Popen(command, cwd=session["directory"], stdin=subprocess.PIPE,
                                            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                                            text=True, encoding="utf-8", bufsize=1, start_new_session=True,
                                            env=bridge.credentials.environment("claude"))
        except (OSError, ValueError):
            raise ApiError(503, "claude_start_failed", "Không khởi động được Claude Code trong thư mục session.")
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()

    def emit(self, kind, data):
        self.bridge.bus.emit(kind, self.sid, data)

    def begin(self):
        self.status = "busy"
        self.current, self.blocks, self.tools = None, {}, {}
        self.completed = set()
        self.emit("session.status", {"status": "busy"})

    def _message(self, mid):
        if self.current is None or self.current["id"] != mid:
            if self.current:
                self.complete_message(self.current)
            self.current = {"id": mid, "role": "assistant", "createdAt": now(), "parts": []}
            self.emit("message.created", dict(self.current))
        return self.current

    def complete_message(self, message, interrupted=False):
        self.bridge.store_message(self.sid, message)
        if message["id"] not in self.completed:
            self.completed.add(message["id"])
            self.emit("message.completed", {"messageId": message["id"], "interrupted": interrupted})

    def consume(self, row):
        kind = row.get("type")
        if row.get("parent_tool_use_id"):
            return  # Nested agent frames cannot mutate the main assistant message.
        if kind == "stream_event":
            event = row.get("event", {})
            etype = event.get("type")
            index = event.get("index", 0)
            if etype == "message_start":
                self._message(event.get("message", {}).get("id") or str(uuid.uuid4()))
                self.blocks = {}
            elif etype == "content_block_start":
                message = self._message(self.current["id"] if self.current else str(uuid.uuid4()))
                block = event.get("content_block", {})
                btype = block.get("type")
                part = {"id": message["id"] + ":" + str(index)}
                if btype in ("text", "thinking"):
                    part.update(type="reasoning" if btype == "thinking" else "text",
                                text=block.get("thinking" if btype == "thinking" else "text", ""))
                elif btype == "tool_use":
                    part.update(id=block["id"], type="tool", tool=block.get("name", ""),
                                input=block.get("input", {}), status="started")
                    self.tools[part["id"]] = (message, part)
                else:
                    return
                self.blocks[index] = (part, "")
                message["parts"].append(part)
                if part["type"] == "tool":
                    self.emit("part.updated", {"messageId": message["id"], "part": dict(part)})
            elif etype == "content_block_delta" and index in self.blocks:
                part, raw = self.blocks[index]
                delta = event.get("delta", {})
                if delta.get("type") in ("text_delta", "thinking_delta"):
                    text = delta.get("text", delta.get("thinking", ""))
                    part["text"] += text
                    self.emit("part.delta", {"messageId": self.current["id"], "partId": part["id"],
                                             "type": part["type"], "delta": text})
                elif delta.get("type") == "input_json_delta":
                    self.blocks[index] = (part, raw + delta.get("partial_json", ""))
            elif etype == "content_block_stop" and index in self.blocks:
                part, raw = self.blocks[index]
                if part["type"] == "tool":
                    try:
                        part["input"] = json.loads(raw) if raw else part["input"]
                    except ValueError:
                        pass
                    part["status"] = "running"
                    self.emit("part.updated", {"messageId": self.current["id"], "part": dict(part)})
        elif kind == "assistant":
            normalized = normal_message(row)
            if normalized:
                message = self._message(normalized["id"])
                for part in normalized["parts"]:
                    # Actual Claude emits one assistant record per block, resetting
                    # its local content index. Preserve the stream's block IDs.
                    existing = next((p for p in message["parts"] if p["id"] == part["id"] and p["type"] == part["type"]), None)
                    if existing is None and part["type"] != "tool":
                        existing = next((p for p in reversed(message["parts"]) if p["type"] == part["type"]), None)
                    if existing:
                        part["id"] = existing["id"]
                        existing.update(part)
                    else:
                        message["parts"].append(part)
                    if part["type"] == "tool":
                        current = existing or part
                        self.tools[part["id"]] = (message, current)
                        self.emit("part.updated", {"messageId": message["id"], "part": dict(current)})
                self.bridge.store_message(self.sid, message)
        elif kind == "user":
            for result in content_of(row):
                owner = self.tools.get(result.get("tool_use_id"))
                if result.get("type") == "tool_result" and owner:
                    message, part = owner
                    part.update(output=result.get("content", ""),
                                status="error" if result.get("is_error") else "completed")
                    self.emit("part.updated", {"messageId": message["id"], "part": dict(part)})
                    self.bridge.store_message(self.sid, message)
        elif kind == "result":
            if row.get("is_error") or str(row.get("subtype", "")).startswith("error"):
                self.fail("claude_error", "Claude Code không hoàn thành lượt chạy.")
            else:
                self.finish()

    def finish(self, interrupted=False):
        if self.status != "busy":
            return
        self.bridge.reject_permissions(self.sid, "Lượt chạy đã kết thúc.")
        if self.current:
            for message, part in self.tools.values():
                if part["status"] in ("started", "running"):
                    part["status"] = "error" if interrupted else "completed"
                    self.emit("part.updated", {"messageId": message["id"], "part": dict(part)})
                    self.bridge.store_message(self.sid, message)
            self.complete_message(self.current, interrupted)
        self.status, self.last_used = "idle", time.monotonic()
        self.emit("session.status", {"status": "idle"})

    def fail(self, code, message):
        self.finish(interrupted=True)
        self.status = "error"
        self.emit("session.error", {"code": code, "message": message})
        self.emit("session.status", {"status": "error"})
        self.bridge.log.info("claude.error code=%s", code)

    def _read(self):
        try:
            while True:
                line = self.process.stdout.readline(MAX_RECORD + 1)
                if not line:
                    break
                if len(line) > MAX_RECORD:
                    while line and not line.endswith("\n"):
                        line = self.process.stdout.readline(MAX_RECORD + 1)
                    continue
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                with self.bridge.lock:
                    if not self.stopping and isinstance(row, dict):
                        self.consume(row)
        finally:
            with self.bridge.lock:
                if not self.stopping and not self.bridge.closed.is_set() and self.status == "busy":
                    self.fail("claude_exited", "Tiến trình Claude Code đã đóng trước khi hoàn thành.")
            self.process.stdout.close()

    def stop(self, interrupt=False):
        self.stopping = True
        process = self.process
        if process.poll() is None:
            try:
                os.killpg(process.pid, signal.SIGINT if interrupt else signal.SIGTERM)
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait(timeout=2)
            except ProcessLookupError:
                pass
        process.stdin.close()
        if threading.current_thread() is not self.reader:
            self.reader.join(timeout=3)


class PermissionServer(socketserver.ThreadingUnixStreamServer):
    daemon_threads = True

    def __init__(self, path, bridge):
        self.bridge = bridge
        super().__init__(path, PermissionHandler)


class PermissionHandler(socketserver.StreamRequestHandler):
    def handle(self):
        try:
            self.connection.settimeout(5)
            request = json.loads(self.rfile.readline(MAX_RECORD + 1))
            result = self.server.bridge.approve(request["sessionId"], request["arguments"])
            self.wfile.write((encode(result) + "\n").encode())
        except (OSError, ValueError, KeyError, TypeError):
            pass


def mcp_stdio(path, sid):
    for line in sys.stdin:
        try:
            request = json.loads(line)
            if "id" not in request:
                continue
            method = request.get("method")
            response = {"jsonrpc": "2.0", "id": request["id"]}
            if method == "initialize":
                result = {"protocolVersion": request.get("params", {}).get("protocolVersion", "2024-11-05"),
                          "capabilities": {"tools": {}}, "serverInfo": {"name": "rcbridge", "version": VERSION}}
            elif method == "ping":
                result = {}
            elif method == "tools/list":
                result = {"tools": [{"name": "approve", "description": "Ask the remote user to approve a tool invocation.",
                          "inputSchema": {"type": "object", "properties": {
                              "tool_name": {"type": "string"}, "input": {"type": "object"},
                              "tool_use_id": {"type": "string"}}, "required": ["tool_name", "input"]}}]}
            elif method == "tools/call" and request.get("params", {}).get("name") == "approve":
                try:
                    with socket.socket(socket.AF_UNIX) as connection:
                        connection.settimeout(1810)
                        connection.connect(path)
                        connection.sendall((encode({"sessionId": sid, "arguments": request["params"]["arguments"]}) + "\n").encode())
                        with connection.makefile("rb") as stream:
                            decision = json.loads(stream.readline(MAX_RECORD + 1))
                except (OSError, ValueError):
                    decision = {"behavior": "deny", "message": "Không kết nối được bridge để duyệt quyền."}
                result = {"content": [{"type": "text", "text": encode(decision)}]}
            else:
                response["error"] = {"code": -32601, "message": "Method not found"}
                result = None
            if result is not None:
                response["result"] = result
            print(encode(response), flush=True)
        except (ValueError, KeyError, TypeError):
            continue


class BridgeHTTPServer(ThreadingHTTPServer):
    daemon_threads = True
    allow_reuse_address = True

    def __init__(self, port, bridge):
        self.bridge = bridge
        super().__init__(("127.0.0.1", port), Handler)

    def handle_error(self, request, client_address):
        self.bridge.log.info("http.connection_error")


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "rc-bridge/" + VERSION

    def log_message(self, *args):
        pass  # HTTP paths, credentials and request bodies never enter logs.

    def do_GET(self):
        self.dispatch()

    def do_POST(self):
        self.dispatch()

    def send_error(self, code, message=None, explain=None):
        self.respond(code, {"error": {"code": "http_error", "message": "Yêu cầu HTTP không hợp lệ."}})

    def respond(self, status, body, headers=None):
        raw = encode(body).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.send_header("Cache-Control", "no-store")
        self.send_header("Connection", "close")
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.end_headers()
        self.wfile.write(raw)
        self.close_connection = True

    def body(self):
        try:
            length = int(self.headers.get("Content-Length", "0"))
            if length <= 0 or length > MAX_RECORD:
                raise ValueError()
            self.connection.settimeout(10)
            raw = self.rfile.read(length)
            body = json.loads(raw)
            if not isinstance(body, dict):
                raise ValueError()
            return body
        except (ValueError, OSError):
            raise ApiError(400, "invalid_json", "Nội dung JSON không hợp lệ hoặc quá lớn.")

    def dispatch(self):
        bridge = self.server.bridge
        expected = "Basic " + base64.b64encode(("rc:" + bridge.password).encode()).decode()
        if not hmac.compare_digest(self.headers.get("Authorization", "").encode(), expected.encode()):
            self.respond(401, {"error": {"code": "unauthorized", "message": "Cần xác thực bridge."}},
                         {"WWW-Authenticate": 'Basic realm="rc-bridge"'})
            return
        try:
            url = urlsplit(self.path)
            path = [unquote(part) for part in url.path.strip("/").split("/")]
            query = parse_qs(url.query)
            if self.command == "GET":
                if path == ["events"]:
                    self.events()
                    return
                if path == ["info"]:
                    result = bridge.info()
                elif path == ["sessions"]:
                    result = bridge.sessions(query.get("backend", [None])[0])
                elif len(path) == 3 and path[0] == "sessions" and path[2] == "messages":
                    try:
                        limit = int(query.get("limit", ["100"])[0])
                        if not 1 <= limit <= 500:
                            raise ValueError()
                    except ValueError:
                        raise ApiError(400, "invalid_limit", "Limit phải nằm trong khoảng 1–500.")
                    result = bridge.messages(path[1], limit, query.get("before", [None])[0])
                elif path == ["permissions"]:
                    result = bridge.permissions()
                else:
                    raise ApiError(404, "not_found", "Không tìm thấy endpoint.")
                self.respond(200, result)
            else:
                if path == ["sessions"]:
                    self.respond(201, bridge.create(self.body()))
                elif len(path) == 3 and path[0] == "sessions" and path[2] == "prompt":
                    self.respond(202, bridge.prompt(path[1], self.body()))
                elif len(path) == 3 and path[0] == "sessions" and path[2] == "interrupt":
                    self.respond(200, bridge.interrupt(path[1]))
                elif len(path) == 3 and path[0] == "permissions" and path[2] == "reply":
                    self.respond(200, bridge.reply(path[1], self.body()))
                else:
                    raise ApiError(404, "not_found", "Không tìm thấy endpoint.")
        except ApiError as error:
            self.respond(error.status, {"error": {"code": error.code, "message": error.message}})
        except (BrokenPipeError, ConnectionResetError):
            pass
        except Exception:
            bridge.log.info("http.internal_error")
            self.respond(500, {"error": {"code": "internal_error", "message": "Bridge gặp lỗi nội bộ."}})

    def events(self):
        bridge = self.server.bridge
        channel = bridge.bus.subscribe()
        try:
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.send_header("Cache-Control", "no-cache")
            self.send_header("Connection", "close")
            self.end_headers()
            self.connection.settimeout(5)
            self.wfile.write(b": hb\n\n")
            self.wfile.flush()
            while not bridge.closed.is_set():
                try:
                    event = channel.get(timeout=bridge.heartbeat_seconds)
                    if event is None:
                        break
                    payload = ("data: " + encode(event) + "\n\n").encode()
                except queue.Empty:
                    payload = b": hb\n\n"
                self.wfile.write(payload)
                self.wfile.flush()
        except OSError:
            pass
        finally:
            bridge.bus.unsubscribe(channel)
            self.close_connection = True


def self_test():
    # No credentials, CLI, home files or network required.
    row = {"type": "assistant", "uuid": "test", "message": {"content": [
        {"type": "thinking", "thinking": "ok"}, {"type": "text", "text": "pong"}]}}
    assert normal_message(row)["parts"][0]["type"] == "reasoning"
    bus = EventBus()
    listener = bus.subscribe()
    bus.emit("session.status", "test", {"status": "idle"})
    assert listener.get_nowait()["data"]["status"] == "idle"
    bus.close()
    print("rc-bridge self-test: OK")


def listener_pids(port):
    if shutil.which("lsof"):
        probe = subprocess.run(["lsof", "-nP", "-tiTCP:" + str(port), "-sTCP:LISTEN"],
                               capture_output=True, text=True, timeout=5)
        if probe.returncode not in (0, 1):
            raise ValueError("listener lookup failed")
        return [int(pid) for pid in probe.stdout.split()]
    if shutil.which("ss"):
        probe = subprocess.run(["ss", "-H", "-ltnp", "sport = :" + str(port)],
                               capture_output=True, text=True, timeout=5)
        pids = [int(pid) for pid in re.findall(r"pid=(\d+)", probe.stdout)]
        if probe.returncode or (probe.stdout.strip() and not pids):
            raise ValueError("cannot identify listener")
        return list(set(pids))
    raise ValueError("lsof or ss required")


def is_bridge_command(command, script, port):
    try:
        args = shlex.split(command)
        if len(args) < 2 or not re.fullmatch(r"python3(?:\.\d+)?", Path(args[0]).name):
            return False
        if args[1] != script:
            return False
        options = args[2:]
        return options == ["--port", str(port)] or (port == 4097 and not options)
    except ValueError:
        return False


def manage_listener(port, stop):
    """Fail closed; never use a PID file or a broad pkill pattern."""
    try:
        pids = listener_pids(port)
        script = str(Path(__file__).absolute())
        def verified(pid):
            probe = subprocess.run(["ps", "-p", str(pid), "-ww", "-o", "command="],
                                   capture_output=True, text=True, timeout=3)
            return probe.returncode == 0 and is_bridge_command(probe.stdout.strip(), script, port)
        if not pids:
            return 0 if stop else 73
        if not all(verified(pid) for pid in pids):
            return 73
        if stop:
            for pid in pids:
                if not verified(pid):
                    return 73
                os.kill(pid, signal.SIGTERM)
            deadline = time.monotonic() + 5
            for pid in pids:
                while time.monotonic() < deadline:
                    try:
                        os.kill(pid, 0)
                    except ProcessLookupError:
                        break
                    time.sleep(0.05)
                else:
                    # Recheck identity after the grace period, including PID reuse.
                    if not verified(pid):
                        return 73
                    os.kill(pid, signal.SIGKILL)
        return 0
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return 73


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", action="version", version=VERSION)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--port", type=int, default=4097)
    parser.add_argument("--check-listener", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--stop-listener", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--mcp-stdio", action="store_true", help=argparse.SUPPRESS)
    parser.add_argument("--socket", help=argparse.SUPPRESS)
    parser.add_argument("--session", help=argparse.SUPPRESS)
    parser.add_argument("--auth-action", choices=("status", "save", "login"), help=argparse.SUPPRESS)
    parser.add_argument("--auth-backend", choices=("claude", "antigravity"), help=argparse.SUPPRESS)
    parser.add_argument("--auth-binary", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.auth_action:
        if not args.auth_backend:
            parser.error("Thiếu backend xác thực.")
        sys.exit(auth_cli(args))
    if args.self_test:
        self_test()
        return
    if args.mcp_stdio:
        mcp_stdio(args.socket, args.session)
        return
    if args.check_listener or args.stop_listener:
        sys.exit(manage_listener(args.port, args.stop_listener))
    password = sys.stdin.readline(4098).rstrip("\r\n")
    if not password or len(password) > 4096:
        parser.error("Cần mật khẩu không rỗng từ dòng đầu stdin (tối đa 4096 ký tự).")
    os.umask(0o077)
    bridge = Bridge(password)
    server = None
    try:
        server = BridgeHTTPServer(args.port, bridge)
        def stop(signum, frame):
            raise KeyboardInterrupt()
        signal.signal(signal.SIGTERM, stop)
        server.serve_forever(poll_interval=0.25)
    except KeyboardInterrupt:
        pass
    except OSError:
        bridge.log.info("bridge.bind_failed")
        sys.exit(1)
    finally:
        if server:
            server.server_close()
        bridge.close()


if __name__ == "__main__":
    main()
