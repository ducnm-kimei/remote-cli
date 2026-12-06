"""Non-billable real agy PTY survey for task 046 (macOS arm64).

Run after verify: python3 bridge/tests/survey_login_url.py
Then: RC_LOGIN_URL_CAPTURE=../bridge/.agy-survey/login-url.json flutter test
      test/core/agents/cli_login_capture_test.dart (from app/).
Only dummy OAuth values are persisted; raw output/URLs stay in memory.
"""
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import pty
import re
import select
import signal
import struct
import subprocess
import sys
import tarfile
import tempfile
import termios
import time
from urllib.parse import parse_qs, urlsplit

from survey_login import WORK, ROOT, download, fetch


PROFILE = ('(version 1)(allow default)'
           '(deny file-read* (regex #"/Keychains/"))'
           '(deny process-exec (regex #"/security$"))'
           '(deny mach-lookup (global-name "com.apple.securityd"))')
ANSI = re.compile(r"\x1b\][^\x07]*(?:\x07|\x1b\\)|\x1b\[[0-?]*[ -/]*[@-~]")


def capture(home, width, command):
    environment = {
        "HOME": str(home), "TMPDIR": str(home), "PATH": "/usr/bin:/bin",
        "XDG_CONFIG_HOME": str(home / ".config"),
        "XDG_CACHE_HOME": str(home / ".cache"),
        "XDG_DATA_HOME": str(home / ".local/share"),
        "BROWSER": "false", "TERM": "xterm-256color", "NO_COLOR": "1",
        "SSH_CONNECTION": "127.0.0.1 1 127.0.0.1 22",
        "DISABLE_AUTOUPDATER": "1", "AGY_DISABLE_AUTO_UPDATE": "1",
    }
    master, slave = pty.openpty()
    fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", 40, width, 0, 0))
    attributes = termios.tcgetattr(slave)
    attributes[3] &= ~termios.ECHO
    termios.tcsetattr(slave, termios.TCSANOW, attributes)
    process = None
    output = ""
    plain = ""
    selections = 0
    try:
        process = subprocess.Popen(
            ["sandbox-exec", "-p", PROFILE] + command,
            stdin=slave, stdout=slave, stderr=slave, cwd=home,
            env=environment, start_new_session=True)
        os.close(slave)
        slave = None
        deadline = time.monotonic() + 35
        while time.monotonic() < deadline and len(output) < 262144:
            if not select.select([master], [], [], 0.1)[0]:
                if process.poll() is not None:
                    break
                continue
            try:
                chunk = os.read(master, 8192)
            except OSError:
                break
            output += chunk.decode("utf-8", errors="replace")
            for query, response in (("\x1b[6n", "\x1b[1;1R"),
                                    ("\x1b[c", "\x1b[?1;2c"),
                                    ("\x1b]11;?\x07", "\x1b]11;rgb:0000/0000/0000\x07")):
                if query in output:
                    os.write(master, response.encode())
                    output = output.replace(query, "")
            plain = ANSI.sub("", output).replace("\r\n", "\n").replace("\r", "\n")
            if (selections < 3 and "https://" not in plain and
                    re.search(r"select|choose", plain, re.I) and
                    re.search(r"enter", plain, re.I)):
                # Match the app's Enter control for fresh-HOME selectors. No
                # authorization code, credential or model prompt is submitted.
                os.write(master, b"\r")
                selections += 1
                output = ""
                continue
            rows = plain.split("\n")
            for index, row in enumerate(rows):
                start = row.find("https://accounts.google.com/")
                if start < 0:
                    continue
                parts = [row[start:].strip()]
                for following in rows[index + 1:]:
                    fragment = following.strip()
                    if not fragment or not re.fullmatch(r"[A-Za-z0-9\-._~:/?#\[\]@!$&'()*+,;=%]+", fragment):
                        break
                    parts.append(fragment)
                # A terminated final row must be shorter than the wrap width.
                # The interactive TUI need not use the ACP wording for its prompt.
                wrap_width = width if len(parts) == 1 else max(map(len, parts[:-1]))
                if len(parts[-1]) < wrap_width - 3 and len(rows) > index + len(parts):
                    url = "".join(parts)
                    values = parse_qs(urlsplit(url).query)
                    if all(values.get(name) for name in ("client_id", "response_type", "redirect_uri")):
                        if values["response_type"] != ["code"]:
                            raise RuntimeError("Unexpected OAuth response type")
                        return parts
        raise RuntimeError("No complete OAuth URL captured (raw output withheld): " +
                           json.dumps({"exit": process.poll(), "characters": len(output),
                                       "oauth_host": "https://accounts.google.com/" in plain,
                                       "paste": "paste" in plain.lower(),
                                       "enter": "enter" in plain.lower(),
                                       "trust": "trust" in plain.lower(),
                                       "sign_in": "sign in" in plain.lower(),
                                       "select": "select" in plain.lower()}))
    finally:
        os.close(master)
        if slave is not None:
            os.close(slave)
        if process is not None:
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                process.wait(timeout=2)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait(timeout=2)


def sanitize(parts):
    url = "".join(parts)
    # Preserve the original wrap positions/lengths. Every variable value becomes
    # dummy data; only fixed OAuth protocol fields and redirect syntax survive.
    safe = re.sub(
        r"([?&])([^=&]+)=([^&]*)",
        lambda match: match.group(0) if match.group(2) in
        ("response_type", "redirect_uri", "scope", "code_challenge_method", "access_type")
        else match.group(1) + match.group(2) + "=" + "x" * len(match.group(3)), url)
    result, offset = [], 0
    for part in parts:
        result.append(safe[offset:offset + len(part)])
        offset += len(part)
    return result


def main():
    WORK.mkdir(exist_ok=True)
    manifest = json.loads(fetch(
        "https://antigravity-cli-auto-updater-974169037036.us-central1.run.app/manifests/darwin_arm64.json"))
    archive = WORK / "agy.tar.gz"
    download(manifest["url"], archive, manifest["sha512"], "sha512")
    binary = WORK / "agy"
    with tarfile.open(archive) as bundle:
        with bundle.extractfile("antigravity") as source:
            binary.write_bytes(source.read())
    binary.chmod(0o700)
    if "--download-only" in sys.argv:
        print("agy " + manifest["version"] + " downloaded and SHA-512 verified inside worktree")
        return
    spec = importlib.util.spec_from_file_location("login_url_bridge", ROOT / "bridge/rc_bridge.py")
    rc = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(rc)
    captures = []
    for width in (120, 1000):
        with tempfile.TemporaryDirectory(prefix="url-home-", dir=WORK) as temporary:
            home = Path(temporary)
            command = rc.BackendCredentials(home / "credentials").command(
                "antigravity", str(binary), login=True)
            parts = capture(home, width, command)
            captures.append({"width": width, "parts": sanitize(parts)})
            print("agy " + manifest["version"] + " PTY " + str(width) +
                  ": URL rows=" + str([len(part) for part in parts]) +
                  ", response_type=code, client_id/redirect_uri present; no login completed", flush=True)
    (WORK / "login-url.json").write_text(json.dumps(captures), encoding="utf-8")
    print("Sanitized captures: bridge/.agy-survey/login-url.json (dummy query values only)")


if __name__ == "__main__":
    main()
