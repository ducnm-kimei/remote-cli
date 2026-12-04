---
id: "004"
title: API client + SSE /global/event + danh sách lane realtime
phase: 2
depends: ["003"]
---
## Mục tiêu
Khi kết nối server ở trạng thái ready (task 003), app hiện **danh sách lane** (session opencode) nhóm theo project, cập nhật realtime qua SSE: session mới, đổi tiêu đề, trạng thái chạy/rảnh, chờ duyệt quyền / câu hỏi, lỗi. Tạo được lane mới. (PLAN.md mục 3, 4.4, giai đoạn 2.)

## Phạm vi
- `app/` (toàn bộ). Không thêm dependency mới.

## Tham chiếu API (opencode 1.19.6 — đã xác minh, xem `GET /doc` trên server để biết schema chính xác)
- `GET /project` → danh sách project (`id`, `worktree`, …).
- `GET /session?directory=<dir>` → session của một project; `POST /session?directory=<dir>` body `{title?}` → tạo.
- `GET /session/status` → map `sessionID → {type: idle|busy|retry…}` (kiểm tra schema thật).
- `GET /permission`, `GET /question` → các yêu cầu đang chờ (có `sessionID`).
- `GET /global/event` (SSE) → mỗi `data:` là JSON; sự kiện có thể **bọc** dạng `{directory, payload: {type, properties}}` hoặc không bọc — xử lý cả hai (xem `tools/sse-probe.mjs` trong repo làm mẫu).
- Sự kiện dùng: `server.connected`, `session.created|updated|deleted|status|idle|error`, `permission.asked|replied`, `question.asked|replied`, `message.updated` (chỉ để cập nhật "hoạt động gần nhất").
- **Trước khi code**: gọi thật `curl -s http://127.0.0.1:4096/doc` và vài endpoint trên máy này (opencode đang chạy ở 4096) để chốt tên field; ghi các field đã dùng vào báo cáo.

## Yêu cầu chi tiết

### 1. `core/opencode/`
- Mở rộng `OpencodeClient`: `projects()`, `sessions(directory)`, `createSession(directory, {title})`, `sessionStatus()`, `pendingPermissions()`, `pendingQuestions()`. Model Dart viết tay, `fromJson` **chịu được field lạ/thiếu** (không crash khi opencode thêm field).
- `SseClient`: parser SSE thuần (LF/CRLF, nhiều dòng `data:`, comment `:`), stream các object JSON; tự kết nối lại với backoff 1s→2s→5s→10s (tối đa 10s); phát sự kiện "reconnected" để tầng trên tải lại snapshot.
- `OpencodeEvent`: `type`, `directory?`, `properties` (Map), helper `sessionID`.

### 2. `features/lanes/`
- `LaneState` (immutable) cho mỗi server: projects → lanes; mỗi lane: `id, title, directory, status (idle|busy|error), pendingPermission (count), pendingQuestion (count), updatedAt, lastError?`.
- `LanesController` (Riverpod, theo serverId): khi connection ready → tải snapshot (projects, sessions từng project, status, permissions, questions) → subscribe SSE → **reducer thuần** `LaneState apply(LaneState, OpencodeEvent)` (unit test kỹ). Khi SSE reconnected → tải lại snapshot.
- Ẩn session con (có `parentID`) khỏi danh sách chính.

### 3. UI
- Màn hình kết nối khi ready → chuyển thành **màn hình lane** của server (`/servers/:id`): nhóm theo project (tên = thư mục cuối của `worktree`/directory), mỗi lane: tiêu đề, thời gian cập nhật tương đối, badge trạng thái: ⏳ busy, ✅ idle, ⚠️ chờ duyệt / ❓ chờ trả lời (ưu tiên hiển thị), ❌ lỗi.
- Sắp xếp: lane cần người dùng (permission/question) lên đầu, sau đó busy, sau đó theo updatedAt mới nhất.
- Nút ＋ "Lane mới": chọn project (danh sách project) → nhập tiêu đề tuỳ chọn → tạo.
- Chạm lane → route `/servers/:id/lanes/:sessionId` (placeholder "Chat — task sau" kèm tiêu đề lane).
- Pull-to-refresh tải lại snapshot. Banner nhỏ khi SSE đang kết nối lại.
- iPad (≥ 900pt): layout 2 cột — danh sách lane bên trái, placeholder chat bên phải.

### 4. Test
- Unit: parser SSE (chunk cắt giữa dòng, CRLF, nhiều data, comment), reducer với chuỗi sự kiện thực tế (tạo → busy → permission.asked → replied → idle → deleted), sắp xếp, model fromJson với field lạ.
- Widget: màn hình lane hiển thị nhóm, badge, thứ tự, empty state "Chưa có lane nào".
- **Smoke thật** mở rộng `tool/ssh_smoke.dart` (hoặc `tool/lanes_smoke.dart`): sau khi tunnel ready → in số project/session → subscribe SSE → tạo một session `smoke-<timestamp>` qua API → chờ thấy `session.created` của đúng session đó (timeout 10s) → **xoá** session đó (`DELETE /session/:id`) → in OK.

## Môi trường test
Như task 003: `RC_SSH_HOST=localhost RC_SSH_PORT=22 RC_SSH_USER=nguyenduc RC_SSH_KEY=$HOME/.ssh/remote_cli_test_ed25519`; opencode chạy sẵn ở 4096 — không dừng nó; chỉ xoá session do smoke test tạo.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. Smoke test thật in OK (ghi output vào báo cáo).
3. `flutter build ios --simulator --debug` thành công.

## Ngoài phạm vi
- Màn hình chat, gửi prompt, duyệt quyền (task 005).
- Thông báo, chạy nền.
