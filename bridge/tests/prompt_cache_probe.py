"""Read-only CLI preflight for the prompt-cache experiment (no model requests).

Run from the worktree root: python3 bridge/tests/prompt_cache_probe.py
Only numeric versions, capabilities and auth booleans leave the child processes.
HOME, native CLI config, XDG directories and temporary files stay in the worktree.
The paid, terminal-to-app experiment is described in docs/multi-cli/prompt-cache.md.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile


ROOT = Path(__file__).resolve().parents[2]
TIMEOUT = 10
FLAGS = ("--print", "--strict-mcp-config", "--mcp-config", "--permission-prompt-tool")


def discover(name):
    binary = shutil.which(name)
    if binary:
        return binary
    # Match SSH login PATH discovery without reading another checkout or HOME.
    try:
        result = subprocess.run(["zsh", "-lc", "command -v " + name], cwd=ROOT,
                                capture_output=True, text=True, timeout=TIMEOUT)
        candidate = result.stdout.strip()
        return candidate if result.returncode == 0 and os.path.isabs(candidate) and "\n" not in candidate else None
    except (OSError, subprocess.TimeoutExpired):
        return None


def environment(work):
    home = work / "home"
    paths = {"HOME": home, "CLAUDE_CONFIG_DIR": home / ".claude", "CODEX_HOME": home / ".codex",
             "OPENCODE_CONFIG_DIR": home / ".opencode", "XDG_CONFIG_HOME": home / ".config",
             "XDG_CACHE_HOME": home / ".cache", "XDG_DATA_HOME": home / ".local/share",
             "XDG_STATE_HOME": home / ".local/state", "TMPDIR": work / "tmp",
             "CLAUDE_CODE_TMPDIR": work / "tmp"}
    for path in paths.values():
        path.mkdir(parents=True, exist_ok=True)
    env = {key: value for key, value in os.environ.items() if key not in (
        "OPENCODE_CONFIG", "OPENCODE_CONFIG_CONTENT", "CLAUDE_CODE_SETTINGS_PATH")}
    env.update({key: str(path) for key, path in paths.items()})
    env.update(CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1", OPENCODE_DISABLE_AUTOUPDATE="1",
               OPENCODE_DISABLE_MODELS_FETCH="1", DO_NOT_TRACK="1")
    return env


def invoke(binary, args, work, env):
    try:
        result = subprocess.run([binary] + args, cwd=work, env=env, capture_output=True,
                                text=True, timeout=TIMEOUT)
        return result.returncode, result.stdout, result.stderr
    except subprocess.TimeoutExpired:
        return None, "", ""
    except OSError:
        return None, "", ""


def survey(name, binary, work, env):
    if not binary:
        return {"installed": False}
    code, stdout, stderr = invoke(binary, ["--version"], work, env)
    match = re.search(r"\b\d+\.\d+\.\d+\b", stdout + stderr) if code == 0 else None
    report = {"installed": True, "version": match.group() if match else None}
    args = {"claude": ["--help"], "agy": ["--help"],
            "codex": ["exec", "resume", "--help"], "opencode": ["run", "--help"]}[name]
    code, stdout, stderr = invoke(binary, args, work, env)
    output = stdout + stderr
    report["helpExitCode"] = code
    if name == "claude":
        # Some versions intentionally omit permission-prompt-tool from help.
        report["helpAdvertises"] = {flag: flag in output for flag in FLAGS}
        code, output, _ = invoke(binary, ["auth", "status", "--json"], work, env)
        try:
            status = json.loads(output)
        except ValueError:
            status = None
        logged_in = status.get("loggedIn") if isinstance(status, dict) else None
        report["scopedAuth"] = ("logged_in" if logged_in is True else
                                "logged_out" if logged_in is False else "unknown")
        report["authExitCode"] = code
    elif name == "codex":
        report["resumeHelp"] = code == 0 and "SESSION_ID" in output
        code, stdout, stderr = invoke(binary, ["login", "status"], work, env)
        report["scopedAuth"] = ("logged_in" if code == 0 and "Logged in using ChatGPT" in stdout + stderr else
                                "logged_out" if code == 1 and "Not logged in" in stdout + stderr else "unknown")
        report["authExitCode"] = code
    elif name == "agy":
        report["helpAdvertises"] = {flag: flag in output for flag in ("acp", "--conversation", "--settings")}
    else:
        report["helpAdvertises"] = {flag: flag in output for flag in ("--session", "--continue", "--model")}
    return report


def preflight():
    binaries = {name: discover(name) for name in ("claude", "agy", "codex", "opencode")}
    with tempfile.TemporaryDirectory(prefix="prompt-cache-", dir=ROOT / "bridge") as temporary:
        work = Path(temporary)
        env = environment(work)
        reports = {name: survey(name, binary, work, env) for name, binary in binaries.items()}
    claude = reports["claude"]
    reason = ("cli_missing" if not claude["installed"] else
              "scoped_auth_unavailable" if claude.get("scopedAuth") != "logged_in" else
              "preflight_only")
    return {"schemaVersion": 1, "scope": "isolated_worktree_home", "modelRequests": 0,
            "clis": reports, "experiment": {"status": "not_measured", "reason": reason,
            "cache_creation_input_tokens": None, "cache_read_input_tokens": None}}


if __name__ == "__main__":
    print(json.dumps(preflight(), ensure_ascii=False, indent=2))
