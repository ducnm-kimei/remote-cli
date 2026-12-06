#!/usr/bin/env python3
"""Run the completion regression suite in an isolated directory over SSH.

Only this checkout's Python sources/fixtures are sent. Both CLI subprocesses
are deterministic fakes. The deployed bridge, sessions and settings are untouched.
"""
import io
from pathlib import Path
import shlex
import subprocess
import sys
import tarfile


ROOT = Path(__file__).resolve().parents[2]
REMOTE = r'''
import io, os, pathlib, subprocess, sys, tarfile, tempfile
with tempfile.TemporaryDirectory(prefix="remotecli-completion-") as temporary:
    root = pathlib.Path(temporary)
    with tarfile.open(fileobj=io.BytesIO(sys.stdin.buffer.read()), mode="r:gz") as archive:
        for member in archive:
            relative = pathlib.PurePosixPath(member.name)
            if not member.isfile() or relative.is_absolute() or ".." in relative.parts:
                raise ValueError("Unexpected smoke-test member")
            target = root.joinpath(*relative.parts)
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(archive.extractfile(member).read())
    print("Completion smoke platform:", sys.platform, flush=True)
    result = subprocess.run([sys.executable, "-m", "unittest", "discover",
        "bridge/tests", "-p", "test_session_completion.py"], cwd=str(root),
        env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))
    sys.exit(result.returncode)
'''


def main():
    if len(sys.argv) != 2:
        raise SystemExit("Usage: python3 bridge/tests/completion_smoke.py user@host")
    files = [ROOT / "bridge/rc_bridge.py"]
    files += [ROOT / ("bridge/tests/" + name) for name in (
        "test_session_completion.py", "test_bridge.py", "test_auto_archive.py",
        "test_antigravity.py", "fake_claude.py", "fake_agy.py")]
    files += sorted((ROOT / "bridge/tests/fixtures").iterdir())
    payload = io.BytesIO()
    with tarfile.open(fileobj=payload, mode="w:gz") as archive:
        for path in files:
            if path.is_file():
                archive.add(str(path), arcname=str(path.relative_to(ROOT)), recursive=False)
    result = subprocess.run(["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=12",
        "-o", "StrictHostKeyChecking=yes", sys.argv[1],
        "python3 -c " + shlex.quote(REMOTE)], input=payload.getvalue())
    raise SystemExit(result.returncode)


if __name__ == "__main__":
    main()
