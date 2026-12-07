"""Cleanup uses synthetic account trees only, never the real user's CLI data."""
import base64
import http.client
import json
import os
from pathlib import Path
import tempfile
import threading
import time
import unittest
import uuid
from unittest import mock

from test_bridge import ROOT, rc
from test_database import LockedConnection


class CleanupTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="cleanup-", dir=ROOT / "bridge")
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.config = self.home / ".claude"
        self.project = self.config / "projects" / "fixture"
        self.project.mkdir(parents=True)
        self.sid = str(uuid.uuid4())
        self.path = self.project / (self.sid + ".jsonl")
        self.path.write_text("\n".join(json.dumps(row) for row in [
            {"type": "user", "cwd": str(self.work), "message": {"content": text}}
            for text in ["<local-command-caveat>system", "<command-name>/clear", "<command-message>x",
                         "<command-args>x", "<local-command-stdout>x", "[Request interrupted by user]", "Actual request"]
        ] + [{"type": "assistant", "message": {"content": "Done", "stop_reason": "end_turn"}}]) + "\n")
        self.age(self.path)
        self.bridge = None
        self.server = None
        self.inspection = mock.patch.object(rc, "claude_open_files", return_value=set())
        self.inspection.start()
        self.processes = mock.patch.object(rc, "terminal_claude_ids", return_value=set())
        self.processes.start()
        self.open()

    def age(self, path):
        old = time.time() - 4 * 86400
        os.utime(path, (old, old))

    def open(self):
        self.bridge = rc.Bridge("fixture", state=self.work / "state", home=self.home,
                                alias_output="", binary=False, agy_binary=False)
        with self.bridge.lock:
            self.bridge.db = LockedConnection(self.bridge.db, self.bridge.lock)
            for files in self.bridge.file_accounts.values():
                files.db = self.bridge.db
        self.aid = self.bridge.default_account
        self.scoped = self.aid + ":" + self.sid

    def tearDown(self):
        if self.server:
            self.server.shutdown()
            self.server.server_close()
        if self.bridge:
            self.bridge.close()
        self.inspection.stop()
        self.processes.stop()
        self.temp.cleanup()

    def artifact(self, relative, size):
        path = self.config / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(b"x" * size)
        return path

    def job(self, status="completed"):
        job = self.config / "jobs" / "fixture-job"
        self.age(self.artifact("jobs/fixture-job/tmp/image.png", 1024 * 1024))
        (job / "state.json").write_text(json.dumps({"status": status, "sessionId": self.sid}))
        for path in [job / "state.json", job / "tmp", job]:
            self.age(path)
        return job

    def item(self, kind):
        return next(item for item in self.bridge.disk_page()["items"] if item["kind"] == kind)

    def delete(self, items, **extra):
        return self.bridge.delete_disk(dict(items=[item["id"] for item in items], confirm="delete-permanently", **extra))

    def test_titles_cache_version_and_fallback(self):
        files = self.bridge.files
        info = self.path.stat()
        value = {"origin": "terminal", "state": "finished", "title": "<command-name>/clear"}
        with self.bridge.lock:
            self.bridge.db.execute("INSERT OR REPLACE INTO claude_metadata VALUES (?,?,?,?,?)",
                                   (str(self.path), info.st_mtime_ns, info.st_size, str(self.work), json.dumps(value)))
            self.assertEqual(files.metadata(self.path, info)["title"], "Actual request")
        self.path.write_text(json.dumps({"type": "user", "cwd": str(self.work),
                                        "message": {"content": "<command-name>/clear"}}) + "\n")
        with self.bridge.lock:
            self.assertEqual(files.metadata(self.path, self.path.stat())["title"], "Claude Code · " + self.work.name)
        rows = [{"type": "user", "cwd": str(self.work), "message": {"content": "<local-command-caveat>" + "x" * 20000}},
                {"type": "user", "message": {"content": "First real request"}},
                {"type": "user", "message": {"content": "Later request"}}]
        self.path.write_text("\n".join(json.dumps(row) for row in rows) + "\n")
        with self.bridge.lock:
            self.assertEqual(files.metadata(self.path, self.path.stat())["title"], "First real request")

    def test_http_archive_persists_without_transcript_writes_and_busy_rejected(self):
        self.server = rc.BridgeHTTPServer(0, self.bridge)
        threading.Thread(target=self.server.serve_forever, daemon=True).start()
        def request(method, path, body=None):
            connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port)
            connection.request(method, path, body=json.dumps(body) if body else None,
                               headers={"Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode()})
            response = connection.getresponse()
            status, result = response.status, json.loads(response.read())
            connection.close()
            return status, result
        original = (self.path.read_bytes(), self.path.stat().st_mtime_ns)
        self.assertEqual(request("PATCH", "/sessions/" + self.scoped, {"archived": True})[0], 200)
        self.assertEqual(request("GET", "/sessions")[1], [])
        self.assertEqual(len(request("GET", "/sessions?archived=1")[1]), 1)
        self.server.shutdown()
        self.server.server_close()
        self.server = None
        self.bridge.close()
        self.open()
        self.assertTrue(self.bridge.sessions(archived=True)[0]["archived"])
        self.bridge.archive(self.scoped, {"archived": False})
        self.assertEqual((self.path.read_bytes(), self.path.stat().st_mtime_ns), original)
        with self.path.open("a") as stream:
            stream.write('{"type":"user","message":{"content":"Next unfinished turn"}}\n')
        os.utime(self.path, None)
        with self.assertRaises(rc.ApiError) as error:
            self.bridge.archive(self.scoped, {"archived": True})
        self.assertEqual(error.exception.code, "session_busy")

    def test_disk_bytes_jobs_deletion_preserves_transcript_and_other_account(self):
        self.artifact("projects/fixture/" + self.sid + "/subagents/child.jsonl", 101)
        self.artifact("projects/fixture/" + self.sid + "/tool-results/result.txt", 202)
        self.artifact("file-history/" + self.sid + "/snapshot", 303)
        self.artifact("session-env/" + self.sid + "/env", 404)
        self.artifact("todos/" + self.sid + ".json", 505)
        job = self.job()
        other = self.home / ".claude-other" / "jobs" / "fixture-job" / "tmp"
        other.mkdir(parents=True)
        (other / "untouched").write_bytes(b"other")
        page = self.bridge.disk_page()
        self.assertEqual(page["sessions"][0]["diskBytes"], self.path.stat().st_size + 1515 + 1024 * 1024)
        item = next(row for row in page["items"] if row["kind"] == "jobsTmp")
        original = self.path.read_bytes()
        result = self.delete([item])
        self.assertEqual(result["freedBytes"], 1024 * 1024)
        self.assertEqual(result["deletedCount"], 1)
        self.assertFalse((job / "tmp").exists())
        self.assertEqual(self.path.read_bytes(), original)
        self.assertTrue((other / "untouched").exists())

    def test_live_job_busy_open_file_and_client_protections(self):
        job = self.job("running")
        self.assertIsNotNone(self.item("jobsTmp")["protectedReason"])
        self.assertEqual(self.delete([self.item("jobsTmp")])["deletedCount"], 0)
        (job / "state.json").write_text(json.dumps({"status": "completed", "sessionId": self.sid}))
        self.assertEqual(self.delete([self.item("jobsTmp")])["deletedCount"], 0)
        self.age(job / "state.json")
        item = self.item("jobsTmp")
        with mock.patch.object(rc, "claude_open_files", return_value={str(self.path)}):
            self.assertEqual(self.delete([item])["deletedCount"], 0)
        self.assertEqual(self.delete([self.item("jobsTmp")], protectedSessionIds=[self.scoped])["deletedCount"], 0)
        item = self.item("jobsTmp")
        with self.path.open("a") as stream:
            stream.write('{"type":"user","message":{"content":"Next unfinished turn"}}\n')
        os.utime(self.path, None)
        self.assertEqual(self.delete([item])["deletedCount"], 0)

    def test_busy_session_cannot_delete_completed_job_artifacts(self):
        job = self.job()
        self.bridge.runtimes[self.scoped] = mock.Mock(status="busy")

        item = self.item("jobsTmp")
        self.assertIn("đang chạy", item["protectedReason"])
        result = self.delete([item])

        self.assertEqual(result["deletedCount"], 0)
        self.assertTrue((job / "tmp" / "image.png").exists())

    def test_official_live_session_blocks_archive_and_rechecks_deletion_even_when_idle(self):
        job = self.job()
        (job / "state.json").write_text(json.dumps({"state": "done", "sessionId": self.sid}))
        self.age(job / "state.json")
        self.bridge.archive(self.scoped, {"archived": True})
        registry = self.config / "sessions"
        registry.mkdir()
        started = rc.process_started(os.getpid())
        self.assertIsNotNone(started)
        for status in ("busy", "idle"):
            with self.subTest(status=status):
                preview = self.item("jobsTmp")
                (registry / (str(os.getpid()) + ".json")).write_text(json.dumps({
                    "sessionId": self.sid, "pid": os.getpid(), "procStart": started,
                    "status": status, "kind": "interactive", "cwd": str(self.work)}))
                with self.assertRaises(rc.ApiError) as error:
                    self.bridge.archive(self.scoped, {"archived": True})
                self.assertEqual(error.exception.code, "session_busy")
                self.assertIn("đang chạy", self.item("jobsTmp")["protectedReason"])
                result = self.delete([preview])
                self.assertEqual(result["deletedCount"], 0)
                self.assertEqual(result["results"][0]["error"]["code"], "session_protected")
                self.assertTrue((job / "tmp" / "image.png").exists())

    def test_symlinks_traversal_and_partial_batch(self):
        job = self.job()
        child = self.artifact("projects/fixture/" + self.sid + "/subagents/result", 42)
        with self.assertRaises(rc.ApiError):
            rc.safe_artifact(self.config, "../escape")
        link = self.config / "linked"
        link.symlink_to(self.home, target_is_directory=True)
        with self.assertRaises(rc.ApiError):
            rc.safe_artifact(self.config, "linked/file")
        items = [self.item("jobsTmp"), self.item("sessionChildren")]
        original_remove = rc.remove_artifact
        def remove(root, relative):
            if relative.startswith("jobs/"):
                raise RuntimeError("fixture failure")
            return original_remove(root, relative)
        with mock.patch.object(rc, "remove_artifact", side_effect=remove):
            result = self.delete(items)
        self.assertEqual(result["deletedCount"], 1)
        self.assertEqual(result["freedBytes"], 42)
        self.assertFalse(child.exists())
        self.assertTrue((job / "tmp").exists())
        self.assertNotIn(str(self.config), json.dumps(result))

    def test_transcript_requires_archive_and_explicit_selection(self):
        item = self.item("transcript")
        self.assertEqual(self.delete([item])["deletedCount"], 0)
        self.bridge.archive(self.scoped, {"archived": True})
        self.assertEqual(self.delete([self.item("transcript")])["deletedCount"], 1)
        self.assertFalse(self.path.exists())

    def test_antigravity_archive_is_metadata_only(self):
        session = self.bridge.create({"backend": "antigravity", "directory": str(self.work)})
        self.bridge.archive(session["id"], {"archived": True})
        self.assertEqual(self.bridge.sessions("antigravity"), [])
        self.assertEqual(self.bridge.sessions("antigravity", archived=True)[0]["id"], session["id"])
        self.bridge.archive(session["id"], {"archived": False})
        self.assertEqual(len(self.bridge.sessions("antigravity")), 1)

    def test_changed_tree_and_swapped_symlink_are_refused(self):
        job = self.job()
        item = self.item("jobsTmp")
        (job / "tmp" / "image.png").write_bytes(b"changed")
        self.assertEqual(self.delete([item])["deletedCount"], 0)
        self.age(job / "tmp" / "image.png")
        item = self.item("jobsTmp")
        saved = job / "saved"
        (job / "tmp").rename(saved)
        (job / "tmp").symlink_to(saved, target_is_directory=True)
        self.assertEqual(self.delete([item])["deletedCount"], 0)
        self.assertTrue((saved / "image.png").exists())

    def test_disk_pagination_10k_keeps_metadata_bounded(self):
        raw = json.dumps({"type": "user", "cwd": str(self.work), "message": {"content": "Fixture"}}) + "\n"
        raw += json.dumps({"type": "assistant", "message": {"content": "Done", "stop_reason": "end_turn"}}) + "\n"
        for index in range(10000):
            path = self.project / (str(uuid.UUID(int=index + 1)) + ".jsonl")
            path.write_text(raw)
            self.age(path)
        timings = []
        original_open = Path.open
        reads = []

        def record_open(path, *args, **kwargs):
            if path.suffix == ".jsonl":
                reads.append(path)
            return original_open(path, *args, **kwargs)

        for index in range(3):
            if index == 2:
                self.bridge.close()
                self.open()
            start = time.monotonic()
            reads.clear()
            with mock.patch.object(Path, "open", record_open):
                page = self.bridge.disk_page(limit=100)
            timings.append(time.monotonic() - start)
            self.assertEqual(len(reads), 100 if index == 0 else 0,
                             "Only a cold page may open its 100 transcripts")
            self.assertEqual(len(page["sessions"]), 100)
            self.assertIsNotNone(page["nextCursor"])
            with self.bridge.lock:
                self.assertEqual(self.bridge.db.execute("SELECT count(*) FROM claude_metadata").fetchone()[0], 100)
        self.assertLess(max(timings), 15)  # Hang guard; file/row bounds verify the cache.
        print("10k disk preview: cold=%.3fs warm=%.3fs restart=%.3fs" % tuple(timings))
