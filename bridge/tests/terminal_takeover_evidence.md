# Tiếp quản terminal Claude — task 071 (2026-12-07)

Phạm vi thực thi: worktree `071` trên macOS; toàn bộ fixture HOME, config,
transcript, SQLite và tiến trình CLI giả nằm trong worktree này.

## Kết quả tự động trước phiên tiếp tục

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

## Phiên tiếp tục sau merge (2026-12-07)

- Fetch thành công và hợp nhất `origin/main` tại `3544bd6` (task 085) bằng
  `git merge --no-commit --no-ff origin/main`; không có xung đột. Nội dung tám
  file của task 085 giữ nguyên so với `origin/main`. Merge đang chờ script điều
  phối commit theo `AGENTS.md`.
- Rà lại diff task 071: banner, xác nhận, bảo vệ `terminal_busy`, kiểm tra lại
  trước spawn/nhận prompt, nguồn `app`, không can thiệp tiến trình ngoài và
  hành vi headless/Antigravity/OpenCode đều phù hợp đặc tả.
- Verify lượt đầu sau merge đã tải dependency thành công, format/analyze xanh,
  1.297 Dart qua/2 skip. Python chạy 269 test, đỏ ở hai test retry xác thực:
  `test_auth_rejection_preserves_outbox_id_and_allows_retry_after_login` và
  `test_all_allowed_magic_types_and_auth_retry_with_images`.
- Tái hiện có kiểm soát: sau retry thành công, bộ tự hoàn tất đóng runtime và
  lưu trữ phiên trước khi test quan sát; trạng thái bền vẫn `finished/idle` và
  `archived:true`. Hai test cũ chỉ chờ runtime tồn tại nên timeout 20 giây.
  Sửa test chờ tin đã xác nhận trong lịch sử và phiên đã tự hoàn tất; kiểm tra
  không còn runtime rồi retry cùng ID vẫn trả `duplicate:true`.
- Hai test vừa sửa cùng 11 test tiếp quản HTTP đều xanh: 13 test trong 38,738 s.
  Log: `bridge/tests/.terminal-takeover-targeted-resume.log`.
- Verify kế tiếp qua hai test retry, nhưng phát hiện cùng kiểu đua trong
  `test_credentials_reach_acp_and_headless_and_restart_idle_children`: runtime
  Antigravity đã bị tự hoàn tất trước lúc test đọc credential. Giữ runtime riêng
  cho test này bằng mock `completion_protected`, theo test pipe-reuse kế bên;
  không sửa code/hành vi Antigravity. Test đích xanh trong 9,094 s.
  Log: `bridge/tests/.terminal-takeover-agy-targeted.log`.
- Lượt tiếp theo phát hiện test credential Claude cũng chờ runtime sau khi tự
  hoàn tất. Giữ runtime riêng cho phép kiểm tra đổi credential của cả hai CLI;
  helper `idle()` dùng chung nhận thêm trạng thái bền `finished/idle` khi runtime
  đã đóng, vẫn không nhận phiên mới chưa gửi (`idle`) là lượt đã hoàn tất.
  Test retry xác nhận helper hoạt động cả sau khi runtime bị xoá.
- Nhóm hồi quy cuối xanh 15/15 trong 56,446 s (bốn test từng lỗi và 11 test tiếp
  quản). Log: `bridge/tests/.terminal-takeover-targeted-complete.log`.
- **Kết quả cuối: `scripts/verify.sh` xanh**, mã thoát 0: format 329 file không đổi,
  analyze không có lỗi; 1.297 Dart qua/2 skip; Python chạy 269 test trong 348,084 s,
  4 skip, không lỗi. Đo 10.000 transcript: cold 0,461 s, warm 0,016 s,
  restart 0,441 s. Log: `bridge/tests/.terminal-takeover-validation.log`.
- **Build iOS Simulator xanh**, mã thoát 0:
  `flutter build ios --simulator --debug --no-pub`, Xcode 20,8 s,
  tạo `app/build/ios/iphonesimulator/Runner.app`.
  Log: `bridge/tests/.terminal-takeover-ios-build-resume.log`.
- Smoke sau verify: `python3 bridge/tests/headless_smoke.py` trả
  `{"status":"not_installed"}`. Chưa thể kiểm chứng hai thao tác tiếp quản/chặn
  khi bận với Claude thật trong PATH của môi trường agent.
  Log: `bridge/tests/.terminal-takeover-smoke-resume.log`.
- Các lượt dài chạy nền bằng `nohup`, stdin đóng, log trong worktree; giới hạn
  120 giây của công cụ không ngắt tiến trình kiểm tra.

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
