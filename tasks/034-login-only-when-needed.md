---
id: "034"
title: Chỉ yêu cầu đăng nhập khi CLI thật sự chưa đăng nhập (không hỏi mặc định)
phase: 6
depends: ["029", "030", "031"]
---
## Bối cảnh (người dùng 2026-12-05)
"nếu như claude hoặc antigravity của server chưa đăng nhập thì mới request đăng nhập chứ hay mặc định dùng app thì sẽ request đăng nhập"

Nguyên nhân Claude đã xác định:
- `CliLoginFlow.check()` (`app/lib/core/agents/cli_login.dart` ~dòng 304): mọi kết quả **khác `loggedIn`** — kể cả `unknown` — đều thành `CliLoginPhase.choosing` → hiện bước "Đăng nhập". Lỗi kiểm tra → `failed` cũng chặn người dùng ở bước đăng nhập.
- Antigravity: `agy_login_status` (`bridge/rc_bridge.py`) chỉ đoán từ banner PTY trong 8 giây, regex không khớp → `None` (unknown) → app luôn hỏi đăng nhập dù server đã đăng nhập sẵn.
- Claude: `claude auth status --json` chạy qua `${SHELL} -lc` với timeout 8 giây; đã kiểm chứng nó báo `loggedIn: true` với `ANTHROPIC_API_KEY`, `ANTHROPIC_AUTH_TOKEN` và `env` trong `~/.claude/settings.json`. Nhưng server chậm (lần chạy đầu) dễ quá 8 giây → lỗi → hỏi đăng nhập; biến môi trường chỉ đặt trong `~/.bashrc` (bị bỏ qua với shell không tương tác) không được thấy.

## Yêu cầu
1. **Ba trạng thái, chỉ một trạng thái hỏi**: `loggedIn` → không hiện gì ngoài dấu ✓; `loggedOut` (CLI báo chắc chắn chưa đăng nhập) → hiện bước đăng nhập như 029; `unknown` hoặc kiểm tra lỗi → **không** chặn, không hiện bước đăng nhập; chỉ hiện dòng nhỏ "Chưa xác định trạng thái đăng nhập" với hành động phụ "Kiểm tra lại" / "Đăng nhập". "Mở Chat" và tạo session vẫn dùng được.
2. **Đăng nhập khi cần thật**: khi bridge chạy prompt/tạo session và CLI báo lỗi xác thực (Claude: `authentication_error`/"Please run /login"/401; agy: ACP lỗi auth_required/OAuth URL xuất hiện), bridge trả mã lỗi rõ ràng `auth_required` (event/HTTP) cho backend đó; app hiện thông báo trong chat "Claude Code trên server chưa đăng nhập" + nút "Đăng nhập" mở đúng luồng 029, sau khi xong cho "Gửi lại" (tin nhắn không mất — dùng outbox 026).
3. **Nhận diện Antigravity tốt hơn** (không tốn token, không dùng tài khoản thật của người dùng khi test): coi là đã đăng nhập nếu có `GEMINI_API_KEY`/`GOOGLE_API_KEY`/`GOOGLE_GENAI_USE_VERTEXAI`+ADC trong env của bridge, hoặc có file credential OAuth của agy/gemini trong `~/.gemini/` (khảo sát agy thật trong HOME tạm để xác định tên file sau khi login/đường dẫn; ghi vào DESIGN.md). Thử thêm ACP `initialize` (+ `authMethods`) nếu cho tín hiệu chắc chắn. Không khớp gì → `unknown` (không phải `loggedOut`). Chỉ trả `false` khi có bằng chứng chắc (URL OAuth/"sign in" xuất hiện).
4. **Claude**: timeout kiểm tra 8 → 20 giây; `loggedIn:false` mà `authMethod` khác `none` hoặc có `apiProvider` khác firstParty (Bedrock/Vertex) → coi là đã cấu hình. Không đọc `.bashrc`.
5. Lần kết nối sau: CLI đã từng `loggedIn` trên server đó (nhớ theo server + backend) → không hiện bước đăng nhập trong lúc đang kiểm tra lại (kiểm tra chạy nền; chỉ hiện nếu kết quả mới là `loggedOut`).
6. Không ghi output auth, URL OAuth, key vào log.

## Phạm vi file
`app/lib/core/agents/cli_login.dart`, `app/lib/core/agents/cli_auth_controller.dart`, `app/lib/features/servers/cli_login_steps.dart`, `app/lib/features/servers/connection_screen.dart` (chỉ phần đăng nhập), chat UI chỗ hiển thị lỗi `auth_required` (`app/lib/features/chat/**`, `app/lib/core/bridge/**`), `bridge/rc_bridge.py`, `bridge/tests/**`, `docs/multi-cli/DESIGN.md`, test tương ứng. Task 032/033 đang sửa `features/servers/cli_selection.dart`, `server_profile.dart` và sheet Session mới — tránh đụng.

## Kiểm thử
- Unit Dart: status `unknown` / exception → không ở phase hiện bước đăng nhập; `loggedOut` → hiện; `loggedIn` → ✓.
- Widget: màn kết nối với Claude `unknown` → nút "Mở Chat" bật, không có card đăng nhập chặn.
- Python: `agy_login_status` với env `GEMINI_API_KEY` → True; HOME có file credential giả → True; output không khớp → None; output có URL OAuth → False. Claude status timeout 20s; prompt trả lỗi auth → event `auth_required`.
- Thật (Mac này, HOME tạm, không dùng tài khoản người dùng): `claude auth status` trong HOME trống → loggedOut → hiện bước đăng nhập; với `ANTHROPIC_API_KEY=dummy` → loggedIn.
- Test cũ 029/030/031 xanh.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo bảng trạng thái → hành vi UI và kết quả test.
