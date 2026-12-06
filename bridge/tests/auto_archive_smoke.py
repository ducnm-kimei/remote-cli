"""Run once after verify: dry-run then apply against isolated worktree metadata.

The user's native CLI data is outside task 057's allowed filesystem scope.
This smoke uses a real OS PID in the official registry, but synthetic sessions;
it must not be reported as acceptance against the user's current Claude session.
"""
import hashlib
import json
import os
from pathlib import Path
import tempfile
import time
import uuid

from test_bridge import ROOT, rc


def smoke():
    with tempfile.TemporaryDirectory(prefix="as-", dir=ROOT / "bridge") as temporary:
        work = Path(temporary)
        home = work / "home"
        config = home / ".claude"
        project = config / "projects" / "fixture"
        project.mkdir(parents=True)
        ids, signatures = [], {}
        for _ in range(3):
            native = str(uuid.uuid4())
            ids.append(native)
            path = project / (native + ".jsonl")
            path.write_text(json.dumps({"type": "user", "cwd": str(work),
                                        "message": {"content": "Synthetic fixture"}}) + '\n{"type":"result"}\n')
            old = time.time() - 601
            os.utime(path, (old, old))
            signatures[path] = path.stat().st_mtime_ns, hashlib.sha256(path.read_bytes()).digest()
        registry = config / "sessions"
        registry.mkdir()
        started = rc.process_started(os.getpid())
        assert started is not None
        (registry / (str(os.getpid()) + ".json")).write_text(json.dumps({
            "pid": os.getpid(), "sessionId": ids[0], "procStart": started,
            "status": "idle", "kind": "interactive", "cwd": str(work)}))
        bridge = rc.Bridge("fixture", state=work / "state", home=home, alias_output="",
                           binary=False, agy_binary=False, auto_archive_minutes=5, auto_archive_dry_run=True)
        try:
            before = len(bridge.sessions("claude"))
            bridge.scan_at = None
            bridge.refresh_snapshot(True)
            assert bridge.db.execute("SELECT count(*) FROM session_flags WHERE archived=1").fetchone()[0] == 0
            dry = bridge.auto_archive({aid: files.index for aid, files in bridge.file_accounts.items()})
            assert dry == 2
            bridge.auto_archive_dry_run = False
            bridge.scan_at = None
            bridge.refresh_snapshot(True)
            after = len(bridge.sessions("claude"))
            archived = bridge.sessions("claude", archived=True)
            assert before == 3 and after == 1 and len(archived) == 2
            assert all(row["archivedBy"] == "auto" for row in archived)
            protected = bridge.default_account + ":" + ids[0]
            assert not bridge.flag(protected).get("archived", False)
            assert all((path.stat().st_mtime_ns, hashlib.sha256(path.read_bytes()).digest()) == signature
                       for path, signature in signatures.items())
            return {"status": "passed", "scope": "synthetic_worktree_only", "autoArchiveMinutes": 5,
                    "before": before, "dryRunEligible": dry, "after": after, "archived": len(archived),
                    "liveRegistryPidProtected": True, "transcriptsUnchanged": True,
                    "nativeUserSessions": "not_accessed_outside_worktree"}
        finally:
            bridge.close()


if __name__ == "__main__":
    print(json.dumps(smoke()))
