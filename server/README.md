# Bootstrap opencode trên server

Các script hỗ trợ macOS và Linux, không cần sudo. Server chỉ nghe tại
`127.0.0.1`; app truy cập qua SSH tunnel. Cần cài sẵn `opencode` (tìm được trong
login shell `$SHELL -lc 'command -v opencode'`) và `curl`. SSE probe cần Node.js
20 trở lên, không dùng dependency.

## Cài đặt

Chạy từ thư mục gốc repo, xem trước toàn bộ thao tác và nội dung file:

```bash
server/install.sh --help
server/install.sh --dry-run
server/install.sh --port 4097 --dry-run
```

`--dry-run` chỉ đọc môi trường, truy vấn dịch vụ và kiểm tra health; không ghi
file, không nạp/gỡ dịch vụ, không sửa rc hay khởi động server.

Sau khi review, cài với cổng mặc định 4096 hoặc chọn cổng khác:

```bash
server/install.sh
# Hoặc: server/install.sh --port 4097
```

Bộ cài chờ tối đa 15 giây để `GET /global/health` trả HTTP 200, rồi in phiên bản
và lệnh attach. Chạy lại để cập nhật binary (ví dụ sau khi đổi phiên bản nvm),
cổng và alias. Khối alias cũ được thay thế, không nhân đôi; các dòng alias rcc đã
có được giữ nguyên (trừ khi có dấu `~/.local/state/remote-cli/aliases-off`).
Script này không cài rcc và không tự thêm alias rcc; việc bật alias do
`rcc --setup install` (app gọi sau khi đã cài launcher) thực hiện. Chỉ những file
`~/.zshrc` / `~/.bashrc` đang tồn tại mới được sửa.

Nếu cổng đã có một server chạy ngoài dịch vụ của bộ cài, lần cài thật sẽ dừng
với thông báo yêu cầu dừng server đó trước. Bộ cài không chiếm cổng bằng cách
kill một tiến trình không do nó quản lý. Nếu không tìm được binary tuyệt đối
qua login shell, script thoát mã 2.

- **macOS:** LaunchAgent `~/Library/LaunchAgents/dev.remotecli.opencode.plist`,
  `RunAtLoad` và `KeepAlive`, chạy với thư mục làm việc là `$HOME`. Dịch vụ được
  nạp vào `gui/$(id -u)` và tự chạy lại khi lỗi; tự chạy sau khi đăng nhập vào
  phiên GUI. Cần có phiên GUI của người dùng để bootstrap (SSH vào Mac đã đăng
  nhập cũng dùng được).
- **Linux:** systemd user unit
  `~/.config/systemd/user/remotecli-opencode.service`, `Restart=always`.
  Dịch vụ chạy trong vòng đời user manager. Nếu cần chạy từ lúc boot và sau khi
  logout, quản trị viên có thể bật `loginctl enable-linger "$USER"` theo chính
  sách của máy; bộ cài không tự thay đổi thiết lập này.
- **Linux không có systemd user:** fallback `nohup`, cảnh báo rõ khi cài. Log và
  PID nằm tại `~/.local/state/remote-cli/opencode.{log,pid}`. Cách này giữ tiến
  trình khi ngắt SSH nhưng **không tự restart sau lỗi/reboot**; nên dùng systemd
  để đáp ứng yêu cầu chạy bền vững. Chạy lại bộ cài sẽ thay tiến trình fallback
  đã lưu; script gỡ cũng dùng PID này để dừng server.

Template nằm trong `server/templates/`, được điền bằng thay thế chuỗi Bash.
PATH của dịch vụ gồm thư mục chứa binary và các đường dẫn hệ thống/brew, nên
binary cài qua nvm vẫn tìm được Node. Không cần sửa hồ sơ provider để bootstrap.

## Dùng `oc` và xem sự kiện

Mở terminal mới (hoặc `source ~/.zshrc` / `source ~/.bashrc` tương ứng):

```bash
oc
# Tương đương: opencode attach http://127.0.0.1:4096
```

Các session tạo qua `attach` thuộc server chung. Chạy probe từ gốc repo ở một
terminal khác:

```bash
node tools/sse-probe.mjs
node tools/sse-probe.mjs --url http://127.0.0.1:4097
node tools/sse-probe.mjs --raw
```

Probe đọc `/global/event`, xử lý cả `{ directory, payload: { type, properties } }`
và `{ type, properties }`. Mỗi sự kiện có một dòng giờ địa phương, loại sự kiện,
session ID nếu có và tóm tắt (tối đa 120 ký tự), ví dụ:

```text
14:25:01  session.created  ses_…  probe-test
14:25:02  session.status  ses_…  busy
```

Mặc định bỏ qua `message.part.delta`. `--raw` in toàn bộ JSON gốc, gồm cả envelope
và delta. Thông báo kết nối ra stderr, sự kiện ra stdout. Mất kết nối hoặc stream
đóng sẽ kết nối lại sau 2 giây. Nhấn Ctrl-C để dừng. SSE không bảo đảm phát lại
những sự kiện đã mất trong lúc ngắt kết nối.

Có thể tạo session thử, không gọi model:

```bash
curl -X POST http://127.0.0.1:4096/session \
  -H 'content-type: application/json' -d '{"title":"probe-test"}'
```

## Health và log

```bash
curl --noproxy '*' http://127.0.0.1:4096/global/health
```

macOS:

```bash
launchctl print "gui/$(id -u)/dev.remotecli.opencode"
tail -f ~/Library/Logs/remotecli-opencode.log
```

Linux/systemd:

```bash
systemctl --user status remotecli-opencode.service
journalctl --user -u remotecli-opencode.service -f
```

Linux/nohup:

```bash
tail -f ~/.local/state/remote-cli/opencode.log
```

## Gỡ cài đặt

```bash
server/uninstall.sh --dry-run
server/uninstall.sh
```

Script dừng/gỡ LaunchAgent hoặc systemd unit (hoặc dừng PID fallback đã lưu),
xóa khối giữa `# >>> remote-cli >>>` và `# <<< remote-cli <<<` trong các rc hiện
có. Chạy lại khi đã gỡ vẫn an toàn. Nếu dấu mốc alias bị sửa hỏng, script báo lỗi
trước khi thay đổi dịch vụ/file để tránh xóa nhầm cấu hình shell.

Log, binary, hồ sơ provider và dữ liệu/session opencode được giữ lại. Alias đã
nạp trong terminal cũ còn hiệu lực đến khi chạy `unalias oc` hoặc mở shell mới.
