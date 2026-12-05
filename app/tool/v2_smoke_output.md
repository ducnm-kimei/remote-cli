# Task 023 — kiểm tra OpenCode v2 (2026-12-05)

## Kiểm tra tự động

- `scripts/verify.sh`: **VERIFY: OK**; format, analyze, shell checks và **642 test qua**, 1 test tích hợp bỏ qua khi không đặt `OC_V2_BIN`.
- Test tích hợp `opencode_v2_integration_test.dart` đã chạy riêng với `OC_V2_BIN` trỏ binary trong worktree: **qua**.
- `flutter build ios --simulator --debug`: **exit 0**.

```text
Xcode build done.                                           35.5s
✓ Built build/ios/iphonesimulator/Runner.app
BUILD_EXIT: 0
```

## Smoke v2 thật, HOME/XDG cô lập

Chạy từ `app/`:

```bash
OC_V2_BIN="$PWD/tool/.v2-runtime/opencode" dart run tool/chat_v2_smoke.dart
```

```text
opencode 2.4.4: v2 isolated
create session: OK
permission once/always/reject + form reply/cancel: OK
history pagination + GET message + idempotent retry: OK
stream: 1 delta, 7 tool updates; assistant: pong
interrupt active session → SSE idle + active empty: OK
rename/archive/restore: OK
CHAT V2 SMOKE: OK
```

Model miễn phí `opencode/big-pickle`; không cần đọc key v1. Quyền/form được tạo bằng API. Server và session được dọn sau smoke. Binary tải riêng vào thư mục gitignore của worktree, không chạy v2 trên HOME thật.

## Smoke v1 hồi quy

Chạy `dart run tool/chat_v2_smoke.dart --v1` qua HTTP localhost:4096; không đọc SSH key ngoài worktree. Lần đầu công cụ shell ngắt ở 60 giây trong khi model hoàn tất sau khoảng 64 giây. Đã dọn session của lượt bị ngắt và chạy lại bằng tiến trình nền để driver tự chờ đủ thời hạn 90 giây.

```text
opencode 1.19.6: v1 HTTP
create session: OK
stream: 1 delta, 0 tool updates; assistant: pong
rename/archive/restore: OK
CHAT V1 SMOKE: OK
SMOKE_EXIT: 0
```

## Phạm vi fixture / khác biệt với v1

Fixture thật có reasoning/text delta, tool shell chạy `pwd`, quyền thật do model xin kèm source message/call ID, permission/form qua API, lỗi model không tồn tại và interrupt. Tool failure, retry và compaction chưa được ép phát trong lượt model này; mapping của các loại đó theo spec, và test kiểm kê đủ 105 nhánh của `V2Event`.

V2 ẩn todo, đăng nhập/đăng xuất/cài/gỡ provider trong app và đổi model mặc định toàn server. Hiện hướng dẫn `opencode auth`; chọn model/agent từng session hoạt động. Form external hiển thị URL để hoàn tất ngoài app. Diff inline giữ metadata tool như v1; app chưa có màn hình diff session riêng.
