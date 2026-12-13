"""Task 169 controlled fixture; prints aggregate metrics, never host argv/data."""
import json
import argparse
from contextlib import ExitStack
import faulthandler
import os
import re
import signal
import time
from unittest import mock

from test_superseded import SupersededTest
from test_bridge import rc


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--sessions", type=int, default=20)
    parser.add_argument("--idle-seconds", type=int, default=0)
    options = parser.parse_args()
    count = options.sessions
    fixture = SupersededTest()
    with ExitStack() as isolation:
        # Keep all host process-environment/open-file discovery disabled,
        # including startup and the periodic scanner, for this controlled run.
        isolation.enter_context(mock.patch.object(rc, "process_environments", return_value={}))
        isolation.enter_context(mock.patch.object(rc.Bridge, "_process_signals", return_value={}))
        isolation.enter_context(mock.patch.object(rc.Bridge, "_refresh_process_workers"))
        fixture.setUp()
        isolation.callback(fixture.doCleanups)
        ids = [fixture.seed(directory=fixture.work / str(i))[0] for i in range(count)]
        calls = {"ps": 0, "lsof": 0}
        run = rc.subprocess.run

        def counted(argv, *args, **kwargs):
            if argv[0] in calls:
                calls[argv[0]] += 1
            return run(argv, *args, **kwargs)

        # Host CLI discovery is disabled: only the actual sanitized ps collector
        # is exercised, never another session's environment, cwd or open files.
        with mock.patch.object(rc.subprocess, "run", side_effect=counted), \
                mock.patch.object(rc, "process_environments", return_value={}), \
                mock.patch.object(fixture.bridge, "_process_signals", return_value={}):
            wall = time.monotonic()
            cpu = time.process_time()
            durations = []
            for sid in ids:
                started = time.monotonic()
                fixture.bridge.relation_closed("claude:" + sid)
                durations.append((time.monotonic() - started) * 1000)
            print(json.dumps({"fixture_sessions": len(ids), "seconds": round(time.monotonic() - wall, 3),
                              "cpu_seconds": round(time.process_time() - cpu, 3),
                              "relation_p95_ms": round(sorted(durations)[int(count * .95) - 1], 3), **calls}), flush=True)
            if options.idle_seconds:
                bridge = fixture.bridge
                channel = bridge.bus.subscribe()
                isolation.callback(bridge.bus.unsubscribe, channel)
                for sid in ids:
                    bridge.session_detail(sid)
                bridge.live_watcher.supersede_at = time.monotonic() - 61
                calls.update(ps=0, lsof=0)
                wall, cpu = time.monotonic(), time.process_time()
                first_minute = None
                with (fixture.work / "stacks.log").open("w+") as stacks:
                    faulthandler.register(signal.SIGUSR1, file=stacks, all_threads=True)
                    try:
                        for second in range(options.idle_seconds):
                            if second < 30:
                                os.kill(os.getpid(), signal.SIGUSR1)
                            time.sleep(1)
                            if second == 59:
                                first_minute = dict(calls)
                    finally:
                        faulthandler.unregister(signal.SIGUSR1)
                    stacks.seek(0)
                    dumps = stacks.read()
                elapsed = time.monotonic() - wall
                log = (fixture.work / "state/bridge.log").read_text()
                ticks = [float(value) for value in re.findall(r"bridge.live_watch duration_ms=([\d.]+)", log)]
                print(json.dumps({"controlled_idle_seconds": round(elapsed, 3),
                                  "process_cpu_percent": round(100 * (time.process_time() - cpu) / elapsed, 3),
                                  "listener": True, "watched_sessions": len(bridge.completion_watch),
                                  "first_60s_probe_calls": first_minute, "total_probe_calls": calls,
                                  "live_watch_samples": len(ticks),
                                  "live_watch_p95_ms": sorted(ticks)[int(len(ticks) * .95) - 1] if ticks else None,
                                  "live_watch_max_ms": max(ticks) if ticks else None,
                                  "usr1_dumps": min(30, options.idle_seconds),
                                  "probe_stack_lines": sum(" in process_snapshot" in line or " in process_open_files" in line
                                                           for line in dumps.splitlines())}), flush=True)


if __name__ == "__main__":
    main()
