# Tiếp quản terminal Claude — task 071 (2026-12-07)

Phạm vi thực thi: worktree `071` trên macOS; toàn bộ fixture HOME, config,
transcript, SQLite và tiến trình CLI giả nằm trong worktree này.

## Kết quả tự động

- Python `test_terminal_takeover.py` kiểm tra qua HTTP: terminal nghỉ thiếu
  `confirmActive` → 409 `session_active`; xác nhận → nhận prompt, spawn bằng
  `--resume` đúng UUID và nhận tin assistant. `origin` chuyển sang `app`,
  `liveOnTerminal`/`liveKind` tắt khi không còn tiến trình ngoài được nhận diện.
- `busy`/`running`/`waiting`, job đang chờ, hoặc transcript vừa ghi đều trả
  409 `terminal_busy` dù đã xác nhận. Không tạo runtime, không ghi prompt vào
  SQLite. Trạng thái đổi sau snapshot hoặc trong lúc kiểm tra backend/transcript
  cũng bị chặn trước spawn. Retry của prompt đã nhận vẫn idempotent.
- Kiểm thử cấm `os.kill` trong luồng tiếp quản và xác minh interrupt chỉ dừng
  runtime do bridge sở hữu. Headless giữ nguyên xác nhận workflow.
- Dart kiểm tra banner nghỉ/bận, ô nhập vẫn dùng được, xác nhận/từ chối qua
  hộp thoại thật, không hỏi xác nhận khi biết terminal bận, lỗi `terminal_busy`
  giữ nội dung trong outbox bền và hiển thị tiếng Việt. Sự kiện session cập nhật
  tắt metadata terminal; banner và hộp xác nhận workflow giữ nguyên.
- Nhóm Dart liên quan: 62 test qua; `flutter analyze` không có lỗi.
- `scripts/verify.sh`: **xanh** sau khi cập nhật fixture hoàn tất phiên theo
  khoảng bảo vệ 10 giây (lượt đầu đỏ tại hai subtest Darwin/Linux). Lượt cuối
  qua kiểm tra shell/format/analyze, 1.151 Dart qua/2 skip và 200 Python/4 skip.
  Bài 10.000 transcript: cold 0,408 s, snapshot 0,015 s, restart 0,405 s.
- `flutter build ios --simulator --debug --no-pub`: thành công;
  Xcode 45,0 giây, tạo `app/build/ios/iphonesimulator/Runner.app`.

## Kiểm chứng Claude thật trên Mac

`command -v claude` không tìm thấy executable trong PATH của môi trường agent.
Smoke CLI sau verify (`python3 bridge/tests/headless_smoke.py`) trả
`{"status":"not_installed"}`.
Vì vậy chưa mở được terminal Claude thật để kiểm tra hai thao tác gửi từ app
khi nghỉ và khi đang trả lời. Không ghi nhận hai thao tác này là đã đạt với
Claude thật. Kiểm thử HTTP/UI phía trên sử dụng CLI fixture, không gọi model.

## Quyết định triển khai

- Chặn bận và hộp thoại tiếp quản mới chỉ áp dụng cho Claude. Antigravity và
  OpenCode giữ luồng gửi/xác nhận hiện có vì `liveOnTerminal` của chúng chưa
  cung cấp tín hiệu nghỉ/bận đáng tin tương đương sổ trạng thái Claude.
- Khoảng transcript đang ghi là 10 giây dựa trên mtime file, kể cả khi vừa có
  kết quả cuối. Terminal có thể cần chờ hết khoảng này trước khi tiếp quản.
- Không đồng bộ ngược tin app vào bộ nhớ terminal cũ; hộp thoại đã giải thích
  nguy cơ lệch trạng thái.
