---
id: "003"
title: Kết nối SSH + host key TOFU + tunnel + bootstrap opencode
phase: 1
depends: ["002"]
---
## Mục tiêu
Chạm vào một server trong danh sách → app SSH vào, xác minh host key, tìm/khởi động `opencode serve`, mở port-forward và gọi được `GET /global/health` qua tunnel. Đây là nền cho lane/chat (PLAN.md mục 4.1, 4.2).

## Phạm vi (chỉ được tạo/sửa)
- `app/` (toàn bộ). Không sửa file ngoài `app/`.

## Dependency được phép thêm
- `dartssh2` (SSH). Không thêm gì khác — HTTP dùng `dart:io` `HttpClient`.

## Yêu cầu chi tiết

### 1. `core/ssh/`
- `SshConnector` (interface, để test được) + impl bằng `dartssh2`:
  - Xác thực: mật khẩu hoặc private key PEM (+ passphrase) từ `ServerSecret` (task 002).
  - `keepAliveInterval` 15s; timeout kết nối 10s.
  - Host key: callback nhận fingerprint **SHA256 base64** (định dạng giống OpenSSH `SHA256:xxxx`).
- `HostKeyPolicy` (logic thuần, có unit test):
  - Profile chưa có `hostKeyFingerprint` → hỏi người dùng (dialog trong app hiện host, loại key, fingerprint; nút "Tin cậy & kết nối" / "Huỷ"); đồng ý → lưu fingerprint vào profile qua `ServerRepository.save`.
  - Đã có và khớp → tiếp tục. Không khớp → **chặn**, báo lỗi rõ "Host key đã thay đổi" kèm fingerprint cũ/mới; có nút "Quên host key" ở màn hình sửa server để xoá fingerprint thủ công.
- `exec(command)` → `{stdout, stderr, exitCode}`.
- `LocalForwarder`: mở `ServerSocket` tại `127.0.0.1:0`, mỗi kết nối vào → `forwardLocal('127.0.0.1', remotePort)` và pipe hai chiều; đóng sạch khi dừng. Trả về cổng local.

### 2. `core/opencode/bootstrap.dart` (logic thuần trên interface exec, có unit test)
Trình tự:
1. Tìm binary opencode, lần lượt (dừng ở cách đầu tiên ra đường dẫn tuyệt đối thực thi được):
   a. `$SHELL -lc 'command -v opencode'`
   b. `$SHELL -lic 'printf "__RC_BEGIN__%s__RC_END__" "$(command -v opencode)"'` rồi **chỉ lấy phần giữa hai dấu mốc** (shell tương tác có thể in mã escape của terminal, ví dụ iTerm `]1337;…`).
   c. Dò đường dẫn quen thuộc: `~/.opencode/bin/opencode`, `~/.nvm/versions/node/*/bin/opencode` (lấy bản mới nhất), `/opt/homebrew/bin/opencode`, `/usr/local/bin/opencode`, `~/.local/bin/opencode`, `~/.bun/bin/opencode`, `$(npm prefix -g)/bin/opencode`.
   Không tìm thấy → trạng thái lỗi `opencodeMissing` ("Server chưa cài opencode") — **không tự cài** (task sau).
2. Kiểm tra server: `curl -s -m 2 http://127.0.0.1:4096/global/health` qua exec. 200 + JSON `healthy:true` → dùng luôn.
3. Chưa chạy → khởi động: `mkdir -p ~/.local/state/remote-cli && cd ~ && PATH="<dir-of-opencode>:$PATH" nohup <opencode> serve --hostname 127.0.0.1 --port 4096 >> ~/.local/state/remote-cli/opencode.log 2>&1 < /dev/null &` rồi poll health tối đa 15s. Hết giờ → lỗi `serverStartFailed` kèm 20 dòng cuối log.
4. Mở `LocalForwarder` tới 4096 → gọi `GET http://127.0.0.1:<localPort>/global/health` bằng `HttpClient` → lấy `version`.
- Cổng remote 4096 là hằng số có thể đổi sau (đặt trong một chỗ).

### 3. `core/opencode/opencode_client.dart`
- Lớp tối thiểu: `baseUrl`, `health()` → `{healthy, version}`. Timeout 5s. (Task sau mở rộng.)

### 4. Quản lý kết nối
- `ConnectionManager` (Riverpod): mỗi server một `ServerConnection` với trạng thái:
  `idle → connecting → verifyingHostKey → locatingOpencode → startingServer → openingTunnel → ready(version, localPort) | failed(error)`.
- `disconnect()` đóng tunnel + SSH. Rời màn hình kết nối không tự ngắt (để task sau dùng lại kết nối).

### 5. UI
- Danh sách server: **chạm → màn hình kết nối**; sửa chuyển sang menu ⋯ / vuốt (giữ xoá như cũ). Mỗi dòng có chấm trạng thái (xám idle, vàng đang kết nối, xanh ready, đỏ lỗi).
- Route mới `/servers/:id` — màn hình kết nối: danh sách bước với icon (đang chạy / xong / lỗi), thông báo lỗi tiếng Việt dễ hiểu (sai mật khẩu, không tới được host, host key đổi, chưa cài opencode, server không khởi động được), nút "Thử lại" và "Ngắt kết nối". Khi ready: hiện "opencode <version> — sẵn sàng" + cổng local (placeholder cho danh sách lane ở task sau).
- Form server: nút "Quên host key" khi profile có fingerprint.

### 6. Test
- Unit: `HostKeyPolicy` (chưa có / khớp / không khớp); bootstrap với fake exec: tìm qua `-lc`, qua `-lic` có escape rác, qua đường dẫn dò, không tìm thấy, server đã chạy, phải khởi động, khởi động hết giờ; parse fingerprint.
- Widget: màn hình kết nối hiển thị đúng các trạng thái và lỗi (dùng fake ConnectionManager).
- **Smoke test thật** `app/tool/ssh_smoke.dart` (chạy bằng `dart run tool/ssh_smoke.dart`, KHÔNG nằm trong `flutter test`): đọc biến môi trường `RC_SSH_HOST`, `RC_SSH_PORT`, `RC_SSH_USER`, `RC_SSH_KEY` (đường dẫn file private key); chạy toàn bộ: SSH → bootstrap → tunnel → health, in từng bước và version. Dùng lại đúng code trong `lib/core/` (không phụ thuộc Flutter UI). Host key: in fingerprint và chấp nhận (chỉ trong smoke test).

## Môi trường test trên máy này
- SSH `localhost:22` đang bật; key test (không passphrase): `~/.ssh/remote_cli_test_ed25519`, user `nguyenduc`.
- opencode đang chạy sẵn ở `127.0.0.1:4096` (LaunchAgent) — đừng dừng nó.
- Lưu ý: qua SSH, `$SHELL -lc 'command -v opencode'` trên máy này trả về **rỗng** (nvm nạp trong .zshrc), còn `-lic` trả đúng đường dẫn nhưng kèm mã escape iTerm — đúng trường hợp mục 2.1b phải xử lý.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `RC_SSH_HOST=localhost RC_SSH_PORT=22 RC_SSH_USER=nguyenduc RC_SSH_KEY=$HOME/.ssh/remote_cli_test_ed25519 dart run tool/ssh_smoke.dart` (trong `app/`) in ra `opencode 1.19.6` qua tunnel. Ghi output vào báo cáo.
3. `flutter build ios --simulator --debug` thành công.
4. Không in/log secret (mật khẩu, nội dung private key) ở bất kỳ đâu.

## Ngoài phạm vi
- Tự cài opencode, đẩy hồ sơ provider (task sau).
- Danh sách lane, SSE, chat.
- Không đọc/sửa `~/.ssh/known_hosts` của hệ thống — fingerprint lưu trong profile của app.
