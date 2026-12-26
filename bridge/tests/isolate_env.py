"""Keep tests away from the account data and session of whoever runs them.

A shell started by Claude Code or rc-bridge exports variables that point at the
real account directory and link state, identify the running session, and put
tracking wrappers for the real CLIs first on PATH. Tests that inherit them read
and can write real data. Importing this module removes them before any test
starts. RC_BRIDGE_* stays: those are the explicit opt-ins for real smoke tests.
"""
import os
from pathlib import Path
import sys
import tempfile

PREFIXES = ("ANTHROPIC_", "ANTIGRAVITY_", "CLAUDE", "CODEX_", "RC_", "RCC_", "OPENCODE_", "OPENAI_",
            "GEMINI_", "GOOGLE_", "CLOUDSDK_", "AGY_", "XDG_", "DBUS_",
            "BASH_ENV", "ENV", "ZDOTDIR", "SSH_AUTH_SOCK", "SSH_AGENT_PID")
KEEP = "RC_BRIDGE_"


def isolate(environment):
    for name in list(environment):
        if name.startswith(PREFIXES) and not name.startswith(KEEP):
            del environment[name]
    if "PATH" in environment:
        environment["PATH"] = os.pathsep.join(
            part for part in environment["PATH"].split(os.pathsep)
            if os.path.basename(part.rstrip(os.sep)) != "link-bin"
        )


isolate(os.environ)

# Even fixtures that omit an explicit home must never discover the runner's
# accounts, login shell configuration, CLI installations or local HTTP daemon.
# Keep temporary files (including child-process fixtures) inside this worktree.
ROOT = Path(__file__).resolve().parents[2]
_sandbox = tempfile.TemporaryDirectory(prefix="test-env-", dir=ROOT / "bridge")
HOME = Path(_sandbox.name)
tempfile.tempdir = str(ROOT / "bridge")
(HOME / "bin").mkdir()
(HOME / "bin/python3").symlink_to(sys.executable)
# /bin/sh -lc sources /etc/profile on macOS and silently re-adds the real
# CLI directories. Preserve shell execution, but never load login profiles.
_shell = HOME / "bin/sh"
_shell.write_text(
    "#!/bin/sh\n"
    "case \"$1\" in\n"
    "  -lc) shift; set -- -c \"$@\" ;;\n"
    "  -lic) shift; set -- -ic \"$@\" ;;\n"
    "esac\n"
    "exec /bin/sh \"$@\"\n"
)
_shell.chmod(0o700)
os.environ.update(
    HOME=str(HOME),
    TMPDIR=str(ROOT / "bridge"),
    XDG_DATA_HOME=str(HOME / ".local/share"),
    XDG_CONFIG_HOME=str(HOME / ".config"),
    XDG_STATE_HOME=str(HOME / ".local/state"),
    XDG_CACHE_HOME=str(HOME / ".cache"),
    PATH=os.pathsep.join((str(HOME / "bin"), "/usr/bin", "/bin", "/usr/sbin", "/sbin")),
    SHELL=str(_shell),
    DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent",
    RC_OPENCODE_URL="http://127.0.0.1:0",
)
