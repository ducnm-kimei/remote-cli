"""Bounded, sequential lifecycle diagnostics with persistent per-case evidence.

This is not a verification runner: select a suspect module range or explicit
case names. SQL auditing observes unsafe calls without masking native failures.
"""
import argparse
import collections
from contextlib import ExitStack, contextmanager
import faulthandler
import os
from pathlib import Path
import select
import sys
import tempfile
import threading
import time
import traceback
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest.mock import patch

import test_bridge as helpers

ROOT = helpers.ROOT


@contextmanager
def isolated_upstream():
    """Keep native automation running against a synthetic SSE server/HOME."""
    stopped = threading.Event()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            event = self.path == "/global/event"
            body = b'data: {"payload":{"type":"server.connected"}}\n\n' if event else b'[]'
            self.send_response(200)
            if not event:
                self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            try:
                self.wfile.write(body)
                self.wfile.flush()
                while event and not stopped.is_set():
                    ready, _, _ = select.select([self.connection], [], [], 0.1)
                    if ready and not self.connection.recv(1):
                        break
            except OSError:
                pass

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.daemon_threads = True
    serving = threading.Thread(target=lambda: server.serve_forever(poll_interval=0.05), daemon=True)
    serving.start()
    try:
        with tempfile.TemporaryDirectory(dir=ROOT / "bridge/diagnostics") as directory:
            with patch.dict(os.environ, {"HOME": directory, "XDG_DATA_HOME": directory, "TMPDIR": directory,
                                        "RC_OPENCODE_URL": "http://127.0.0.1:" + str(server.server_port)}), \
                    patch.object(tempfile, "tempdir", directory):
                yield
    finally:
        stopped.set()
        server.shutdown()
        server.server_close()
        serving.join(2)


def flatten(suite):
    for item in suite:
        if isinstance(item, unittest.TestSuite):
            yield from flatten(item)
        else:
            yield item


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("names", nargs="*")
    parser.add_argument("--catalog", action="store_true")
    parser.add_argument("--from-module")
    parser.add_argument("--count", type=int, default=120)
    parser.add_argument("--seconds", type=int, default=240)
    parser.add_argument("--log", default="bridge/diagnostics/lifecycle.log")
    parser.add_argument("--audit-sql", action="store_true")
    parser.add_argument("--isolate", action="store_true")
    parser.add_argument("--repeat", type=int, default=1)
    args = parser.parse_args()
    path = (ROOT / args.log).resolve()
    if ROOT not in path.parents:
        parser.error("Log must stay in the worktree")
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", buffering=1) as log:
        lock = threading.Lock()

        def write(message):
            with lock:
                log.write("%.6f %s\n" % (time.monotonic(), message))
                log.flush()

        if args.names:
            suite = unittest.defaultTestLoader.loadTestsFromNames(args.names)
        else:
            suite = unittest.defaultTestLoader.discover(str(ROOT / "bridge/tests"))
        cases = list(flatten(suite))
        if args.catalog:
            modules = collections.OrderedDict()
            for index, case in enumerate(cases, 1):
                write("CATALOG %04d %s" % (index, case.id()))
                modules.setdefault(case.id().split(".")[0], []).append(index)
            for module, indices in modules.items():
                print("%04d-%04d %3d %s" % (min(indices), max(indices), len(indices), module))
            print("Catalog: %d cases; %s" % (len(cases), path.relative_to(ROOT)))
            return 0
        if args.from_module:
            start = next(index for index, case in enumerate(cases)
                         if case.id().startswith(args.from_module + "."))
            cases = cases[start:start + args.count]
        elif not args.names:
            parser.error("Choose --from-module or explicit test names; no blind full suite")
        if args.repeat < 1 or len(cases) * args.repeat > args.count:
            parser.error("Selected cases exceed --count")
        if args.repeat > 1:
            # TestSuite consumes instances; reload names for each sequential
            # round while retaining all module/process state between rounds.
            names = [case.id() for case in cases]
            cases = [case for _ in range(args.repeat) for name in names
                     for case in flatten(unittest.defaultTestLoader.loadTestsFromName(name))]
        write("RUN cases=%d bound=%ds python=%s" % (len(cases), args.seconds, sys.version))
        faulthandler.enable(file=log, all_threads=True)
        faulthandler.dump_traceback_later(args.seconds, file=log, exit=True)

        class Result(unittest.TextTestResult):
            def startTest(self, test):
                # Keep the fatal stack destination alive even if an earlier
                # fixture changed faulthandler's process-global output stream.
                faulthandler.enable(file=log, all_threads=True)
                write("START %s threads=%s" % (test.id(), [(t.name, t.ident) for t in threading.enumerate()]))
                super().startTest(test)

            def stopTest(self, test):
                write("STOP %s threads=%s" % (test.id(), [(t.name, t.ident) for t in threading.enumerate()]))
                super().stopTest(test)

            def addError(self, test, error):
                write("ERROR %s\n%s" % (test.id(), "".join(traceback.format_exception(*error))))
                super().addError(test, error)

            def addFailure(self, test, error):
                write("FAIL %s\n%s" % (test.id(), "".join(traceback.format_exception(*error))))
                super().addFailure(test, error)

        connection = helpers.rc.BridgeConnection
        execute, close = connection.execute, connection.close

        def check_sql(db, operation):
            owner = getattr(getattr(db, "note", None), "__self__", None)
            if not isinstance(owner, helpers.rc.Bridge):
                owner = None  # A test may replace note with list.append.
            owned = owner.lock._is_owned() if owner is not None else None
            closing = owner.closed.is_set() if owner is not None else None
            if getattr(db, "diagnostic_closed", False) or owned is False or closing:
                write("SQL-UNSAFE db=%s thread=%s owned=%s closed=%s closing=%s operation=%s\n%s" % (
                    id(db), threading.current_thread().name, owned, getattr(db, "diagnostic_closed", False),
                    closing, operation, "".join(traceback.format_stack(limit=12))))

        def audit_execute(db, statement, *values):
            check_sql(db, statement.split(" ", 1)[0])
            return execute(db, statement, *values)

        def audit_operation(name, original):
            def operation(db, *values):
                check_sql(db, name)
                return original(db, *values)
            return operation

        def audit_close(db):
            write("DB-CLOSE db=%s thread=%s\n%s" % (id(db), threading.current_thread().name,
                                                     "".join(traceback.format_stack(limit=8))))
            result = close(db)
            db.diagnostic_closed = True
            return result

        try:
            with ExitStack() as stack:
                if args.isolate:
                    stack.enter_context(isolated_upstream())
                stack.enter_context(patch.object(connection, "execute", audit_execute if args.audit_sql else execute))
                stack.enter_context(patch.object(connection, "close", audit_close if args.audit_sql else close))
                if args.audit_sql:
                    for name in ("commit", "rollback", "executemany", "executescript"):
                        stack.enter_context(patch.object(connection, name, audit_operation(name, getattr(connection, name))))
                result = unittest.TextTestRunner(stream=log, verbosity=2, resultclass=Result).run(
                    unittest.TestSuite(cases))
            code = 0 if result.wasSuccessful() else 1
            write("EXIT %d tests=%d errors=%d failures=%d skipped=%d" % (
                code, result.testsRun, len(result.errors), len(result.failures), len(result.skipped)))
            print("exit=%d tests=%d errors=%d failures=%d skipped=%d log=%s" % (
                code, result.testsRun, len(result.errors), len(result.failures), len(result.skipped), path.relative_to(ROOT)))
            return code
        finally:
            faulthandler.cancel_dump_traceback_later()
            faulthandler.enable()


if __name__ == "__main__":
    sys.exit(main())
