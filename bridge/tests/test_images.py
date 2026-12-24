"""Attachment security, stdin bytes, history and capability regression tests."""
import base64
import io
import json
import os
import threading
from pathlib import Path
import unittest
from unittest import mock

import test_bridge as helpers
import test_antigravity as agy_helpers

rc, ROOT = helpers.rc, helpers.ROOT
PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jL1sAAAAASUVORK5CYII=")


def attachment_root(work, sid, backend):
    token = base64.urlsafe_b64encode((backend + ":" + sid).encode()).decode().rstrip("=")
    root = work / ".remotecli-attachments" / token
    root.mkdir(parents=True, exist_ok=True)
    return root


class ImageTest(unittest.TestCase):
    setUp = helpers.BridgeTest.setUp
    tearDown = helpers.BridgeTest.tearDown
    request = helpers.BridgeTest.request
    create = helpers.BridgeTest.create
    idle = helpers.BridgeTest.idle
    restart = helpers.BridgeTest.restart_bridge

    def image(self, sid, name="screen.png", data=PNG):
        path = attachment_root(self.work, sid, "claude") / name
        path.write_bytes(data)
        return {"path": str(path), "mime": "image/png", "name": "../../untrusted\nname"}

    def send(self, sid, images, pid="image-prompt", text="Mô tả ảnh"):
        # The real smoke controls the release flag; wire/security tests also run
        # in environments with no installed/authenticated Claude.
        with mock.patch.object(rc, "CLAUDE_IMAGE_INPUT", True):
            return self.request("POST", "/sessions/" + sid + "/prompt", {
                "id": pid, "text": text, "attachments": images})

    def test_claude_image_and_image_only_bytes_history_and_durable_retry(self):
        sid = self.create()
        image = self.image(sid)
        self.assertEqual(self.send(sid, [image])[0], 202)
        self.idle(sid)
        received = helpers.wait_json(self.work / "received-image.json", lambda row:
                                     row.get("message", {}).get("content", [{}])[0].get("text") == "Mô tả ảnh",
                                     description="Claude image prompt with caption")
        content = received["message"]["content"]
        self.assertEqual(content[0], {"type": "text", "text": "Mô tả ảnh"})
        self.assertEqual(content[1], {"type": "image", "source": {
            "type": "base64", "media_type": "image/png", "data": base64.b64encode(PNG).decode()}})
        rows = self.request("GET", "/sessions/" + sid + "/messages")[1]
        self.assertEqual(rows[0]["id"], "image-prompt")
        self.assertIn("Ảnh đính kèm: screen.png", rows[0]["parts"][1]["text"])
        self.assertNotIn("untrusted", json.dumps(rows))
        self.assertNotIn(content[1]["source"]["data"], json.dumps(rows))
        self.assertFalse(any("image" in key for key in vars(self.bridge.runtimes[sid])))
        self.assertTrue(self.send(sid, [dict(image, name="different label")])[1]["duplicate"])
        self.assertEqual(self.send(sid, [image], pid="only", text="")[0], 202)
        self.idle(sid)
        content = helpers.wait_json(self.work / "received-image.json", lambda row:
                                    [block.get("type") for block in row.get("message", {}).get("content", [])] == ["image"],
                                    description="Claude image-only prompt")["message"]["content"]
        self.assertEqual([block["type"] for block in content], ["image"])
        self.restart()
        self.assertTrue(self.send(sid, [image])[1]["duplicate"])
        self.assertEqual(len(helpers.wait_file(self.work / "prompts.count", lambda text: len(text.splitlines()) == 2,
                                              description="two accepted image prompts").splitlines()), 2)
        log = (self.state / "bridge.log").read_text()
        self.assertNotIn(image["path"], log)
        self.assertNotIn(content[0]["source"]["data"], log)

    def test_digest_covers_image_list_order_and_file_bytes_at_the_same_path(self):
        sid = self.create()
        first = self.image(sid)
        second = self.image(sid, "second.png", PNG + b"2")
        self.assertEqual(self.send(sid, [first, second])[0], 202)
        self.idle(sid)
        for changed in ([first], [second, first], []):
            status, error = self.send(sid, changed)
            self.assertEqual((status, error["error"]["code"]), (409, "id_conflict"))
        Path(first["path"]).write_bytes(PNG + b"different bytes")
        self.assertEqual(self.send(sid, [first, second])[0], 409)

    def test_all_allowed_magic_types_and_auth_retry_with_images(self):
        sid = self.create()
        for index, (mime, data) in enumerate((("image/png", PNG), ("image/jpeg", b"\xff\xd8\xff" + b"x" * 20),
                                             ("image/gif", b"GIF89a" + b"x" * 20),
                                             ("image/webp", b"RIFFxxxxWEBP" + b"x" * 20))):
            image = dict(self.image(sid, name="file-" + str(index), data=data), mime=mime)
            self.assertEqual(self.send(sid, [image], pid=str(index))[0], 202)
            self.idle(sid)
            content = helpers.wait_json(self.work / "received-image.json", lambda row:
                                        row.get("message", {}).get("content", [{}])[-1].get("source", {}).get("media_type") == mime,
                                        description="Claude image MIME=" + mime)["message"]["content"][-1]
            self.assertEqual(content["source"]["media_type"], mime)
            self.assertEqual(base64.b64decode(content["source"]["data"]), data)
        image = self.image(sid)
        self.assertEqual(self.send(sid, [image], pid="auth-image", text="auth-json")[0], 202)
        helpers.wait_for(lambda: self.bridge.runtimes[sid].status == "error")
        self.assertFalse(any(row["id"] == "auth-image" for row in self.request("GET", "/sessions/" + sid + "/messages")[1]))
        (self.work / "auth-enabled").touch()
        (self.work / "received-image.json").unlink()
        status, receipt = self.send(sid, [image], pid="auth-image", text="auth-json")
        self.assertEqual(status, 202, receipt)
        self.assertFalse(receipt["duplicate"])
        helpers.wait_for(lambda: any(row["id"] == "auth-image" and not row.get("pending") for row in
                                     self.request("GET", "/sessions/" + sid + "/messages")[1]),
                         description="retried image prompt to be confirmed in history")
        self.idle(sid)
        session = self.request("GET", "/sessions/" + sid)[1]
        self.assertEqual((session["state"], session["status"]), ("finished", "idle"))
        self.assertFalse(session["archived"])
        self.assertIn(sid, [row["id"] for row in self.request("GET", "/sessions?backend=claude")[1]])
        received = helpers.wait_json(self.work / "received-image.json", lambda row:
                                     row.get("message", {}).get("content", [{}])[0].get("text") == "auth-json",
                                     description="retried Claude image prompt")
        self.assertEqual(received["message"]["content"], [
            {"type": "text", "text": "auth-json"},
            {"type": "image", "source": {"type": "base64", "media_type": "image/png",
                                         "data": base64.b64encode(PNG).decode()}}])
        self.assertTrue(self.send(sid, [image], pid="auth-image", text="auth-json")[1]["duplicate"])

    def test_bad_metadata_never_reads_payload_or_records_prompt(self):
        sid = self.create()
        good = self.image(sid)
        root = Path(good["path"]).parent
        outside = self.work / "outside.png"
        outside.write_bytes(PNG)
        symlink = root / "link.png"
        symlink.symlink_to(outside)
        internal_link = root / "internal.png"
        internal_link.symlink_to(root / "screen.png")
        directory = root / "directory.png"
        directory.mkdir()
        fifo = root / "fifo.png"
        os.mkfifo(str(fifo))
        hardlink = root / "hardlink.png"
        os.link(str(outside), str(hardlink))
        other = self.image(self.create())
        large = root / "large.png"
        with large.open("wb") as stream:
            stream.truncate(rc.MAX_CLAUDE_IMAGE_BYTES + 1)
        escape = root / "escape"
        escape.symlink_to(self.work, target_is_directory=True)
        paths = [str(outside), str(symlink), str(internal_link), str(root / ".." / root.name / "screen.png"),
                 str(directory), str(fifo), str(hardlink), other["path"], str(large),
                 str(escape / "outside.png"), str(root / "missing.png"), "relative.png"]
        original_fdopen = rc.os.fdopen

        class NoPayloadRead:
            def __init__(self, *args, **kwargs):
                self.stream = original_fdopen(*args, **kwargs)
            def __enter__(self):
                return self
            def __exit__(self, *args):
                self.stream.close()
            def fileno(self):
                return self.stream.fileno()
            def read(self, *args):
                raise AssertionError("Invalid metadata caused a payload read")

        for path in paths:
            with self.subTest(path=path), mock.patch.object(rc.os, "fdopen", side_effect=NoPayloadRead):
                status, error = self.send(sid, [good, dict(good, path=path)])
                self.assertEqual((status, error["error"]["code"]), (400, "invalid_attachment"))
                self.assertNotIn(path, error["error"]["message"])
        self.assertEqual(self.request("GET", "/sessions/" + sid + "/messages")[1], [])
        self.assertNotIn(sid, self.bridge.runtimes)

    def test_wrong_owner_and_symlinked_attachment_roots_are_rejected_before_read(self):
        sid = self.create()
        image = self.image(sid)
        original_stat = rc.os.stat
        def foreign_stat(path, *args, **kwargs):
            info = original_stat(path, *args, **kwargs)
            if path == "screen.png" and kwargs.get("dir_fd") is not None:
                values = list(info)
                values[4] = os.getuid() + 1
                return os.stat_result(values)
            return info
        with mock.patch.object(rc.os, "stat", side_effect=foreign_stat), mock.patch.object(
                rc.os, "fdopen", side_effect=AssertionError("Foreign file opened")):
            self.assertEqual(self.send(sid, [image])[0], 400)
        root = Path(image["path"]).parent
        moved = self.work / "moved"
        root.rename(moved)
        root.symlink_to(moved, target_is_directory=True)
        self.assertEqual(self.send(sid, [image])[0], 400)
        root.unlink()
        moved.rename(root)
        parent = root.parent
        parent.rename(self.work / "attachments")
        parent.symlink_to(self.work / "attachments", target_is_directory=True)
        self.assertEqual(self.send(sid, [image])[0], 400)

    def test_invalid_shape_mime_magic_and_claude_size_return_clear_errors(self):
        sid = self.create()
        good = self.image(sid)
        for images in (None, {}, [good] * 6, [None], [dict(good, mime="image/svg+xml")], [dict(good, path=123)]):
            self.assertEqual(self.send(sid, images)[0], 400)
        for data, mime in ((b"not an image", "image/png"), (PNG, "image/jpeg"),
                           (b"GIF89a" + b"\0" * 20, "image/png"), (b"RIFFxxxxOTHER", "image/webp")):
            bad = self.image(sid, data=data)
            status, error = self.send(sid, [dict(bad, mime=mime)])
            self.assertEqual((status, error["error"]["code"]), (400, "invalid_attachment"))
        large = self.image(sid)
        with Path(large["path"]).open("ab") as stream:
            stream.truncate(rc.MAX_CLAUDE_IMAGE_BYTES + 1)
        status, error = self.send(sid, [large])
        self.assertEqual((status, error["error"]["code"]), (400, "invalid_attachment"))
        self.assertIn("5 MB", error["error"]["message"])

    def test_snapshot_digest_and_streaming_are_bounded_and_close_all_files(self):
        sid = self.create()
        data = PNG + b"x" * (3 * rc.IMAGE_CHUNK + 7)
        image = self.image(sid, data=data)
        session = self.bridge.session(sid)
        with rc.PromptImages(session, [image], self.bridge.runtime_dir) as prepared:
            snapshot = prepared.images[0]["stream"]
            self.assertEqual(os.fstat(snapshot.fileno()).st_mode & 0o777, 0o600)
            Path(image["path"]).write_bytes(PNG + b"changed after validation")
            class Writer(io.StringIO):
                maximum = 0
                def write(self, value):
                    self.maximum = max(self.maximum, len(value))
                    return super().write(value)
            writer = Writer()
            rc.write_prompt_content(writer, "", prepared.images, claude=True)
            self.assertLessEqual(writer.maximum, 65536)
            self.assertEqual(base64.b64decode(json.loads(writer.getvalue())[0]["source"]["data"]), data)
        self.assertTrue(snapshot.closed)

    def test_transcript_images_are_labels_even_above_the_old_record_limit(self):
        path = self.work / "transcript.jsonl"
        rows = [{"type": "user", "uuid": "image-only", "message": {"content": [
            {"type": "image", "source": {"type": "base64", "data": "A" * (rc.MAX_RECORD + 10)}}]}}]
        path.write_text("".join(json.dumps(row) + "\n" for row in rows))
        messages = rc.ClaudeFiles(self.work).messages(path, 100)
        self.assertEqual(messages[0]["parts"][0]["text"], "📎 Ảnh đính kèm")
        self.assertLess(len(json.dumps(messages)), 1000)

    def test_claude_capability_gate_rejects_before_acceptance(self):
        sid = self.create()
        image = self.image(sid)
        with mock.patch.object(rc, "CLAUDE_IMAGE_INPUT", False):
            info = self.request("GET", "/info?auth=false")[1]["backends"][0]
            self.assertFalse(info["capabilities"]["imageInput"])
            status, error = self.request("POST", "/sessions/" + sid + "/prompt", {
                "id": "disabled", "text": "", "attachments": [image]})
            self.assertEqual((status, error["error"]["code"]), (400, "image_input_unsupported"))
        self.assertNotIn(sid, self.bridge.runtimes)


class AntigravityImageTest(unittest.TestCase):
    setUp = agy_helpers.AntigravityTest.setUp
    tearDown = helpers.BridgeTest.tearDown
    request = helpers.BridgeTest.request
    create = agy_helpers.AntigravityTest.create
    idle = agy_helpers.AntigravityTest.idle
    start = agy_helpers.AntigravityTest.start
    refresh = agy_helpers.AntigravityTest.refresh
    wait_rows = agy_helpers.AntigravityTest.wait_rows

    def capability_info(self):
        def ready():
            code, info = self.request("GET", "/info?auth=false")
            self.assertEqual(code, 200)
            backend = info["backends"][1]
            return backend if not backend.get("discoveryPending") else None
        return helpers.wait_for(ready, description="Antigravity capability discovery to complete")

    def image(self, sid, data=PNG):
        path = attachment_root(self.work, sid, "antigravity") / "screen.png"
        path.write_bytes(data)
        return {"path": str(path), "mime": "image/png", "name": "screen.png"}

    def send(self, sid, images, pid="image", text="Mô tả ảnh"):
        return self.request("POST", "/sessions/" + sid + "/prompt", {"id": pid, "text": text, "attachments": images})

    def warm_refresh(self, stage, live_downgrade=False):
        self.assertTrue(self.capability_info()["capabilities"]["imageInput"])
        entered, release = threading.Event(), threading.Event()
        refresh_thread = []
        run, call = rc.subprocess.run, rc.AgyACP.call
        adapter_info = self.bridge.agy.info

        def hold():
            entered.set()
            if not release.wait(5):
                raise AssertionError("Warm discovery was not released")

        def held_run(command, **kwargs):
            if threading.get_ident() in refresh_thread and command[1:] == ["--" + stage]:
                hold()
            return run(command, **kwargs)

        def held_call(client, method, *args, **kwargs):
            if threading.get_ident() in refresh_thread and method == "initialize" and stage == "acp":
                if live_downgrade:
                    result = call(client, method, *args, **kwargs)
                    hold()
                    return result
                hold()
            return call(client, method, *args, **kwargs)

        def refresh(check_auth=True):
            refresh_thread.append(threading.get_ident())
            return adapter_info(check_auth=check_auth)

        with mock.patch.object(self.bridge, "completion_protected", return_value=True):
            sid = self.create()
            image = self.image(sid)
            self.assertEqual(self.send(sid, [image], pid="warm")[0], 202)
            self.idle(sid)
            self.bridge.agy.profile_at = None
            with mock.patch.object(rc.subprocess, "run", side_effect=held_run), \
                    mock.patch.object(rc.AgyACP, "call", new=held_call), \
                    mock.patch.object(self.bridge.agy, "info", side_effect=refresh):
                self.assertEqual(self.request("GET", "/info?auth=false")[0], 200)
                try:
                    self.assertTrue(entered.wait(2))
                    with self.bridge.backend_probes.lock:
                        discovery = self.bridge.backend_probes.entries["profile"]["future"]
                    code, info = self.request("GET", "/info?auth=false")
                    self.assertEqual(code, 200)
                    self.assertTrue(info["backends"][1]["discoveryPending"])
                    self.assertTrue(info["backends"][1]["capabilities"]["imageInput"])
                    self.assertTrue(info["backends"][1]["promptCapabilities"]["image"])
                    if live_downgrade:
                        (self.work / "agy-live-no-image").touch()
                        other = self.create()
                        code, body = self.send(other, [self.image(other)], pid="live-guard")
                        self.assertEqual((code, body["error"]["code"]), (400, "image_input_unsupported"))
                        info = self.request("GET", "/info?auth=false")[1]["backends"][1]
                        self.assertTrue(info["discoveryPending"])
                        self.assertFalse(info["capabilities"]["imageInput"])
                        self.assertEqual(info["promptCapabilities"], {})
                    else:
                        code, body = self.send(sid, [image], pid="during-refresh")
                        self.assertEqual(code, 202, body)
                        self.idle(sid)
                        self.assertTrue(self.bridge.agy.capabilities["imageInput"])
                        self.assertEqual(self.bridge.agy.prompt_capabilities["image"], True)
                        (self.work / "agy-no-image").touch()
                finally:
                    release.set()
                discovery.result(timeout=5)
            if not live_downgrade and self.bridge.agy.capabilities["imageInput"]:
                # A live send can initialize later than the in-flight discovery.
                # A fresh probe can then observe the new capability.
                self.bridge.agy.profile_at = None
                self.bridge.agy.profile()
            self.assertFalse(self.bridge.agy.capabilities["imageInput"])
            self.assertTrue(self.bridge.agy.capabilities["permissions"])
            code, body = self.send(sid, [image], pid="after-refresh")
            self.assertEqual((code, body["error"]["code"]), (400, "image_input_unsupported"))

    def test_warm_version_refresh_keeps_verified_images_until_publication(self):
        self.warm_refresh("version")

    def test_warm_help_refresh_keeps_verified_images_until_publication(self):
        self.warm_refresh("help")

    def test_warm_acp_refresh_keeps_verified_images_until_publication(self):
        self.warm_refresh("acp")

    def test_live_initialize_downgrade_wins_over_an_older_profile_probe(self):
        self.warm_refresh("acp", live_downgrade=True)

    def test_acp_images_image_only_and_capability_from_initialize(self):
        info = self.capability_info()
        self.assertTrue(info["capabilities"]["imageInput"])
        self.assertEqual(info["promptCapabilities"], {"image": True, "audio": False, "embeddedContext": True})
        sid = self.create()
        image = self.image(sid)
        for index, (pid, text) in enumerate((("caption", "Mô tả ảnh"), ("only", "")), 1):
            self.assertEqual(self.send(sid, [image], pid=pid, text=text)[0], 202)
            self.idle(sid)
            requests = self.wait_rows("agy-acp-requests.jsonl", lambda rows: len([
                row for row in rows if row.get("method") == "session/prompt"]) == index,
                description="ACP image prompt number %d" % index)
            request = [row for row in requests if row.get("method") == "session/prompt"][-1]
            prompt = request["params"]["prompt"]
            self.assertEqual(prompt[-1], {"type": "image", "mimeType": "image/png", "data": base64.b64encode(PNG).decode()})
            self.assertEqual([block["type"] for block in prompt], ["text", "image"] if text else ["image"])
            history = self.request("GET", "/sessions/" + sid + "/messages")[1]
            self.assertIn("Ảnh đính kèm: screen.png", str(history))
            self.assertNotIn(base64.b64encode(PNG).decode(), str(history))
        self.assertTrue(self.send(sid, [image], pid="only", text="")[1]["duplicate"])
        Path(image["path"]).write_bytes(PNG + b"changed")
        self.assertEqual(self.send(sid, [image], pid="only", text="")[0], 409)

    def test_missing_image_capability_and_fallback_disable_images(self):
        for marker in ("agy-no-image", "agy-no-acp"):
            (self.work / marker).touch()
            self.refresh()
            info = self.capability_info()
            self.assertFalse(info["capabilities"]["imageInput"])
            self.assertIn("ACP", info["capabilities"]["imageInputReason"])
            sid = self.create()
            status, error = self.send(sid, [self.image(sid)])
            self.assertEqual((status, error["error"]["code"]), (400, "image_input_unsupported"))
            self.assertNotIn(sid, self.bridge.runtimes)

    def test_live_initialize_must_also_advertise_images(self):
        (self.work / "agy-live-no-image").touch()
        self.assertTrue(self.capability_info()["capabilities"]["imageInput"])
        sid = self.create()
        status, error = self.send(sid, [self.image(sid)])
        self.assertEqual((status, error["error"]["code"]), (400, "image_input_unsupported"))
        self.assertFalse((self.work / "agy-prompts.jsonl").exists())
        self.assertFalse(self.request("GET", "/info")[1]["backends"][1]["capabilities"]["imageInput"])

    def test_agy_per_image_and_total_size_limits(self):
        sid = self.create()
        image = self.image(sid)
        with Path(image["path"]).open("ab") as stream:
            stream.truncate(rc.MAX_IMAGE_BYTES + 1)
        self.assertEqual(self.send(sid, [image])[0], 400)
        with Path(image["path"]).open("ab") as stream:
            stream.truncate(16 * 1024 * 1024)
        with mock.patch.object(rc.os, "fdopen", wraps=rc.os.fdopen) as opened:
            status, error = self.send(sid, [image, image])
            self.assertEqual((status, error["error"]["code"]), (400, "invalid_attachment"))
            self.assertIn("30 MiB", error["error"]["message"])
            self.assertEqual(opened.call_count, 1)
