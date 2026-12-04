---
id: "001"
title: Server bootstrap — chạy opencode serve bền vững + công cụ xem sự kiện
phase: 0
depends: []
---
## Mục tiêu
Trên server (Mac này hoặc Linux), `opencode serve` luôn chạy ở `127.0.0.1:4096`, tự khởi động lại, và có công cụ dòng lệnh để xem sự kiện realtime — nền móng cho app (PLAN.md mục 4.2, giai đoạn 0).

## Phạm vi (chỉ được tạo/sửa)
- `server/install.sh`
- `server/uninstall.sh`
- `server/templates/` (file mẫu LaunchAgent / systemd)
- `tools/sse-probe.mjs`
- `server/README.md`

## Yêu cầu chi tiết

### `server/install.sh`
- `#!/usr/bin/env bash`, `set -euo pipefail`, qua shellcheck.
- Tham số: `--port N` (mặc định 4096), `--dry-run` (chỉ in ra những gì sẽ làm và nội dung file sẽ ghi, không thay đổi gì trên máy), `--help`.
- Tìm đường dẫn tuyệt đối của `opencode` qua login shell của người dùng (`"$SHELL" -lc 'command -v opencode'`), vì nvm/brew chỉ có PATH trong login shell. Không tìm thấy → thoát mã 2 với thông báo rõ ràng.
- Kiểm tra cổng đã có opencode chạy chưa: `GET http://127.0.0.1:$PORT/global/health`.
- macOS: ghi LaunchAgent `~/Library/LaunchAgents/dev.remotecli.opencode.plist` chạy `<opencode-abs-path> serve --hostname 127.0.0.1 --port $PORT`, `RunAtLoad` + `KeepAlive`, `WorkingDirectory` = `$HOME`, log vào `~/Library/Logs/remotecli-opencode.log`, PATH trong `EnvironmentVariables` gồm thư mục chứa opencode + PATH chuẩn. Nạp bằng `launchctl bootstrap gui/$(id -u)` (gỡ bản cũ bằng `launchctl bootout` nếu có).
- Linux: ghi `~/.config/systemd/user/remotecli-opencode.service` tương đương, `systemctl --user daemon-reload && systemctl --user enable --now`. Nếu không có systemd user → fallback `nohup … &` và in cảnh báo.
- Ghi file mẫu trong `server/templates/` và điền giá trị bằng thay thế chuỗi đơn giản (không cần công cụ ngoài).
- Thêm alias vào `~/.zshrc` và/hoặc `~/.bashrc` (chỉ file đang tồn tại), bọc giữa dấu mốc `# >>> remote-cli >>>` / `# <<< remote-cli <<<` để chạy lại không bị nhân đôi:
  `alias oc='opencode attach http://127.0.0.1:<PORT>'`
- Sau khi cài: chờ tối đa 15s cho `/global/health` trả 200, in phiên bản opencode và hướng dẫn ngắn.
- Chạy lại nhiều lần phải an toàn (idempotent).

### `server/uninstall.sh`
- Gỡ LaunchAgent/systemd unit và khối alias; hỗ trợ `--dry-run`.

### `tools/sse-probe.mjs`
- Node 20, **không dependency** (dùng `fetch` có sẵn, tự parse SSE).
- `node tools/sse-probe.mjs [--url http://127.0.0.1:4096] [--raw]`
- Kết nối `GET <url>/global/event`, mỗi sự kiện in một dòng: `HH:MM:SS  <type>  <sessionID nếu có>  <tóm tắt ngắn>`
  (ví dụ tóm tắt: tiêu đề session cho `session.created`, trạng thái cho `session.status`, title cho `permission.asked`).
  Lưu ý: payload của `/global/event` có thể bọc sự kiện trong field (vd. `{ directory, payload: { type, properties } }`) — xử lý được cả dạng bọc và không bọc.
- `--raw` in nguyên JSON.
- Mất kết nối → tự kết nối lại sau 2s, in thông báo.
- Bỏ qua `message.part.delta` trừ khi có `--raw` (quá ồn).

### `server/README.md`
- Cách cài, gỡ, xem log, dùng `oc`, dùng `sse-probe`.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh (bash -n + shellcheck).
2. `server/install.sh --dry-run` chạy được trên Mac này, in nội dung plist đúng (đường dẫn opencode tuyệt đối, cổng 4096) và **không** ghi file nào.
3. `server/install.sh --help` và `server/uninstall.sh --dry-run` chạy không lỗi.
4. Khởi động thử `opencode serve --hostname 127.0.0.1 --port 4097` ở nền, chạy `node tools/sse-probe.mjs --url http://127.0.0.1:4097`, tạo một session qua `curl -X POST http://127.0.0.1:4097/session -H 'content-type: application/json' -d '{"title":"probe-test"}'` → probe in một dòng `session.created … probe-test`. Dừng các tiến trình test sau đó. Ghi kết quả vào báo cáo.

## Ngoài phạm vi
- **Không chạy `server/install.sh` thật** (không ghi LaunchAgent, không sửa `~/.zshrc`) — người điều phối sẽ tự chạy sau review.
- Không động vào cấu hình provider (`~/.config/opencode/`).
- Không tạo app Flutter.
