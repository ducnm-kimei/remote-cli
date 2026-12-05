"""Isolated real bridge for the Dart smoke; credentials arrive only on stdin."""
import importlib.util
import json
from pathlib import Path
import sys
import tempfile
import threading

ROOT = Path(__file__).resolve().parents[2]
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("rc_smoke", str(ROOT / "bridge/rc_bridge.py"))
rc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(rc)


def main():
    password = sys.stdin.readline().strip()
    with tempfile.TemporaryDirectory(prefix="s-", dir=str(ROOT / "app/tool")) as directory:
        work = Path(directory)
        bridge = rc.Bridge(password, state=work / "s", projects=work / "p")
        server = rc.BridgeHTTPServer(0, bridge)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            info = bridge.info()["backends"][0]
            if info.get("installed") and info.get("loggedIn"):
                binary = bridge.binary
                wrapper = work / "claude"
                # Force Read approval without bypassing permissions. Both turns
                # use a fresh session and leave no persistent Claude transcript.
                settings = json.dumps({"permissions": {"ask": ["Read"]}})
                extra = ["--no-session-persistence", "--setting-sources", "", "--settings", settings,
                         "--system-prompt", "Follow the user precisely. For a read request use Read, then reply with the file contents. Otherwise reply exactly pong."]
                wrapper.write_text("#!/usr/bin/env python3\nimport os,sys\nos.execv(" + repr(binary)
                                   + ", [" + repr(binary) + "] + sys.argv[1:] + " + repr(extra) + ")\n")
                wrapper.chmod(0o700)
                bridge.binary = str(wrapper)
                (work / "sample.txt").write_text("fixture-pong\n")
            print(json.dumps({"port": server.server_port, "directory": str(work),
                              "installed": info.get("installed", False), "loggedIn": info.get("loggedIn", False),
                              "version": info.get("version", "unknown")}), flush=True)
            sys.stdin.readline()
        finally:
            bridge.close()
            server.shutdown()
            server.server_close()
            thread.join(timeout=3)


if __name__ == "__main__":
    main()
