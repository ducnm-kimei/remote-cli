"""Project grouping resolves real git worktrees without changing session cwd."""
import base64
import http.client
import json
import os
from pathlib import Path
import subprocess
import tempfile
import threading
import unittest
from unittest import mock

from test_bridge import ROOT, rc


class ProjectRootsTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="project-roots-", dir=str(ROOT / "bridge"))
        self.addCleanup(self.temp.cleanup)
        self.work = Path(self.temp.name)
        self.home = self.work / "home"
        self.home.mkdir()
        environment = mock.patch.dict(os.environ, {"HOME": str(self.home)})
        environment.start()
        self.addCleanup(environment.stop)
        self.bridge = rc.Bridge("fixture", state=self.work / "state", home=self.home,
                                projects=self.home / ".claude/projects", binary=False, agy_binary=False)
        self.addCleanup(self.bridge.close)

    def git(self, *args):
        environment = {key: value for key, value in os.environ.items() if not key.startswith("GIT_")}
        environment.update(HOME=str(self.home), GIT_CONFIG_NOSYSTEM="1")
        return subprocess.run(["git", *map(str, args)], check=True, capture_output=True,
                              text=True, env=environment).stdout

    def repository(self):
        root = self.work / "source/shop"
        self.git("init", root)
        self.git("-C", root, "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid",
                 "commit", "--allow-empty", "-m", "fixture")
        return root

    def test_three_worktree_layouts_share_the_real_root_and_keep_session_directories(self):
        root = self.repository()
        worktrees = [root / ".worktrees/one", root / ".claude/worktrees/two", self.work / "outside/three"]
        for directory in worktrees:
            self.git("-C", root, "worktree", "add", "--detach", directory, "HEAD")
        subdirectories = [root / "src", worktrees[-1] / "src"]
        for directory in subdirectories:
            directory.mkdir()
        other = self.work / "other/shop"
        self.git("init", other)
        unknown = self.work / "unknown/three"
        sessions = [{"backend": backend, "directory": str(directory)}
                    for backend in ("opencode", "claude", "antigravity") for directory in worktrees]
        before = json.dumps(sessions)
        body = {"directories": [str(root), *map(str, worktrees + subdirectories), str(other), str(unknown)]}
        result = self.bridge.resolve_project_directories(body)
        groups = {row["worktree"]: set(row["sandboxes"]) for row in result}
        self.assertEqual(groups, {str(root): set(map(str, worktrees)), str(other): set()})
        self.assertEqual(json.dumps(sessions), before)
        with mock.patch.object(rc.subprocess, "run", side_effect=AssertionError("cached lookup")):
            self.assertEqual(self.bridge.resolve_project_directories(body), result)

    def test_authenticated_endpoint_validates_paths_and_never_guesses_missing_roots(self):
        server = rc.BridgeHTTPServer(0, self.bridge)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            def request(body, auth=True):
                connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=10)
                headers = {"Authorization": "Basic " + base64.b64encode(b"rc:fixture").decode()} if auth else {}
                connection.request("POST", "/projects/resolve", json.dumps(body), headers)
                response = connection.getresponse()
                value = json.loads(response.read())
                connection.close()
                return response.status, value
            self.assertEqual(request({"directories": []}, auth=False)[0], 401)
            for value in (None, "path", ["relative"], [str(self.work)] * 101, ["/bad\0path"]):
                self.assertEqual(request({"directories": value})[0], 400)
            self.assertEqual(request({"directories": [str(self.work / "missing")]}), (200, []))
            root = self.repository()
            self.assertEqual(request({"directories": [str(root)]}),
                             (200, [{"id": "project-root:" + str(root), "worktree": str(root), "sandboxes": []}]))
        finally:
            server.shutdown()
            server.server_close()
            thread.join(timeout=3)

    def test_deleted_external_worktree_keeps_mapping_after_restart(self):
        root = self.repository()
        directory = self.work / "outside/deleted"
        self.git("-C", root, "worktree", "add", "--detach", directory, "HEAD")
        body = {"directories": [str(directory)]}
        expected = self.bridge.resolve_project_directories(body)
        self.git("-C", root, "worktree", "remove", directory)
        self.bridge.close()
        self.bridge = rc.Bridge("fixture", state=self.work / "state", home=self.home,
                                projects=self.home / ".claude/projects", binary=False, agy_binary=False)
        self.addCleanup(self.bridge.close)
        self.assertEqual(self.bridge.resolve_project_directories(body), expected)
        self.assertEqual(expected[0]["worktree"], str(root))
