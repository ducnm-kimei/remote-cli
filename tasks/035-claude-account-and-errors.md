---
id: "035"
title: Hiện đúng tài khoản Claude đang dùng trên server, đổi tài khoản, báo lỗi thật (hết hạn mức) thay vì lỗi chung
phase: 6
depends: ["034"]
---
## Bối cảnh (người dùng 2026-12-05, server = máy Mac của họ qua SSH)
App gửi tin vào session Claude → "Claude Code không hoàn thành lượt chạy." Người dùng: "phiên claude trên mac đang đăng nhập 1 account khác, tại sao phiên ở app lại gọi vào account cũ?"

Claude đã xác định:
- Transcript của session app tạo có dòng assistant `isApiErrorMessage`, `error: rate_limit`, text "You've hit your weekly limit · resets 6am (Asia/Saigon)". Bridge (`ClaudeProcess`, `kind == "result"` ~`rc_bridge.py:1530`) nuốt text này, chỉ báo `claude_error` chung.
- **macOS + SSH**: Claude Code trên Mac lưu OAuth trong Keychain (`Claude Code-credentials`); phiên SSH không mở được Keychain nên CLI dùng file `~/.claude/.credentials.json`. Hai nơi có thể là **hai tài khoản khác nhau** (ở máy người dùng: Keychain = Max, file = Pro cũ đã hết hạn mức). `claude auth status --json` chạy qua SSH cho biết đúng tài khoản mà bridge dùng (có `email`, `subscriptionType`, `orgName`).
- Session tạo từ app có thư mục `/` (thư mục làm việc của daemon), transcript nằm ở `~/.claude/projects/-/`.

## Yêu cầu
1. **Lỗi thật**: bridge lấy thông điệp lỗi từ dòng assistant `isApiErrorMessage`/`error` hoặc `result.result` của lượt đó; event lỗi có `code` cụ thể (`rate_limited` khi `error == "rate_limit"`, `auth_required` như 034, `overloaded`, còn lại `claude_error`) và `message` = text CLI (đã cắt ≤300 ký tự, che token/URL nhạy cảm như 029). App hiện đúng câu đó trong chat (vd "Claude: đã hết hạn mức tuần · reset 6am"), `rate_limited` không đánh dấu tin là lỗi mất — tin ở trạng thái "Gửi lại" được.
2. **Tài khoản đang dùng**: `--auth-action status` và `/info` trả thêm `account: {email, plan, org}` (chỉ khi CLI cung cấp; không token). App hiện ở bước CLI/Cài đặt server: "Claude Code · email · Pro/Max". Không ghi email vào log.
3. **Đổi tài khoản**: nút "Đổi tài khoản" cho Claude → chạy `claude auth logout` rồi luồng đăng nhập 029 (PTY, URL, dán mã) → kiểm tra lại, hiện tài khoản mới. Có xác nhận trước khi đăng xuất.
4. **macOS**: khi server là macOS (`uname`), dưới dòng tài khoản hiện gợi ý ngắn: "Qua SSH, Claude dùng tài khoản trong ~/.claude/.credentials.json — có thể khác tài khoản trong Terminal trên Mac. Dùng 'Đổi tài khoản' để chọn đúng." Ghi cơ chế này vào `docs/multi-cli/DESIGN.md`.
5. **Thư mục session mới**: không để `/`. Sheet Session mới cho Claude/Antigravity chọn thư mục (mặc định `$HOME` của server, gợi ý các thư mục đã có session gần đây từ danh sách bridge); bridge từ chối thư mục không tồn tại với lỗi rõ ràng.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/core/bridge/**`, `app/lib/core/agents/**`, `app/lib/features/chat/**` (chỉ hiển thị lỗi), `app/lib/features/servers/cli_*.dart`, `app/lib/features/servers/server_cli_settings.dart`, `app/lib/features/lanes/session_cli_picker.dart` + chỗ tạo session trong `global_lanes_screen.dart`, `docs/multi-cli/DESIGN.md`, test tương ứng.

## Kiểm thử
- Python: fake claude phát assistant `isApiErrorMessage` rate_limit + result is_error → event `rate_limited` với message đúng; không có text → `claude_error`. `status` trả account từ JSON giả; không lộ token.
- Dart: chat hiện câu lỗi thật, tin "Gửi lại" được; màn CLI hiện email + plan; "Đổi tài khoản" gọi logout rồi mở luồng đăng nhập (fake SSH).
- Session mới mặc định thư mục `$HOME`, không phải `/`.
- Thật (không dùng tài khoản người dùng): `claude auth status --json` trong HOME tạm → loggedOut, không account.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo.
