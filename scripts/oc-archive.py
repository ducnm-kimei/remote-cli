#!/usr/bin/env python3
"""Archive a finished task's opencode sessions and delete its temporary ones.

Usage: scripts/oc-archive.py <worktree-dir> [server-url]
Sessions are matched by directory == worktree. Titles starting with
"handoff" (temporary summarizer sessions) are deleted; the rest are archived
(hidden from session lists, still restorable). Best effort: never fails ship.
"""
import json
import sys
import time
import urllib.parse
import urllib.request


def call(method, url, body=None):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(url, data=data, method=method,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=15) as resp:
        raw = resp.read()
    return json.loads(raw) if raw else None


def main():
    if len(sys.argv) < 2:
        print(__doc__.strip(), file=sys.stderr)
        return 2
    wt = sys.argv[1]
    base = sys.argv[2] if len(sys.argv) > 2 else "http://127.0.0.1:4096"
    q = "?" + urllib.parse.urlencode({"directory": wt})
    try:
        sessions = call("GET", f"{base}/session{q}") or []
    except Exception as exc:  # server down: nothing to do
        print(f"oc-archive: bỏ qua ({exc})")
        return 0
    archived = deleted = 0
    for s in sessions:
        if s.get("directory") != wt or (s.get("time") or {}).get("archived"):
            continue
        sid = s["id"]
        try:
            if str(s.get("title", "")).startswith("handoff"):
                call("DELETE", f"{base}/session/{sid}{q}")
                deleted += 1
            else:
                call("PATCH", f"{base}/session/{sid}{q}",
                     {"time": {"archived": int(time.time() * 1000)}})
                archived += 1
        except Exception as exc:
            print(f"oc-archive: lỗi {sid}: {exc}")
    print(f"oc-archive: lưu trữ {archived}, xoá {deleted} session tạm")
    return 0


if __name__ == "__main__":
    sys.exit(main())
