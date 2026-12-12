"""Task 162 Codex compatibility fallback and guarded bridge updates."""
import hashlib
import io
import threading
from types import SimpleNamespace
import unittest
from unittest import mock

import test_bridge as shared
import test_codex_sessions as codex_sessions

rc = shared.rc


class CodexCompatibilityRecoveryTest(unittest.TestCase):
    request = shared.BridgeTest.request

    def setUp(self):
        codex_sessions.CodexSessionsTest.setUp(self)
        self.binary = self.work / "codex"
        self.known = self.binary.read_text()
        self.unknown = self.known.replace('"0.161.0"', '"0.177.3"', 1)
        self.binary.write_text(self.unknown)
        self.digest = hashlib.sha256(b'{"fixture":"codex-v2-0.177.3"}\n').hexdigest()
        self.recovery_body = {"schemaSha256": self.digest}
        self.codex = self.bridge.codex

    def tearDown(self):
        codex_sessions.CodexSessionsTest.tearDown(self)

    def discover(self):
        profile = None

        def ready():
            nonlocal profile
            payload = self.request("GET", "/info?auth=false&includeCodex=1")[1]
            profile = next(row for row in payload["backends"] if row["id"] == "codex")
            return "compatibilityReason" in profile

        shared.wait_for(ready, timeout=5, description="Codex schema diagnosis")
        return profile

    def stage(self, path, _asset):
        staged = path / "package"
        binary = staged / "bin/codex"
        binary.parent.mkdir(parents=True)
        binary.write_text(self.known)
        binary.chmod(0o700)
        return staged

    def wait_for_status(self, status):
        shared.wait_for(lambda: self.codex.recovery_status == status, timeout=5,
                        description="Codex recovery " + status)

    def test_unknown_schema_queues_one_install_and_verified_fallback_is_reused(self):
        initial = self.discover()
        self.assertEqual(initial["compatibilityReason"], "unknown_schema")
        self.assertEqual(initial["schemaSha256"], self.digest)
        self.assertIsNone(self.codex.rpc)
        entered, release = threading.Event(), threading.Event()

        def delayed_stage(path, asset):
            entered.set()
            if not release.wait(5):
                raise OSError("fixture download did not complete")
            return self.stage(path, asset)

        with mock.patch.object(rc, "stage_codex_fallback", side_effect=delayed_stage) as stage:
            self.assertEqual(self.request("POST", "/codex/recovery", self.recovery_body)[1]["status"], "installing")
            try:
                self.assertTrue(entered.wait(5))
                self.assertEqual(self.request("POST", "/codex/recovery", self.recovery_body)[1]["status"], "installing")
                self.assertEqual(self.request("GET", "/info?auth=false")[0], 200)
            finally:
                release.set()
            self.wait_for_status("ready")
            profile = self.codex.info(check_auth=False)
            self.assertEqual(profile["systemVersion"], "0.177.3")
            self.assertEqual(profile["version"], "0.161.0")
            self.assertTrue(profile["capabilities"]["prompt"])
            self.assertEqual(self.binary.read_text(), self.unknown)
            self.assertEqual(self.codex.selected_binary, str(self.codex.fallback_directory / "bin/codex"))
            self.assertEqual(stage.call_count, 1)
            replacement = rc.CodexAdapter(self.bridge)
            try:
                self.assertTrue(replacement.info(check_auth=False)["managedBinary"])
            finally:
                replacement.close()

    def test_interrupted_download_and_bad_rpc_never_publish_binary(self):
        self.discover()
        with mock.patch.object(rc, "stage_codex_fallback", side_effect=OSError("download interrupted")) as stage:
            self.request("POST", "/codex/recovery", self.recovery_body)
            self.wait_for_status("install_failed")
            self.request("POST", "/codex/recovery", self.recovery_body)
            stage.assert_called_once()
            self.assertEqual(rc.CodexAdapter(self.bridge).recovery_failure(self.digest), "install_failed")
        self.assertFalse(self.codex.fallback_directory.exists())
        (self.state / "codex-mode.txt").write_text("handshake")
        with mock.patch.object(rc, "stage_codex_fallback", side_effect=self.stage):
            self.request("POST", "/codex/recovery", dict(self.recovery_body, retry=True))
            self.wait_for_status("fallback_probe_failed")
        self.assertFalse(self.codex.fallback_directory.exists())

    def test_bad_checksum_is_rejected_before_extraction(self):
        with mock.patch.object(rc, "urlopen", return_value=io.BytesIO(b"corrupt")):
            with self.assertRaisesRegex(ValueError, "checksum_mismatch"):
                rc.stage_codex_fallback(self.work, ("fixture", "0" * 64))
        self.assertFalse((self.work / "package").exists())

    def test_schema_probe_error_never_offers_recovery(self):
        with mock.patch.object(rc, "codex_schema", side_effect=OSError("fixture error")):
            self.assertEqual(self.discover()["compatibilityReason"], "schema_generation_failed")
            self.assertEqual(self.request("POST", "/codex/recovery", self.recovery_body)[1]["status"], "unavailable")

    def test_upgrade_lease_waits_for_running_or_inflight_work(self):
        with self.bridge.lock:
            self.bridge.runtimes["fixture"] = SimpleNamespace(status="busy", stopping=False)
        try:
            self.assertEqual(self.request("POST", "/upgrade/prepare", {})[0], 409)
        finally:
            with self.bridge.lock:
                self.bridge.runtimes.pop("fixture")
        self.assertEqual(self.request("POST", "/upgrade/prepare", {})[0], 200)
        self.assertEqual(self.request("POST", "/codex/recovery", self.recovery_body)[0], 503)
        self.assertEqual(self.request("GET", "/info?auth=false")[0], 200)

    def test_legacy_bootstrap_sees_its_copy_without_changing_managed_identity(self):
        legacy = self.work / "rc_bridge.py"
        managed = self.work / "rc_bridge_managed.py"
        managed.write_bytes(b"managed bridge fixture")
        actual = hashlib.sha256(managed.read_bytes()).hexdigest()
        with mock.patch.object(rc, "MANAGED_BRIDGE", True), mock.patch.object(
                rc, "__file__", str(managed)), mock.patch.object(rc, "SCRIPT_SHA256", actual):
            for version in (b"legacy fixture 1.3.0", b"legacy fixture 1.2.0"):
                legacy.write_bytes(version)
                old = self.request("GET", "/info?auth=false")[1]
                new = self.request("GET", "/info?auth=false&bootstrap=managed")[1]
                self.assertEqual(old["scriptSha256"], hashlib.sha256(version).hexdigest())
                self.assertEqual(new["scriptSha256"], actual)
                self.assertTrue(new["managedBridge"])
                self.assertEqual(old["pid"], new["pid"])
        command = "python3 " + str(managed) + " --port 4097"
        self.assertFalse(rc.is_bridge_command(command, legacy, 4097))
        self.assertTrue(rc.is_bridge_command(command, managed, 4097))
