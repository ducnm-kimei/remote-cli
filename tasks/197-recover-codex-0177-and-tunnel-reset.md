---
id: "197"
title: "Đưa hỗ trợ Codex 0.177 và sửa reset đường hầm SSH (bị sót) lên main"
phase: 6
depends: []
---
## Bối cảnh
Có thay đổi viết ngày 14/12 nhưng chưa từng được commit. Máy người dùng đang chạy Codex 0.177.3 (Mac) và 0.177.4 (server); cả hai sinh schema có SHA-256 `07815987d36dbce253fcbc4d09a1cc1e375c724be0ebd4a7eb42df714cd2d890`, `main` chưa nhận. Bản vá ở cuối file được viết trên code cũ hơn `main` hiện tại.

## Phạm vi (chỉ sửa trong đây)
`bridge/**`, `app/lib/core/connection/connection_forwarder.dart`, `app/test/core/connection/connection_forwarder_test.dart`, `docs/multi-cli/CODEX.md`.

## Yêu cầu
1. Áp bản vá lên `main` hiện tại, giải quyết xung đột theo code mới nhất; không làm mất hành vi `main` đã có (ví dụ lọc method ở proxy, `turns()` nếu chỗ khác còn dùng).
2. Với giao thức 0.161/0.174 hành vi đọc lịch sử giữ nguyên.
3. Tăng `VERSION` trong `bridge/rc_bridge.py` lên `1.6.2` (một server đã từng chạy 1.6.1), và cập nhật mọi chỗ test/app phụ thuộc số này.

## Tiêu chí nghiệm thu
1. Các test trong bản vá có mặt và đạt.
2. `cd app && flutter analyze` sạch, `flutter test` đạt.
3. `python3 -m unittest` trong `bridge/`: so danh sách test hỏng với `origin/main` chưa sửa; không thêm test hỏng mới. Báo cáo ghi cả hai con số. Chạy test với HOME tạm, không đụng `~/.local/state/remote-cli` thật, không chiếm cổng 4097.
4. Chỉ format file bạn sửa.

## Bản vá
```diff
diff --git a/app/lib/core/connection/connection_forwarder.dart b/app/lib/core/connection/connection_forwarder.dart
index 86f9601..461969c 100644
--- a/app/lib/core/connection/connection_forwarder.dart
+++ b/app/lib/core/connection/connection_forwarder.dart
@@ -42,11 +42,11 @@ class ConnectionForwarder implements PortForwarder {
     _server = server;
     _listener = server.listen(
       (socket) {
+        final connection = _TunnelSocket(socket);
         if (_closed) {
-          socket.destroy();
+          connection.close();
           return;
         }
-        final connection = _TunnelSocket(socket);
         _connections.add(connection);
         unawaited(_pipe(connection, remotePort));
       },
@@ -144,7 +144,12 @@ class ConnectionForwarder implements PortForwarder {
 }
 
 class _TunnelSocket {
-  _TunnelSocket(this.socket);
+  _TunnelSocket(this.socket) {
+    // A write-side reset can arrive independently of the read subscription.
+    unawaited(
+      socket.done.then<void>((_) => close(), onError: (Object _) => close()),
+    );
+  }
 
   final Socket socket;
   final done = Completer<void>();
diff --git a/app/test/core/connection/connection_forwarder_test.dart b/app/test/core/connection/connection_forwarder_test.dart
index 22718e4..6467e5b 100644
--- a/app/test/core/connection/connection_forwarder_test.dart
+++ b/app/test/core/connection/connection_forwarder_test.dart
@@ -1,5 +1,6 @@
 import 'dart:async';
 import 'dart:io';
+import 'dart:typed_data';
 
 import 'package:flutter_test/flutter_test.dart';
 import 'package:remote_cli/core/connection/connection_forwarder.dart';
@@ -43,6 +44,34 @@ class _AcceptServer extends Fake implements ServerSocket {
   }
 }
 
+class _ResetSocket extends Fake implements Socket {
+  final reads = StreamController<Uint8List>();
+  final writes = Completer<void>();
+  bool destroyed = false;
+
+  @override
+  Future<void> get done => writes.future;
+
+  @override
+  StreamSubscription<Uint8List> listen(
+    void Function(Uint8List)? onData, {
+    Function? onError,
+    void Function()? onDone,
+    bool? cancelOnError,
+  }) => reads.stream.listen(
+    onData,
+    onError: onError,
+    onDone: onDone,
+    cancelOnError: cancelOnError,
+  );
+
+  @override
+  void destroy() {
+    destroyed = true;
+    unawaited(reads.close());
+  }
+}
+
 void main() {
   late TunnelFixture fixture;
   late ConnectionForwarder tunnel;
@@ -121,6 +150,29 @@ void main() {
     },
   );
 
+  test('a write-side socket reset closes only its tunnel channel', () async {
+    final listener = _AcceptServer(
+      await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
+    );
+    final forwarder = ConnectionForwarder(
+      FakeSshConnection()..forward = fixture.forward,
+      bind: (_, _) async => listener,
+    );
+    final port = await forwarder.start(4096);
+    addTearDown(forwarder.close);
+    final reset = _ResetSocket();
+    listener.events.add(reset);
+    await fixture.waitFor(() => forwarder.openChannels == 1);
+    reset.writes.completeError(
+      const SocketException('Connection reset by peer'),
+    );
+    await fixture.waitFor(() => reset.destroyed && forwarder.openChannels == 0);
+    fixture.healthResponds = true;
+    final next = OpencodeClient(baseUrl: Uri.parse('http://127.0.0.1:$port'));
+    addTearDown(next.close);
+    expect((await next.health()).healthy, isTrue);
+  });
+
   test(
     'a new health check cancels the previous check before opening another',
     () async {
diff --git a/bridge/rc_bridge.py b/bridge/rc_bridge.py
index a9c2386..acd187e 100644
--- a/bridge/rc_bridge.py
+++ b/bridge/rc_bridge.py
@@ -2839,10 +2839,12 @@ CODEX_CAPABILITIES = {key: False for key in (
     "stream", "resume", "handoff", "rename", "delete", "imageInput", "archive", "complete", "diskCleanup",
     "compact", "forceArchive")}
 CODEX_PROTOCOL = "app-server-v2-0.161.0"
+CODEX_TURN_HISTORY_PROTOCOL = "app-server-v2-0.177.3"
 # Surveyed schemas only. An unknown hash is rejected even if --version looks recent.
 CODEX_PROTOCOLS = {
     "62f227e897351f20fe8b8984341512d1cc4ebf42def4487bc65d36fb7c40bba6": "app-server-v2-0.161.0",
     "d60a49a16685d533adca034f43a5782668c1fc67f752fd774482dd5b838adea6": "app-server-v2-0.174.0",
+    "07815987d36dbce253fcbc4d09a1cc1e375c724be0ebd4a7eb42df714cd2d890": CODEX_TURN_HISTORY_PROTOCOL,
 }
 CODEX_FALLBACK_VERSION = "0.161.0"
 # SHA-256 values published with OpenAI's rust-v0.161.0 release assets.
@@ -6578,13 +6580,16 @@ class CodexAdapter:
             return self.model_options
         with self.checked():
             models = [row for page in self.pages("model/list", {"limit": 100, "includeHidden": False}) for row in page]
+            supported_inputs = {"text", "image"}
+            native_inputs = supported_inputs | {"audio"} if self.protocol == CODEX_TURN_HISTORY_PROTOCOL else supported_inputs
             for model in models:
                 if (not isinstance(model, dict) or any(not isinstance(model.get(key), str) or not model[key]
                         for key in ("id", "model", "displayName")) or type(model.get("isDefault")) is not bool or
                         not isinstance(model.get("inputModalities"), list) or
-                        any(mode not in ("text", "image") for mode in model["inputModalities"])):
+                        any(not isinstance(mode, str) or mode not in native_inputs for mode in model["inputModalities"])):
                     raise codex_protocol_error()
-            self.model_options = [model for model in models if model.get("hidden") is not True]
+            self.model_options = [dict(model, inputModalities=[mode for mode in model["inputModalities"]
+                                  if mode in supported_inputs]) for model in models if model.get("hidden") is not True]
             self.models_at = time.monotonic()
             return self.model_options
 
@@ -6665,10 +6670,6 @@ class CodexAdapter:
             value["origin"] = "workflow"
         return self.bridge.apply_lane_title(value)
 
-    def turns(self, native):
-        return [turn for page in self.pages("thread/turns/list", {"threadId": native,
-            "limit": 100, "sortDirection": "desc", "itemsView": "full"}) for turn in page]
-
     @staticmethod
     def final_item(turn):
         if not isinstance(turn.get("items"), list) or turn.get("itemsView", "full") != "full":
@@ -6994,7 +6995,6 @@ class CodexAdapter:
     def messages(self, value, limit, before):
         if value["id"] in self.drafts:
             return self.overlay(value["id"], [], limit, before)
-        turns = {turn["id"]: turn for turn in self.turns(value["nativeId"])}
         local_cutoff = None
         if before:
             with self._database():
@@ -7003,28 +7003,45 @@ class CodexAdapter:
             if cursor and cursor["role"] == "system":
                 local_cutoff = cursor["createdAt"]
         result, found = [], before is None or local_cutoff is not None
-        for page in self.pages("thread/items/list", {"threadId": value["nativeId"], "limit": 100, "sortDirection": "desc"}):
-            for entry in page:
-                item, turn = entry["item"], turns[entry["turnId"]]
-                mid = item.get("clientId") or item["id"] if item.get("type") == "userMessage" else item["id"]
-                if not found:
-                    found = mid == before
-                    continue
-                created = timestamp(entry["startedAtMs"] / 1000) if type(entry.get("startedAtMs")) is int else timestamp(turn.get("startedAt") or timestamp_seconds(value["createdAt"]))
-                if local_cutoff and created >= local_cutoff:
-                    continue
-                completed = timestamp(turn["completedAt"]) if type(turn.get("completedAt")) is int else None
-                message = self.message(item, turn, created, completed)
-                if message:
-                    message["id"] = mid
-                    if mid != item["id"]:
-                        for part in message["parts"]:
-                            part["id"] = mid + part["id"][len(item["id"]):]
-                    result.append(message)
-                    if len(result) == limit:
-                        return self.overlay(value["id"], list(reversed(result)), limit, before)
+        for item, turn, started_ms in self.history_items(value["nativeId"]):
+            mid = item.get("clientId") or item["id"] if item.get("type") == "userMessage" else item["id"]
+            if not found:
+                found = mid == before
+                continue
+            created = (timestamp(started_ms / 1000) if type(started_ms) is int else
+                       timestamp(turn.get("startedAt") or timestamp_seconds(value["createdAt"])))
+            if local_cutoff and created >= local_cutoff:
+                continue
+            completed = timestamp(turn["completedAt"]) if type(turn.get("completedAt")) is int else None
+            message = self.message(item, turn, created, completed)
+            if message:
+                message["id"] = mid
+                if mid != item["id"]:
+                    for part in message["parts"]:
+                        part["id"] = mid + part["id"][len(item["id"]):]
+                result.append(message)
+                if len(result) == limit:
+                    break
         return self.overlay(value["id"], list(reversed(result)), limit, before)
 
+    def history_items(self, native):
+        params = {"threadId": native, "limit": 100, "sortDirection": "desc"}
+        turn_pages = self.pages("thread/turns/list", dict(params, itemsView="full"))
+        if self.protocol == CODEX_TURN_HISTORY_PROTOCOL:
+            # 0.177.3 exposes thread/items/list in its schema but the server
+            # rejects that RPC. A full turn page keeps items and status together.
+            for page in turn_pages:
+                for turn in page:
+                    if turn.get("itemsView") != "full" or not isinstance(turn.get("items"), list):
+                        raise codex_protocol_error()
+                    for item in reversed(turn["items"]):
+                        yield item, turn, item.get("startedAtMs")
+            return
+        turns = {turn["id"]: turn for page in turn_pages for turn in page}
+        for page in self.pages("thread/items/list", params):
+            for entry in page:
+                yield entry["item"], turns[entry["turnId"]], entry.get("startedAtMs")
+
     def overlay(self, sid, native, limit, before):
         with self._database():
             stored = [json.loads(row[0]) for row in self.bridge.db.execute(
@@ -7410,7 +7427,9 @@ class CodexTurn:
     def finish(self, status, turn=None):
         self.bridge.reject_permissions(self.sid, "Lượt Codex đã kết thúc.", cancelled=True)
         turn = turn or {"status": status, "items": [item for item, _ in self.items.values()]}
-        turn = dict(turn, items=[item for item, _ in self.items.values()])
+        # Completion notifications can contain a summary view. The items here
+        # are the full frames collected from item/started and item/completed.
+        turn = dict(turn, itemsView="full", items=[item for item, _ in self.items.values()])
         at = timestamp(turn["completedAt"]) if type(turn.get("completedAt")) is int else now()
         final = self.adapter.final_item(turn)
         for item, message in self.items.values():
diff --git a/bridge/tests/fake_codex.py b/bridge/tests/fake_codex.py
index 9717671..8cb1e5d 100644
--- a/bridge/tests/fake_codex.py
+++ b/bridge/tests/fake_codex.py
@@ -125,6 +125,8 @@ for line in sys.stdin:
                    "inputModalities": ["text"] if mode == "text-models" else ["text", "image"], "isDefault": True},
                   {"id": "text-id", "model": "fixture-text", "displayName": "Fixture Text", "hidden": False,
                    "inputModalities": ["text"], "isDefault": False}]
+        if VERSION == "0.177.3":
+            models[0]["inputModalities"].append("audio")
         offset = int(params.get("cursor") or 0)
         reply(rid, data=models[offset:offset + 1], nextCursor="1" if offset == 0 else None)
     elif method == "thread/name/set":
@@ -148,9 +150,14 @@ for line in sys.stdin:
                 "message": f"thread {native} is not materialized yet; thread/turns/list is unavailable before first user message"}})
             continue
         turns = list(reversed(threads[native]["turns"]))
+        if VERSION == "0.177.3":
+            turns = [dict(turn, itemsView=params.get("itemsView", "summary")) for turn in turns]
         offset = int(params.get("cursor") or 0)
         reply(rid, data=turns[offset:offset + 2], nextCursor=str(offset + 2) if len(turns) > offset + 2 else None)
     elif method == "thread/items/list":
+        if VERSION == "0.177.3":
+            send({"id": rid, "error": {"code": -32601, "message": "thread/items/list is not supported yet"}})
+            continue
         items = [{"turnId": turn["id"], "item": item, "startedAtMs": turn["startedAt"] * 1000 + index,
                   "completedAtMs": (turn.get("completedAt") or turn["startedAt"]) * 1000}
                  for turn in threads[params["threadId"]]["turns"] for index, item in enumerate(turn["items"])]
@@ -246,7 +253,8 @@ for line in sys.stdin:
             continue
         turn.update(status="completed", completedAt=turn["startedAt"] + 1)
         save()
-        notify("turn/completed", threadId=native, turn=turn)
+        completed = dict(turn, itemsView="summary", items=[]) if VERSION == "0.177.3" else turn
+        notify("turn/completed", threadId=native, turn=completed)
     elif method == "turn/interrupt":
         native = params["threadId"]
         turn = active[native]
diff --git a/bridge/tests/test_abort_resume.py b/bridge/tests/test_abort_resume.py
index 7da3a0e..ecc224a 100644
--- a/bridge/tests/test_abort_resume.py
+++ b/bridge/tests/test_abort_resume.py
@@ -43,7 +43,7 @@ class AbortResumeCases:
         for index in range(3):
             self.assertEqual(self.prompt(sid, "wait", "wait-%d" % index)[0], 202)
             self.received(2 * index + 1)
-            native = self.native(sid)
+            native = wait_for(lambda: self.native(sid), description="bridge to record the conversation ID")
             before = self.bridge.session(sid)
             self.assertEqual(self.interrupt(sid)[0], 200)
             self.assertEqual(self.native(sid), native)
diff --git a/bridge/tests/test_codex_sessions.py b/bridge/tests/test_codex_sessions.py
index 57d6a99..10dcc90 100644
--- a/bridge/tests/test_codex_sessions.py
+++ b/bridge/tests/test_codex_sessions.py
@@ -872,6 +872,53 @@ class CodexSessionsTest(unittest.TestCase):
         self.assertFalse(self.bridge.codex.unsupported)
         self.assertNotEqual(value.get("lastAssistantResponseId"), "partial-answer")
 
+    def test_codex_01773_recovers_paginated_desktop_history_and_can_resume(self):
+        native_hash = "07815987d36dbce253fcbc4d09a1cc1e375c724be0ebd4a7eb42df714cd2d890"
+        schema = b'{"fixture":"codex-v2-0.177.3"}\n'
+        at = int(time.time()) - 600
+        turns = [{"id": f"turn-{i}", "status": "completed", "startedAt": at + i,
+                  "completedAt": at + i + 1, "itemsView": "full", "items": [
+                      {"id": f"input-{i}", "type": "userMessage", "clientId": f"client-{i}",
+                       "content": [{"type": "text", "text": "Synthetic input"}]},
+                      {"id": f"answer-{i}", "type": "agentMessage", "text": "Synthetic answer",
+                       "phase": "final_answer", "startedAtMs": (at + i) * 1000 + 10}]}
+                 for i in range(3)]
+        sid = self.native_thread(source="vscode", turns=turns)
+        self.processes[456] = {"ppid": 1, "started": 1, "backend": "codex",
+                               "server": True, "rollouts": {sid[4:]}}
+        with mock.patch.dict(os.environ, {"CODEX_FIXTURE_VERSION": "0.177.3"}), mock.patch.object(
+                rc, "CODEX_PROTOCOLS", {hashlib.sha256(schema).hexdigest(): "app-server-v2-0.177.3"}):
+            code, latest = self.request("GET", "/sessions/" + sid + "/messages?limit=3")
+            self.assertEqual(code, 200, latest)
+            self.assertEqual([message["id"] for message in latest], ["answer-1", "client-2", "answer-2"])
+            self.assertEqual(latest[-1]["createdAt"], rc.timestamp(at + 2 + 0.01))
+            code, older = self.request("GET", "/sessions/" + sid + "/messages?limit=3&before=answer-1")
+            self.assertEqual(code, 200, older)
+            self.assertEqual([message["id"] for message in older], ["client-0", "answer-0", "client-1"])
+            code, error = self.prompt(sid)
+            self.assertEqual(code, 409)
+            self.assertEqual(error["error"]["code"], "terminal_busy")
+            self.assertFalse(any(row.get("method") == "thread/resume" for row in self.audit()))
+            del self.processes[456]
+            self.assertEqual(self.bridge.codex.models()[0]["inputModalities"], ["text", "image"])
+            self.assertEqual(self.request("POST", "/sessions/" + sid + "/attach", {}),
+                             (200, {"attached": True, "status": "started"}))
+            self.assertEqual(self.prompt(sid)[0], 202)
+            self.done(sid)
+            code, after = self.request("GET", "/sessions/" + sid + "/messages?limit=6")
+            self.assertEqual(code, 200, after)
+            answers = [message for message in after if message["id"].startswith("answer-")
+                       and message["parts"][0].get("text") == "Fixture answer"]
+            self.assertEqual(len(answers), 1)
+            self.assertTrue(answers[0]["turnComplete"])
+        audit = self.audit()
+        self.assertEqual(self.surveyed_protocols.get(native_hash), "app-server-v2-0.177.3")
+        self.assertTrue(any(row.get("method") == "thread/turns/list" and row["params"].get("cursor")
+                            for row in audit))
+        self.assertFalse(any(row.get("method") == "thread/items/list" for row in audit))
+        self.assertTrue(all(row["params"]["threadId"] == sid[4:] for row in audit
+                            if row.get("method") in ("thread/resume", "turn/start")))
+
     def test_daemon_and_unrelated_cwd_writers_do_not_block_display_write_or_archive(self):
         sid, archived = self.native_thread(), self.native_thread()
         self.processes[456] = {"ppid": 1, "backend": "codex", "nativeId": None, "server": True}
diff --git a/bridge/tests/test_official_state.py b/bridge/tests/test_official_state.py
index ab23ac7..957c6f4 100644
--- a/bridge/tests/test_official_state.py
+++ b/bridge/tests/test_official_state.py
@@ -16,13 +16,20 @@ import test_multi_account as accounts
 
 
 class OfficialStateTest(unittest.TestCase):
-    setUp = accounts.MultiAccountTest.setUp
-    tearDown = accounts.MultiAccountTest.tearDown
     open_bridge = accounts.MultiAccountTest.open_bridge
     stop_bridge = accounts.MultiAccountTest.stop_bridge
     transcript = accounts.MultiAccountTest.transcript
     request = accounts.MultiAccountTest.request
 
+    def setUp(self):
+        accounts.MultiAccountTest.setUp(self)
+        # Sleeper cleanups are registered later and run before the test HOME
+        # is removed. Python can still populate its cache during startup.
+        self.addCleanup(self.temp.cleanup)
+
+    def tearDown(self):
+        self.stop_bridge()
+
     def current(self, sid):
         self.bridge.single_at.clear()
         return self.bridge.session(sid)
diff --git a/bridge/tests/test_recovery_lanes.py b/bridge/tests/test_recovery_lanes.py
index 8d1af59..0d902df 100644
--- a/bridge/tests/test_recovery_lanes.py
+++ b/bridge/tests/test_recovery_lanes.py
@@ -70,7 +70,10 @@ class RecoveryLaneTest(unittest.TestCase):
         self.plain_created = "2026-01-02T03:04:05Z"
         self.store(self.plain_sid, self.plain_native, "Plain Lane", None,
                    directory=str(self.plain_dir), created=self.plain_created)
-        wait_for(lambda: self.bridge.live_watcher.state)
+        # The initial scan deliberately treats existing transcripts as a baseline.
+        # Write test transcripts only after this account's transcript scan finishes.
+        watcher = self.bridge.live_watcher
+        wait_for(lambda: watcher.state.get("claude:" + self.aid, {}).get("primed"))
 
     def store(self, sid, native, title, recovery, directory=None, created=None):
         value = {"id": sid, "backend": "claude", "account": self.aid,
diff --git a/docs/multi-cli/CODEX.md b/docs/multi-cli/CODEX.md
index fdde664..8bcf9be 100644
--- a/docs/multi-cli/CODEX.md
+++ b/docs/multi-cli/CODEX.md
@@ -95,7 +95,7 @@ và bridge đang chạy tiếp tục phục vụ.
 
 Bản Codex `0.161.0` được cài riêng trong thư mục trạng thái Remote CLI. Gói phát hành chính thức được kiểm SHA-256 trước khi giải nén. Bridge chạy thử schema, `initialize`, `model/list` và `thread/list` trước khi đưa gói vào sử dụng. Codex fallback dùng SQLite riêng, giữ cấu hình tài khoản và thư mục phiên theo `CODEX_HOME`. Khả năng mở lại phiên được tạo bằng CLI mới hơn phụ thuộc vào định dạng dữ liệu và model mà bản cũ đọc được. Khi mở một tiến trình Codex RPC mới, bridge luôn thử schema của Codex hệ thống trước. [Gói phát hành Codex 0.161.0](https://github.com/openai/codex/releases/expanded_assets/rust-v0.161.0)
 
-Codex `0.177.3` trên Mac sinh hash `07815987d36dbce253fcbc4d09a1cc1e375c724be0ebd4a7eb42df714cd2d890`. Đối chiếu schema với `0.161.0` cho thấy `AskForApproval`, `SandboxMode`, `SandboxPolicy`, `thread/start`, `thread/resume`, `turn/interrupt` và `thread/compact/start` có các định nghĩa đã kiểm giống nhau. `TurnStartParams` thêm `parentTurnId` và `rootTurnId`. Chưa xác minh toàn bộ vòng đời phiên, event và các yêu cầu phê duyệt với bản này, nên bridge giữ `0.177.3` ngoài danh sách hỗ trợ trực tiếp và dùng bản fallback cho ca này.
+Codex `0.177.3` trên Mac sinh hash `07815987d36dbce253fcbc4d09a1cc1e375c724be0ebd4a7eb42df714cd2d890`. Bridge nhận hash này với giao thức `app-server-v2-0.177.3`. Binary thật trả `-32601` cho `thread/items/list` dù schema có khai báo method này. Bridge lấy lịch sử bằng `thread/turns/list` với `itemsView: "full"`, giữ phân trang và ID tin nhắn. `thread/resume` tiếp tục dùng ID chính xác và kiểm tra workspace, sandbox và phê duyệt. Khi app-server khác còn ghi vào phiên, app có thể đọc lịch sử và chỉ tiếp quản khi tiến trình đó đã nhả phiên.
 
 ## Đối chiếu schema 0.161.0 và 0.174.0
 
```
