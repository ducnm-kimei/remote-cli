"""Claude registry timestamps across timezones; all files stay in the worktree."""
from contextlib import contextmanager
import datetime
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import unittest
import uuid
from unittest import mock

from test_bridge import ROOT, rc


TIMEZONES = {"Asia/Saigon": "+0700", "America/Los_Angeles": "-0800",
             "UTC": "+0000", "Asia/Kolkata": "+0530"}
STARTED = int(datetime.datetime(2026, 12, 6, 1, 14, 22, tzinfo=datetime.timezone.utc).timestamp())
CLAUDE_START = "Sun Dec  6 01:14:22 2026"


@contextmanager
def timezone(name):
    try:
        with mock.patch.dict(os.environ, {"TZ": name}):
            time.tzset()
            yield
    finally:
        time.tzset()


def lstart(epoch, utc=False):
    return time.strftime("%a %b %e %H:%M:%S %Y", time.gmtime(epoch) if utc else time.localtime(epoch))


@unittest.skipUnless(hasattr(time, "tzset"), "Requires POSIX timezone support")
class ProcStartTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="proc-start-", dir=ROOT / "bridge")
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.config = self.work / "config"
        (self.config / "sessions").mkdir(parents=True)
        self.signals = rc.ClaudeSignals(self.config)
        self.sid = str(uuid.uuid4())

    def registry(self, started, pid=31415, sid=None):
        path = self.config / "sessions" / (str(pid) + ".json")
        path.write_text(json.dumps({"sessionId": sid or self.sid, "pid": pid,
                                    "procStart": started, "status": "busy", "cwd": str(self.work)}))
        return path

    @contextmanager
    def process(self, started=STARTED):
        result = subprocess.CompletedProcess([], 0, lstart(started) + "\n", "")
        with mock.patch.object(rc.os, "kill") as alive, mock.patch.object(
                rc.subprocess, "run", return_value=result) as ps:
            yield
            alive.assert_called_with(31415, 0)
            self.assertEqual(ps.call_args.args[0], ["ps", "-o", "lstart=", "-p", "31415"])
            self.assertEqual(ps.call_args.kwargs["env"]["LC_ALL"], "C")

    def assert_live(self):
        available, live, _ = self.signals.snapshot()
        self.assertTrue(available)
        self.assertEqual(set(live), {self.sid})
        self.assertEqual((live[self.sid]["state"], live[self.sid]["liveOnTerminal"]), ("running", True))
        self.assertEqual(self.signals.proc_start_mismatches, 0)

    def test_utc_and_legacy_local_start_match_in_all_timezones(self):
        for name, offset in TIMEZONES.items():
            with self.subTest(tz=name), timezone(name), self.process():
                self.assertEqual(time.strftime("%z", time.localtime(STARTED)), offset)
                for value in (CLAUDE_START, lstart(STARTED)):
                    with self.subTest(proc_start=value):
                        self.registry(value)
                        self.assert_live()

    def test_tolerance_and_reused_pid_in_all_timezones(self):
        for name in TIMEZONES:
            with self.subTest(tz=name), timezone(name), self.process():
                for utc in (True, False):
                    for delta in (-3600, -60, -3, -2, 0, 2, 3, 60, 3600):
                        with self.subTest(utc=utc, delta=delta):
                            self.registry(lstart(STARTED + delta, utc=utc))
                            if abs(delta) <= 2:
                                self.assert_live()
                            else:
                                self.assertEqual(self.signals.snapshot()[1], {})
                                self.assertEqual(self.signals.live_sessions, {})
                                self.assertEqual(self.signals.proc_start_mismatches, 1)
                                # Repeated refreshes must not inflate the count.
                                self.signals.snapshot()
                                self.assertEqual(self.signals.proc_start_mismatches, 1)

    def test_epoch_seconds_milliseconds_and_iso_offsets_keep_their_meaning(self):
        values = (STARTED, STARTED + .75, str(STARTED), str(STARTED) + ".75",
                  STARTED * 1000, str(STARTED * 1000),
                  "2026-12-06T01:14:22Z", "2026-12-06T08:14:22+07:00",
                  "2026-12-05T17:14:22-08:00", "2026-12-06T06:44:22+05:30")
        for name in TIMEZONES:
            with self.subTest(tz=name), timezone(name), self.process():
                for value in values:
                    with self.subTest(proc_start=value):
                        self.assertEqual(rc.start_second(value), STARTED)
                        self.registry(value)
                        self.assert_live()
                for value in (STARTED - 60, (STARTED - 60) * 1000, "2026-12-06T01:13:22Z"):
                    with self.subTest(reused=value):
                        self.registry(value)
                        self.assertEqual(self.signals.snapshot()[1], {})

    def test_dst_boundary_strings_normalize_without_losing_the_utc_match(self):
        # Include the nonexistent/ambiguous LA local hours, plus both sides of
        # its DST changes. These Claude strings still describe UTC instants.
        values = (("Sun Mar  8 02:30:00 2026", "2026-03-08T02:30:00+00:00"),
                  ("Sun Mar  8 09:59:59 2026", "2026-03-08T09:59:59+00:00"),
                  ("Sun Mar  8 10:00:00 2026", "2026-03-08T10:00:00+00:00"),
                  ("Sun Nov  1 01:30:00 2026", "2026-11-01T01:30:00+00:00"),
                  ("Sun Nov  1 07:59:59 2026", "2026-11-01T07:59:59+00:00"),
                  ("Sun Nov  1 10:00:00 2026", "2026-11-01T10:00:00+00:00"))
        for name in TIMEZONES:
            with self.subTest(tz=name), timezone(name):
                for text, iso in values:
                    started = int(datetime.datetime.fromisoformat(iso).timestamp())
                    with self.subTest(proc_start=text), self.process(started):
                        self.assertEqual(rc.start_second(text), started)
                        self.registry(text)
                        self.assert_live()

    def test_local_conversion_failure_still_allows_utc_match(self):
        for name in TIMEZONES:
            with self.subTest(tz=name), timezone(name):
                self.registry(CLAUDE_START)
                for failure in (ValueError, OverflowError, OSError):
                    with self.subTest(failure=failure), mock.patch.object(
                            rc, "process_started", return_value=STARTED), mock.patch.object(
                            rc.time, "mktime", side_effect=failure):
                        self.assert_live()

    def test_mismatch_count_excludes_dead_invalid_and_bridge_owned_pids(self):
        self.registry(CLAUDE_START)
        with mock.patch.object(rc, "process_started", return_value=STARTED + 60):
            self.signals.snapshot()
            self.assertEqual(self.signals.proc_start_mismatches, 1)
        with mock.patch.object(rc, "process_started", return_value=None):
            self.signals.snapshot()
            self.assertEqual(self.signals.proc_start_mismatches, 0)
        with mock.patch.object(rc, "process_started") as probe:
            self.signals.snapshot(excluded={31415})
            self.assertEqual(self.signals.proc_start_mismatches, 0)
            self.registry(CLAUDE_START, sid="invalid")
            self.signals.snapshot()
            self.assertEqual(self.signals.proc_start_mismatches, 0)
            probe.assert_not_called()
        # A bad procStart for a live PID is also diagnosable without logging it.
        self.registry("invalid")
        with mock.patch.object(rc, "process_started", return_value=STARTED):
            self.signals.snapshot()
            self.assertEqual(self.signals.proc_start_mismatches, 1)
        (self.config / "sessions/31415.json").unlink()
        (self.config / "sessions").rmdir()
        self.assertFalse(self.signals.snapshot()[0])
        self.assertEqual(self.signals.proc_start_mismatches, 0)

    def test_mismatch_count_does_not_include_a_session_with_another_live_pid(self):
        self.registry(CLAUDE_START)
        self.registry(STARTED, pid=31416)
        with mock.patch.object(rc, "process_started", side_effect=lambda pid: STARTED + 60 if pid == 31415 else STARTED):
            self.assert_live()

    def test_real_pid_with_claude_utc_start_in_all_timezones(self):
        before = time.time()
        child = subprocess.Popen([sys.executable, "-c", "import sys; sys.stdin.read()"],
                                 cwd=self.work, stdin=subprocess.PIPE)
        after = time.time()
        try:
            for name in TIMEZONES:
                with self.subTest(tz=name), timezone(name):
                    started = rc.process_started(child.pid)
                    self.assertIsNotNone(started)
                    self.assertGreaterEqual(started, int(before) - 1)
                    self.assertLessEqual(started, after)
                    self.registry(lstart(started, utc=True), pid=child.pid)
                    self.assert_live()
                    self.registry(lstart(started - 60, utc=True), pid=child.pid)
                    self.assertEqual(self.signals.snapshot()[1], {})
                    self.assertEqual(self.signals.proc_start_mismatches, 1)
            child.stdin.close()
            child.wait(timeout=20)
            self.assertEqual(self.signals.snapshot()[1], {})
            self.assertEqual(self.signals.proc_start_mismatches, 0)
        finally:
            if not child.stdin.closed:
                child.stdin.close()
            if child.poll() is None:
                child.kill()
                child.wait(timeout=20)


if __name__ == "__main__":
    unittest.main()
