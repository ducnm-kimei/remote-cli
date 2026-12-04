#!/usr/bin/env python3
"""Condense an opencode session into a handoff summary for a fresh session.

Usage: oc-handoff.py <session-id> <workdir> <out.md> [model]

The provider caps one conversation at ~100 model turns, so a long task must
continue in a new session. This exports the old session, keeps what matters
(user requests, assistant conclusions, tool calls, recent errors), asks the
model for a structured summary in a separate short session, and writes it.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request

MAX_TRANSCRIPT = 60_000  # characters sent to the summarizer
OPENCODE_URL = os.environ.get("OC_SERVER", "http://127.0.0.1:4096")


def export(session_id: str, workdir: str) -> dict:
    # Write to a file: large exports get truncated when read through a pipe.
    with tempfile.TemporaryFile(mode="w+", encoding="utf-8") as fh:
        subprocess.run(["opencode", "export", session_id], cwd=workdir,
                       stdout=fh, stderr=subprocess.DEVNULL, check=True)
        fh.seek(0)
        out = fh.read()
    return json.loads(out[out.index("{"):])


def condense(data: dict) -> str:
    lines = []
    for msg in data.get("messages", []):
        role = msg.get("info", {}).get("role", "?")
        for part in msg.get("parts", []):
            kind = part.get("type")
            if kind == "text" and part.get("text", "").strip():
                text = part["text"].strip()
                limit = 4000 if role == "user" else 1200
                lines.append(f"[{role}] {text[:limit]}")
            elif kind == "tool":
                state = part.get("state", {})
                inp = state.get("input", {}) or {}
                target = (inp.get("filePath") or inp.get("command") or inp.get("pattern")
                          or inp.get("description") or "")
                line = f"[tool {part.get('tool')} {state.get('status', '')}] {str(target)[:160]}"
                if state.get("status") == "error":
                    line += f" -> ERROR {str(state.get('error', ''))[:300]}"
                lines.append(line)
    text = "\n".join(lines)
    if len(text) > MAX_TRANSCRIPT:  # keep the beginning (task) and the most recent work
        head = text[:15_000]
        tail = text[-(MAX_TRANSCRIPT - 15_000):]
        text = head + "\n…(lược bớt phần giữa)…\n" + tail
    return text


PROMPT = """Dưới đây là nhật ký rút gọn của một phiên agent lập trình bị cắt giữa chừng
(do giới hạn số lượt của provider). Viết BẢN BÀN GIAO ngắn gọn, chính xác để một phiên
agent mới làm tiếp mà không phải làm lại. Không gọi công cụ nào, chỉ trả lời văn bản, theo đúng mục:

## Mục tiêu
## Đã hoàn thành
## Quyết định / quy ước đã chọn
## File đã tạo/sửa (và vai trò)
## Vấn đề đang gặp (lỗi test, lỗi build… kèm thông điệp)
## Việc còn lại (theo thứ tự nên làm)
## Lệnh kiểm tra cần chạy

Nhật ký:
"""


SYSTEM = ("Bạn viết bản bàn giao cho agent lập trình. Chỉ trả lời văn bản, đúng các mục được "
          "yêu cầu, cụ thể (tên file, thông điệp lỗi, lệnh). Không bịa thông tin không có trong nhật ký.")


def api(method: str, path: str, directory: str, body=None, timeout: int = 60):
    url = f"{OPENCODE_URL}{path}?directory={urllib.parse.quote(directory)}"
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, method=method, data=data,
                                 headers={"content-type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read()
    return json.loads(raw) if raw else None


def summarize(transcript: str, directory: str, model: str | None) -> str:
    """Ask the model through the opencode server with every tool disabled.

    Built-in hidden agents don't fit: `summary` ignores the requested format and
    `compaction` fails when invoked directly, so set the system prompt ourselves.
    """
    tool_ids = api("GET", "/experimental/tool/ids", directory)
    body = {"system": SYSTEM, "tools": {tool: False for tool in tool_ids},
            "parts": [{"type": "text", "text": PROMPT + transcript}]}
    if model and "/" in model:
        provider, model_id = model.split("/", 1)
        body["model"] = {"providerID": provider, "modelID": model_id}
    session = api("POST", "/session", directory, {"title": "handoff (tạm)"})["id"]
    try:
        reply = api("POST", f"/session/{session}/message", directory, body, timeout=600)
    finally:  # scaffolding only: never leave it behind as a lane
        try:
            api("DELETE", f"/session/{session}", directory)
        except OSError:
            pass
    return "\n".join(p.get("text", "") for p in reply.get("parts", []) if p.get("type") == "text")


def main() -> int:
    session_id, workdir, out_path = sys.argv[1:4]
    model = sys.argv[4] if len(sys.argv) > 4 else None
    transcript = condense(export(session_id, workdir))
    try:
        summary = summarize(transcript, os.path.abspath(workdir), model)
    except (OSError, ValueError, KeyError) as err:
        print(f"oc-handoff: không tóm tắt được ({err}); dùng nhật ký rút gọn", file=sys.stderr)
        summary = ""
    if not summary.strip():
        # Fall back to the raw condensed log so the next session still has context.
        summary = "## Nhật ký rút gọn của phiên trước\n" + transcript[-20_000:]
    with open(out_path, "w", encoding="utf-8") as fh:
        fh.write(summary.strip() + "\n")
    print(f"oc-handoff: {len(transcript)} ký tự nhật ký → {len(summary)} ký tự bàn giao", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
