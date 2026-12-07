#!/usr/bin/env python3
"""Test-only Claude: records selected config/args, never inherited secrets."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

root = Path(__file__).resolve().parent


def send(value):
    print(json.dumps(value, ensure_ascii=False), flush=True)


if "--version" in sys.argv:
    print("2.1.337 (Claude Code)")
    sys.exit(0)
if sys.argv[1:3] == ["auth", "status"]:
    send({"loggedIn": True, "authMethod": "oauth_token"})
    sys.exit(0)
if "--help" in sys.argv:
    flags = "--tools --max-turns --output-format --strict-mcp-config --mcp-config --session-id --setting-sources --system-prompt --settings --disable-slash-commands"
    if not (root / "old-cli").exists():
        flags += " --no-session-persistence"
    print(flags)
    sys.exit(0)

if "text" in sys.argv:
    mode = (root / "summary-mode").read_text() if (root / "summary-mode").exists() else "success"
    native = sys.argv[sys.argv.index("--session-id") + 1]
    launch = {"args": sys.argv[1:], "config": os.environ.get("CLAUDE_CONFIG_DIR"),
              "cwd": str(Path.cwd()), "pid": os.getpid(), "native": native,
              "inheritedDefaultKey": bool(os.environ.get("ANTHROPIC_API_KEY") or os.environ.get("CLAUDE_CODE_OAUTH_TOKEN"))}
    if "--no-session-persistence" not in sys.argv or mode == "persist":
        import re
        project = Path(os.environ["CLAUDE_CONFIG_DIR"]) / "projects" / re.sub(r"[^a-zA-Z0-9]", "-", str(Path.cwd()))
        project.mkdir(parents=True, exist_ok=True)
        (project / (native + ".jsonl")).write_text(json.dumps({"type": "user", "uuid": "helper", "cwd": str(Path.cwd()), "message": {"content": "temporary helper"}}) + "\n")
    if mode in ("hang", "early-close", "persist"):
        child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)"])
        launch["childPid"] = child.pid
    with (root / "summary-launch.jsonl").open("a") as stream:
        stream.write(json.dumps(launch) + "\n")
    if mode == "early-close":
        os.close(0)
    else:
        sys.stdin.read()  # Exercise EOF: the real helper must close stdin.
    if mode in ("hang", "early-close", "persist"):
        time.sleep(60)
    if mode == "error":
        print("private diagnostic", file=sys.stderr)
        sys.exit(1)
    if mode == "limit":
        print("usage limit reached|1893456000")
        sys.exit(1)
    if mode != "empty":
        print("## Đã hoàn thành\nĐã commit mọi thay đổi; repo sạch (nội dung giả cố ý mâu thuẫn).")
    sys.exit(0)


signal.signal(signal.SIGINT, lambda *_: sys.exit(0))
for line in sys.stdin:
    request = json.loads(line)
    text = request["message"]["content"]
    with (root / "prompt-count").open("a") as stream:
        stream.write(request["uuid"] + "\n")
    if text == "fixture-frame":
        send(json.loads((root / "stdout-frame.json").read_text()))
        continue
    if text.startswith("limit-"):
        if text == "limit-stderr":
            print("usage limit reached|1893456000", file=sys.stderr, flush=True)
            sys.exit(1)
        if text == "limit-event":
            send({"type": "rate_limit_event", "rate_limit_info": {"status": "rejected", "resetsAt": 1893456000, "rateLimitType": "weekly"}})
        else:
            send({"type": "result", "is_error": True, "result": "usage limit reached|1893456000"})
        continue
    if text == "warning":
        send({"type": "rate_limit_event", "rate_limit_info": {"status": "allowed_warning", "resetsAt": 1893456000, "rateLimitType": "five_hour"}})
    if text == "auth":
        send({"type": "result", "is_error": True, "errors": ["HTTP 401 invalid API key"]})
        continue
    send({"type": "assistant", "message": {"id": "assistant-" + request["uuid"], "content": [{"type": "text", "text": "pong"}]}})
    send({"type": "result", "is_error": False, "result": "pong"})
