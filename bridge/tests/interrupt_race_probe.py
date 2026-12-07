"""Reproduce ACP close overtaking a descheduled permission writer, without sleeps.

Run explicitly: python3 bridge/tests/interrupt_race_probe.py
Uses only fake agy and synthetic files under this worktree. This is evidence for
a separate product task; the normal cancellation test still requires the reply.
"""
import json
import sys
import threading
from unittest import mock

import test_antigravity
from test_bridge import wait_for


def probe():
    fixture = test_antigravity.AntigravityTest()
    fixture.setUp()
    reply_waiting, closed = threading.Event(), threading.Event()
    try:
        sid = fixture.create()
        fixture.prompt(sid, "permission")
        wait_for(fixture.bridge.permissions, description="ACP permission before interrupt race probe")
        runtime = fixture.bridge.runtimes[sid]
        write, close = runtime.client.write, runtime.client.close

        def delayed_write(row):
            if row.get("id") == "agy-permission-1" and "result" in row:
                reply_waiting.set()
                if not closed.wait(20):
                    raise AssertionError("Transport was not closed during probe")
            return write(row)

        def close_before_writer_resumes():
            if not reply_waiting.wait(20):
                raise AssertionError("Permission reply writer did not reach its scheduling gate")
            try:
                close()
            finally:
                closed.set()

        with mock.patch.object(runtime.client, "write", side_effect=delayed_write), mock.patch.object(
                runtime.client, "close", side_effect=close_before_writer_resumes):
            status, _ = fixture.request("POST", "/sessions/" + sid + "/interrupt")
        result = {"httpStatus": status, "replyReachedSchedulingGate": reply_waiting.is_set(),
                  "transportClosedBeforeWriterResumed": closed.is_set(),
                  "processExited": runtime.process.poll() is not None,
                  "workerExited": not runtime.worker.is_alive(),
                  "cancelReceived": (fixture.work / "agy-cancelled").is_file(),
                  "permissionReplyRecorded": (fixture.work / "agy-permission-decisions.jsonl").is_file()}
        return result
    finally:
        closed.set()
        fixture.tearDown()


def auth_probe():
    """Show /info caching an in-flight auth None after the probe succeeds."""
    fixture = test_antigravity.AntigravityTest()
    fixture.setUp()
    entered, release = threading.Event(), threading.Event()
    worker = None
    try:
        fixture.request("GET", "/info")  # Warm capabilities before controlling only auth.

        def status(*args, **kwargs):
            entered.set()
            if not release.wait(20):
                raise AssertionError("Auth probe was not released")
            return True

        with mock.patch.object(test_antigravity.rc, "agy_login_status", side_effect=status):
            fixture.bridge.info_cache = None
            fixture.bridge.agy.auth_at = None
            worker = threading.Thread(target=fixture.bridge.agy.login_status)
            worker.start()
            if not entered.wait(20):
                raise AssertionError("Auth probe did not reach its scheduling gate")
            code, pending = fixture.request("GET", "/info")
            release.set()
            worker.join(20)
            wait_for(lambda: fixture.bridge.agy.logged_in is True, description="auth probe to publish True")
            _, cached = fixture.request("GET", "/info")
        return {"httpStatus": code,
                "inFlightInfoHasLoggedIn": "loggedIn" in pending["backends"][1],
                "completedAdapterLoggedIn": fixture.bridge.agy.logged_in,
                "cachedInfoHasLoggedIn": "loggedIn" in cached["backends"][1],
                "workerExited": not worker.is_alive()}
    finally:
        release.set()
        if worker:
            worker.join(20)
        fixture.tearDown()


if __name__ == "__main__":
    print(json.dumps(auth_probe() if "--auth" in sys.argv[1:] else probe(), sort_keys=True))
