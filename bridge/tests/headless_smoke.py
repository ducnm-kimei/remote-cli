"""One bounded, real haiku workflow in an isolated HOME under this worktree.

Run once after verify. Never copy credentials, print CLI output, or inspect the
user's native sessions. Only the process created here is subject to the deadline.
"""
import base64
from collections import Counter
import http.client
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import time
import uuid

from test_bridge import ROOT, rc


def smoke():
    binary = shutil.which("claude")
    if binary is None:
        return {"status": "not_installed"}
    with tempfile.TemporaryDirectory(prefix="headless-smoke-", dir=ROOT / "bridge") as temporary:
        work = Path(temporary)
        home = work / "home"
        config = home / ".claude"
        (config / "projects").mkdir(parents=True)
        environment = dict(os.environ, HOME=str(home), CLAUDE_CONFIG_DIR=str(config), TMPDIR=str(work),
                           XDG_CONFIG_HOME=str(home / ".config"), XDG_CACHE_HOME=str(home / ".cache"),
                           XDG_DATA_HOME=str(home / ".local/share"), CLAUDE_CODE_TMPDIR=str(work),
                           CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1")
        native = str(uuid.uuid4())
        command = [binary, "-p", "--session-id", native, "--model", "haiku", "--max-budget-usd", "0.05",
                   "--max-turns", "3", "--setting-sources", "", "--strict-mcp-config",
                   "--mcp-config", '{"mcpServers":{}}', "--tools", "Bash", "--allowedTools", "Bash(sleep 20)",
                   "--output-format", "stream-json", "--verbose", "Run the Bash command sleep 20, then reply OK."]
        bridge = rc.Bridge("fixture", state=work / "state", projects=config / "projects", home=home,
                           binary=False, agy_binary=False)
        server = rc.BridgeHTTPServer(0, bridge)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        report, observed = {"status": "unknown"}, []
        outcome, done = {}, threading.Event()
        def run():
            try:
                # subprocess enforces the hard deadline and reaps only this
                # deliberately launched smoke child; detection never sends signals.
                result = subprocess.run(command, cwd=work, env=environment, capture_output=True,
                                        text=True, timeout=60)
                outcome["exitCode"] = result.returncode
                for line in result.stdout.splitlines():
                    try:
                        row = json.loads(line)
                        if rc.auth_required(row, "claude"):
                            outcome["authRequired"] = True
                        if row.get("type") == "result":
                            outcome["result"] = row.get("subtype")
                    except (ValueError, AttributeError):
                        pass
            except subprocess.TimeoutExpired:
                outcome["timeout"] = True
            finally:
                done.set()
        worker = threading.Thread(target=run, daemon=True)
        worker.start()
        def sessions():
            client = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=10)
            try:
                client.request("GET", "/sessions?backend=claude&refresh=1", headers={
                    "Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode()})
                response = client.getresponse()
                rows = json.loads(response.read())
                return rows if response.status == 200 else []
            finally:
                client.close()
        try:
            while not done.wait(3.1):
                rows = sessions()
                observed.extend(row["state"] for row in rows if row.get("nativeId") == native)
                if any(row.get("liveKind") == "headless" for row in rows):
                    report["headlessObserved"] = True
            worker.join(timeout=2)
            report.update(outcome)
            # Permit both the manual-scan throttle and the handoff grace to expire.
            rows = sessions()
            deadline = time.monotonic() + 12
            while time.monotonic() < deadline and any(row["state"] == "running" for row in rows):
                time.sleep(3.1)
                rows = sessions()
            report["during"] = dict(Counter(observed))
            report["after"] = dict(Counter(row["state"] for row in rows))
            report["scope"] = "isolated_worktree_home"
            report["status"] = ("passed" if report.get("headlessObserved") and
                                outcome.get("result") == "success" and
                                report["after"].get("finished") == 1 else
                                "timeout" if outcome.get("timeout") else
                                "auth_required" if outcome.get("authRequired") else "not_completed_in_scoped_home")
            return report
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=3)
            bridge.close()


if __name__ == "__main__":
    print(json.dumps(smoke(), ensure_ascii=False))
