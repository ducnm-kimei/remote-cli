"""Keep tests away from the account data and session of whoever runs them.

A shell started by Claude Code or rc-bridge exports variables that point at the
real account directory and link state, identify the running session, and put
tracking wrappers for the real CLIs first on PATH. Tests that inherit them read
and can write real data. Importing this module removes them before any test
starts. RC_BRIDGE_* stays: those are the explicit opt-ins for real smoke tests.
"""
import os

PREFIXES = ("ANTHROPIC_", "CLAUDE", "CODEX_", "RC_")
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
