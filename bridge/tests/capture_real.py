"""Capture two small real turns, sanitize them, and keep only protocol fixtures.

Run from the repository root: python3 bridge/tests/capture_real.py
No raw output or credentials are printed or retained.
"""
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location("bridge", str(ROOT / "bridge/rc_bridge.py"))
bridge = importlib.util.module_from_spec(spec)
spec.loader.exec_module(bridge)


def sanitize(value, work):
    if isinstance(value, dict):
        return {key: sanitize(item, work) for key, item in value.items()
                if key not in ("apiKey", "accessToken", "refreshToken", "account", "email", "organizationUuid",
                               "mcp_servers", "plugins", "agents", "skills", "tools", "apiKeySource", "signature",
                               "memory_paths", "slash_commands", "terminal_slash_commands")}
    if isinstance(value, list):
        return [sanitize(item, work) for item in value]
    if isinstance(value, str):
        value = value.replace(str(work), "/home/user/project").replace(str(Path.home()), "/home/user")
        return re.sub(r"sk-ant-[A-Za-z0-9_-]+", "[redacted]", value)
    return value


def main():
    binary = bridge.find_claude()
    if not binary:
        raise SystemExit("Claude Code is unavailable")
    fixtures = ROOT / "bridge/tests/fixtures"
    fixtures.mkdir(exist_ok=True)
    frames, transcript = [], []
    with tempfile.TemporaryDirectory(prefix="capture-", dir=str(ROOT / "bridge")) as directory:
        work = Path(directory)
        (work / "sample.txt").write_text("fixture-pong\n")
        command = [binary, "-p", "--input-format", "stream-json", "--output-format", "stream-json",
                   "--include-partial-messages", "--verbose", "--model", "haiku", "--no-session-persistence",
                   "--strict-mcp-config", "--mcp-config", '{"mcpServers":{}}', "--setting-sources", "",
                   "--tools", "Read", "--allowedTools", "Read", "--system-prompt", "Follow the user's short instruction exactly."]
        process = subprocess.Popen(command, cwd=str(work), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                   stderr=subprocess.DEVNULL, text=True)
        try:
            for prompt in ("Reply exactly: pong", "Use Read to read sample.txt then reply exactly: fixture-pong"):
                user = {"type": "user", "uuid": str(uuid.uuid4()), "timestamp": bridge.now(),
                        "cwd": str(work), "message": {"role": "user", "content": prompt}}
                transcript.append(sanitize(user, work))
                process.stdin.write(json.dumps({k: v for k, v in user.items() if k not in ("cwd", "timestamp")}) + "\n")
                process.stdin.flush()
                # Alarm bounds real usage without logging private CLI stderr.
                import signal
                signal.signal(signal.SIGALRM, lambda *_: (_ for _ in ()).throw(TimeoutError("real capture timed out")))
                signal.alarm(90)
                for line in process.stdout:
                    row = json.loads(line)
                    if row.get("type") in ("stream_event", "assistant", "user", "result", "system"):
                        cleaned = sanitize(row, work)
                        frames.append(cleaned)
                        if row.get("type") in ("assistant", "user"):
                            transcript.append(dict(cleaned, cwd="/home/user/project", timestamp=bridge.now()))
                    if row.get("type") == "result":
                        if row.get("is_error"):
                            raise RuntimeError("Real Claude turn failed")
                        break
                else:
                    raise RuntimeError("Claude exited before result")
                signal.alarm(0)
        finally:
            process.stdin.close()
            process.terminate()
            process.wait(timeout=5)
            process.stdout.close()
        if not any(p.get("type") == "tool_use" for row in transcript for p in bridge.content_of(row)):
            raise RuntimeError("Real capture did not call Read")
        frames = sanitize_partial_inputs(frames, work)
        (fixtures / "claude_stream.jsonl").write_text("".join(json.dumps(row, ensure_ascii=False) + "\n" for row in frames))
        (fixtures / "claude_session.jsonl").write_text("".join(json.dumps(row, ensure_ascii=False) + "\n" for row in transcript))
        print("Claude Code capture: 2 haiku turns, text + Read, sanitized stream-json and transcript OK")


def sanitize_partial_inputs(frames, work):
    pending = []
    for row in frames:
        event = row.get("event", {})
        if event.get("delta", {}).get("type") == "input_json_delta":
            pending.append(event["delta"])
        elif event.get("type") == "content_block_stop" and pending:
            combined = "".join(item["partial_json"] for item in pending)
            combined = sanitize(combined, work)
            for item in pending:
                item["partial_json"] = ""
            pending[0]["partial_json"] = combined
            pending = []
    return frames


if __name__ == "__main__":
    main()
