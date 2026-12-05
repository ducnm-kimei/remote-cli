---
id: "036"
title: Mượt khi đang kết nối — tạo session/mở sheet không giật trong lúc app đang tải kết nối
phase: 6
depends: ["033", "034"]
---
## Bối cảnh (người dùng 2026-12-05, iPhone 14 Pro, bản release)
"khi app đang load kết nối thì tạo session bị giật không mượt"

Nghi vấn Claude tìm thấy (cần đo để xác nhận, không đoán):
- Watch rộng: `ref.watch(connectionManagerProvider)` (cả map mọi server) ở `ui/shell/app_shell.dart:19`, `features/lanes/global_lanes_screen.dart:113`, `features/lanes/session_cli_picker.dart:22,38,158`, `server_list_screen.dart`, `provider_profiles_screen.dart`, `cli_selection.dart` → mỗi thay đổi trạng thái kết nối (từng bước, từng dòng `operationLog` khi cài CLI, mỗi lần poll) dựng lại cả shell, danh sách session và sheet.
- `bridgeBackendsProvider` poll `/info` mỗi 2s tới 35s; `cliAuthProvider` kiểm tra đăng nhập; lanes refresh — có thể phát state mới dù dữ liệu không đổi.
- SSH (dartssh2, thuần Dart) mã hoá/giải mã trên main isolate; `jsonDecode` danh sách session/lịch sử lớn trên main isolate.
- Sheet Session mới có thể chờ dữ liệu (await) trước khi hiện/animate.

## Yêu cầu
1. **Đo trước**: viết integration test/benchmark (chạy được trên simulator ở chế độ profile, hoặc widget test với `FrameTiming`/`binding.watchPerformance`) mô phỏng: kết nối 1 server qua fake SSH với chuỗi trạng thái thật (detecting → preparing → operationLog nhiều dòng → ready → bridge info poll → lanes refresh 60 session) **trong khi** mở sheet Session mới, chọn CLI, gõ tin. Ghi số frame vượt 16ms, frame tệ nhất, số lần rebuild của `GlobalLanesScreen`/sheet. Lưu kết quả trước/sau vào báo cáo.
2. **Sửa theo số đo**, tối thiểu:
   - Thu hẹp watch bằng `select` chỉ lấy trường cần (status/cliSetup/backends của đúng server); tách widget con để chỉ phần thay đổi rebuild.
   - `operationLog` và các cập nhật tiến trình: gộp (throttle ~200ms), không phát state khi giá trị không đổi (so sánh bằng `==` đúng nghĩa cho `ServerConnection`/`AgentBackendState`).
   - Poll `/info`, kiểm tra đăng nhập, lanes refresh: chỉ cập nhật state khi dữ liệu đổi.
   - `jsonDecode` payload lớn (> ~50KB: danh sách session, lịch sử) chạy qua `compute`/isolate.
   - Sheet Session mới mở và animate ngay; trạng thái CLI/model tải sau với placeholder, không chặn khung hình. Danh sách dài dùng builder lười.
   - Nếu số đo cho thấy SSH/crypto trên main isolate là thủ phạm chính: báo cáo kèm số liệu và đề xuất (không bắt buộc chuyển isolate trong task này).
3. Không đổi hành vi chức năng; mọi test cũ xanh.

## Phạm vi file
`app/lib/**` (chỉ chỗ liên quan hiệu năng nêu trên), `app/integration_test/**` hoặc `app/test/perf/**`, test tương ứng. Task 035 đang sửa `session_cli_picker.dart`/chỗ tạo session (thư mục) và `core/bridge/**` (lỗi/tài khoản) — giữ thay đổi ở đó gọn để dễ rebase.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo bảng số đo trước/sau (frame > 16ms, frame tệ nhất, số rebuild) và danh sách thay đổi.
