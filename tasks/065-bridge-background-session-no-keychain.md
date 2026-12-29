---
id: "065"
title: Claude chạy từ app không dùng được git/gh (không đọc được keychain) — bridge khởi động qua SSH nằm ngoài phiên Aqua
phase: 6
depends: []
---
## Bối cảnh (người dùng 2026-12-06)
Khi điều phối từ app (Claude Code chạy qua rc-bridge), `scripts/oc-task.sh` dừng ngay ở `git fetch` với `fatal: could not read Username for 'https://github.com': Device not configured`; `gh auth status` báo "token invalid". Cùng token/script chạy tốt ở terminal trên máy (Claude Code CLI). `.runs/050`, `.runs/051` có đúng lỗi này.

## Nguyên nhân đã xác minh (không phải do workflow, không phải token hết hạn)
- App khởi động bridge qua SSH: `app/lib/core/bridge/bootstrap.dart` `startCommand` = `nohup python3 rc_bridge.py --port 4097 ... &`. Tiến trình sinh từ phiên SSH nằm trong launchd session **Background**, không phải **Aqua**. Claude, rồi Bash tool, rồi `git`/`gh` đều là con cháu của nó (`bridge/rc_bridge.py` ~3685 `Popen(..., start_new_session=True)` — `setsid` không đổi security session của macOS).
- `gh` lưu token trong macOS keychain (keyring) và `git` dùng `!gh auth git-credential`. Trong phiên Background keychain không dùng được.
- Tái hiện (2026-12-06, job cron, cũng ngoài Aqua; cùng máy, cùng token đang tốt ở terminal):
  ```
  managername: Background
  security show-keychain-info login.keychain-db → "User interaction is not allowed."
  gh auth status → "The token in default is invalid."
  gh auth token → FAIL;  gh auth git-credential get → (rỗng)
  git fetch → "fatal: could not read Username ... terminal prompts disabled"
  ```
  Ở terminal (Aqua) cả bốn đều thành công.
- Tiến trình `opencode` không bị vì chạy bằng LaunchAgent `dev.remotecli.opencode` (gui domain = Aqua).
- Chỉ ảnh hưởng máy macOS. Linux không dùng keychain.

## Mục tiêu
Claude/Antigravity chạy từ app trên máy macOS dùng được `git`/`gh` y như ở terminal, mà **không đưa secret vào repo, log, file cấu hình của app hay biến môi trường do app đặt**.

## Yêu cầu
1. **Chạy bridge trong phiên Aqua trên macOS.** Trong `bootstrap.dart` (`startCommand`, và đường dừng/khởi động lại `stopListenerCommand`): nếu `uname` = Darwin, cài/ghi LaunchAgent `~/Library/LaunchAgents/dev.remotecli.bridge.plist` (quyền 0600, ghi nguyên tử, `RunAtLoad`, **không** `KeepAlive` mù quáng — dùng `KeepAlive` kiểu `SuccessfulExit=false` hoặc giữ cơ chế watchdog hiện có, tránh vòng lặp khởi động lại khi cổng bận), rồi `launchctl bootstrap gui/$(id -u) <plist>` (hoặc `kickstart -k` nếu đã nạp). Mẫu tham khảo: cách opencode đã dùng `gui/$(id -u)/dev.remotecli.opencode` (`app/lib/core/opencode/bootstrap.dart` ~158). PATH/HOME trong plist lấy từ login shell hiện tại như `_login()` đang làm. Linux giữ nguyên `nohup`.
2. **Xác minh bridge thực sự ở Aqua** sau khi khởi động: bridge tự đo `launchctl managername` (macOS) lúc start, đưa `{"session": "Aqua"|"Background"|…, "keychain": true|false}` vào `/info` (kiểm `security show-keychain-info ~/Library/Keychains/login.keychain-db` thành công; không đọc/in nội dung keychain). Không được log token.
3. **Fallback an toàn khi không vào được Aqua** (máy chưa có người đăng nhập GUI, `launchctl bootstrap gui/…` lỗi): vẫn khởi động bằng `nohup` như cũ, nhưng `/info` báo `keychain:false`; app hiện cảnh báo rõ trong màn hình server/chat: "Bridge đang chạy ngoài phiên đăng nhập của macOS nên git/gh không đọc được token — hãy đăng nhập macOS trên máy này rồi bấm Khởi động lại bridge" (tiếng Việt, có nút khởi động lại). Không cố gắng tự nhúng token.
4. **Di trú:** bridge cũ chạy bằng `nohup` (như pid hiện tại) phải được thay bằng bản LaunchAgent khi app kết nối lần kế tiếp (dừng bằng `--stop-listener` có sẵn rồi bootstrap; không giết tiến trình lạ ở cổng 4097; giữ nguyên cơ chế kiểm tra lệnh trước khi kill). Phiên đang `busy` phải được xử lý theo hành vi hiện tại của việc restart bridge (xem task 062), không mất tin nhắn.
5. **Workflow báo lỗi rõ hơn** (`scripts/lib.sh`, `scripts/oc-task.sh`, `scripts/ship.sh`): thêm `preflight_git_auth` chạy trước `git fetch`/`gh pr`: `GIT_TERMINAL_PROMPT=0 git ls-remote --exit-code origin HEAD` — nếu lỗi thì `die` với thông điệp: "Không xác thực được với GitHub (thường do chạy ngoài phiên Aqua của macOS hoặc token hết hạn). Chạy `gh auth status`; nếu từ app thì khởi động lại bridge." Không in token, không đổi hành vi khi thành công. Đặt `export GIT_TERMINAL_PROMPT=0` trong `lib.sh`.
6. Cập nhật `bridge/README.md` (mục khởi động & keychain) và `docs/multi-cli/DESIGN.md` một đoạn ngắn về LaunchAgent và giới hạn.

## Phạm vi file
`app/lib/core/bridge/bootstrap.dart`, `app/lib/features/**` (chỉ phần cảnh báo/nút khởi động lại), `bridge/rc_bridge.py` (chỉ `/info` + đo session), `bridge/tests/**`, `app/test/**`, `scripts/lib.sh`, `scripts/oc-task.sh`, `scripts/ship.sh`, `bridge/README.md`, `docs/multi-cli/DESIGN.md`.

## Kiểm thử
- Dart: `startCommand` trên Darwin sinh plist đúng (nhãn, đường dẫn bridge, quyền, không chứa secret) và gọi `launchctl bootstrap gui/…`; trên Linux vẫn `nohup`; plist/lệnh được quote an toàn với HOME có khoảng trắng.
- Python: `/info` có `session`/`keychain`; giả `launchctl`/`security` trả lỗi ⇒ `keychain:false`, không ném lỗi, không log nội dung nhạy cảm.
- Shell: `preflight_git_auth` giả `git` lỗi ⇒ `die` với thông điệp đúng; thành công ⇒ không in gì.
- Dart: cảnh báo hiện khi `keychain:false`, ẩn khi `true`/server cũ không có trường.
- **Thủ công trên máy thật (người dùng/Claude, không phải opencode):** sau khi merge, khởi động lại bridge từ app, trong phiên Claude từ app chạy `launchctl managername` (phải là `Aqua`) và `gh auth status` (đăng nhập hợp lệ), rồi `scripts/oc-task.sh` qua được bước `git fetch`.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. Trên macOS, bridge do app khởi động có `launchctl managername` = `Aqua` và `gh auth status`/`git fetch` chạy được từ phiên Claude trong app. 3. Khi không vào được Aqua, app cảnh báo rõ thay vì để lỗi `Device not configured` khó hiểu. 4. Không secret nào được ghi vào plist, log, `/info` hay repo. 5. Linux không đổi hành vi.

## Ngoài phạm vi
- Mở khoá keychain bằng mật khẩu, lưu token GitHub vào app/bridge, hay chuyển `gh` sang lưu token dạng file (`GH_TOKEN`/hosts.yml plaintext).
- Đổi cách opencode được khởi động (đã dùng LaunchAgent).
