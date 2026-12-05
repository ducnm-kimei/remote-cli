"""Manual, non-billable task 034 survey. Downloaded CLIs and HOME stay in this worktree.

Run: python3 bridge/tests/survey_login.py
Auth output is consumed in memory; only categorical verdicts are printed.
"""
import hashlib
import importlib.util
import json
from pathlib import Path
import subprocess
import tarfile
import tempfile
import sys

ROOT = Path(__file__).resolve().parents[2]
WORK = ROOT / "bridge/.agy-survey"


def fetch(url):
    return subprocess.run(["curl", "-fsSL", url], capture_output=True, check=True, timeout=45).stdout


def download(url, target, digest, algorithm):
    if not target.exists() or hashlib.new(algorithm, target.read_bytes()).hexdigest() != digest:
        subprocess.run(["curl", "-fsSL", "--continue-at", "-", "--max-time", "45", "-o", str(target), url], check=True)
    if hashlib.new(algorithm, target.read_bytes()).hexdigest() != digest:
        raise RuntimeError("Release checksum mismatch")


def main():
    WORK.mkdir(exist_ok=True)
    claude_base = "https://downloads.claude.ai/claude-code-releases"
    version = fetch(claude_base + "/latest").decode().strip()
    manifest = json.loads(fetch(claude_base + "/" + version + "/manifest.json"))
    claude = WORK / "claude"
    download(claude_base + "/" + version + "/darwin-arm64/claude", claude,
             manifest["platforms"]["darwin-arm64"]["checksum"], "sha256")
    claude.chmod(0o700)
    if "--download-claude" in sys.argv:
        print("Claude binary verified")
        return
    agy_manifest = json.loads(fetch(
        "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/darwin_arm64.json"))
    archive = WORK / "agy.tar.gz"
    download(agy_manifest["url"], archive, agy_manifest["sha512"], "sha512")
    agy = WORK / "agy"
    with tarfile.open(archive) as bundle:
        with bundle.extractfile("antigravity") as source:
            agy.write_bytes(source.read())
    agy.chmod(0o700)
    if "--download-agy" in sys.argv:
        print("Antigravity binary verified")
        return
    spec = importlib.util.spec_from_file_location("survey_bridge", ROOT / "bridge/rc_bridge.py")
    rc = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(rc)
    # Block native credential access in addition to using a clean environment and
    # HOME. No OAuth login is completed, and no prompt/model request is made.
    profile = ('(version 1)(allow default)'
               '(deny file-read* (regex #"/Keychains/"))'
               '(deny process-exec (regex #"/security$"))'
               '(deny mach-lookup (global-name "com.apple.securityd"))')
    with tempfile.TemporaryDirectory(prefix="home-", dir=WORK) as temporary:
        home = Path(temporary)
        environment = {"HOME": temporary, "PATH": "/usr/bin:/bin", "TMPDIR": temporary,
                       "CLAUDE_CONFIG_DIR": str(home / ".claude"), "BROWSER": "false",
                       "SSH_CONNECTION": "127.0.0.1 1 127.0.0.1 22", "NO_COLOR": "1",
                       "DISABLE_AUTOUPDATER": "1", "AGY_DISABLE_AUTO_UPDATE": "1"}
        for configured in (False, True):
            env = dict(environment)
            if configured:
                env["ANTHROPIC_API_KEY"] = "dummy"
            result = subprocess.run(["sandbox-exec", "-p", profile, str(claude), "auth", "status", "--json"],
                                    env=env, cwd=home, capture_output=True, text=True, timeout=20)
            value = json.loads(result.stdout)
            assert value.get("loggedIn") is configured
            print("Claude " + version + (" dummy API key: loggedIn" if configured else " empty HOME: loggedOut"))
        adapter = type("SurveyAdapter", (), {
            "binary": "sandbox-exec", "env": environment,
        })()
        # A small executable wrapper keeps ACP subprocess invocation unchanged.
        wrapper = WORK / "agy-isolated"
        import shlex
        wrapper.write_text("#!/bin/sh\nexec sandbox-exec -p " + shlex.quote(profile) + " " + shlex.quote(str(agy)) + ' "$@"\n')
        wrapper.chmod(0o700)
        adapter.binary = str(wrapper)
        client = rc.AgyACP(adapter, str(home), timeout=12)
        try:
            initialized = client.initialize()
            print("Antigravity " + agy_manifest["version"] + " initialize: authMethods=" +
                  ",".join(method["id"] for method in initialized.get("authMethods", [])))
            try:
                client.call("session/list", {})
            except rc.ApiError as error:
                print("Antigravity empty HOME session/list: " + error.code)
        finally:
            client.close()
        print("Antigravity empty HOME OAuth file present: " + str((home / ".gemini/oauth_creds.json").exists()))
        print("Antigravity Gemini env configured: " + str(rc.agy_login_status(str(agy), dict(environment, GEMINI_API_KEY="dummy"))))


if __name__ == "__main__":
    main()
