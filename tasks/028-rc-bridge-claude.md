---
id: "028"
title: rc-bridge trên server (Python) + adapter Claude Code + client Dart cho bridge
phase: 6
depends: []
---
## Bối cảnh
Xem **`docs/multi-cli/DESIGN.md`** (kiến trúc + giao thức rc-bridge v1 — đây là hợp đồng, không tự đổi; cần đổi thì cập nhật DESIGN.md và ghi trong báo cáo). Claude Code không có server như opencode, nên cần daemon trên server giữ tiến trình `claude` sống và phơi API HTTP/SSE thống nhất.

## Yêu cầu
1. **`bridge/rc_bridge.py`** (repo root, mới): Python ≥ 3.8, **chỉ thư viện chuẩn**, một file (cộng tối đa file MCP helper nếu cần). `ThreadingHTTPServer` trên `127.0.0.1:<port>` (mặc định 4097), Basic auth user `rc`, mật khẩu đọc từ **stdin** dòng đầu khi khởi động (không qua argv/env lộ trên `ps`). Ghi log `~/.local/state/remote-cli/bridge.log` (quyền 600, không ghi nội dung prompt hay secret). Lệnh `--version`, `--self-test`.
2. Cài đặt đầy đủ giao thức v1 trong DESIGN.md cho backend `claude`:
   - Phát hiện binary (`command -v claude`, `~/.local/bin/claude`, `~/.claude/local/claude`), phiên bản, trạng thái đăng nhập (`claude auth status` hoặc lệnh tương đương — kiểm tra `claude --help` thật).
   - Danh sách session từ `~/.claude/projects/**.jsonl` (tiêu đề = summary/tin user đầu, directory = cwd ghi trong file, updatedAt = mtime); đọc lười, file lớn chỉ đọc phần cần.
   - Lịch sử chuẩn hoá từ jsonl (text, thinking→reasoning, tool_use/tool_result → part tool có input/output/status).
   - Gửi: tiến trình `claude -p --input-format stream-json --output-format stream-json --include-partial-messages --verbose (--resume <id> | --session-id <uuid>)` mỗi session đang hoạt động, cwd = directory; ghi user message stream-json vào stdin; parse stdout → sự kiện SSE chuẩn hoá; idempotent theo `id`; tiến trình rảnh 10 phút → đóng.
   - Dừng: SIGINT tiến trình của session; trạng thái → idle.
   - Quyền: `--permission-prompt-tool` + `--mcp-config` trỏ MCP stdio server do bridge cung cấp; yêu cầu → `permission.requested` → chờ `/permissions/{id}/reply` → trả quyết định cho Claude. Timeout chờ (30 phút) → reject.
3. **Client Dart** `app/lib/core/bridge/`: `RcBridgeClient` (Basic auth, SSE `/events` với timeout/đóng request như task 020), model chuẩn hoá; **bootstrap**: upload `rc_bridge.py` qua SSH (so checksum, chỉ ghi khi khác), kiểm tra `python3 --version` ≥ 3.8 (thiếu → lỗi rõ), khởi động bằng `nohup python3 rc_bridge.py --port 4097` với mật khẩu qua stdin (mật khẩu riêng mỗi server trong secure storage như opencode v2), health `/info`, khởi động lại an toàn (chỉ dừng tiến trình có lệnh `python3 … rc_bridge.py`), tunnel 4097. Chưa nối vào UI (task 031).
4. Không chạm luồng opencode.

## Phạm vi file
`bridge/**`, `app/lib/core/bridge/**`, `app/assets/bridge/` (nếu đóng gói script vào app — script phải là cùng một file với `bridge/rc_bridge.py`, có test kiểm tra trùng khớp), `app/pubspec.yaml` (chỉ khai báo asset), test Dart + `bridge/tests/` (unittest stdlib), `scripts/verify.sh` (thêm chạy `python3 -m unittest discover bridge/tests` — được phép sửa đúng dòng này), `docs/multi-cli/DESIGN.md`.

## Kiểm thử
- Python unittest với **claude giả** (script fake in stream-json mẫu, đọc stdin) — mọi endpoint, SSE, idempotent, interrupt, luồng quyền qua MCP, auth 401, mật khẩu không xuất hiện trong log.
- Fixture jsonl và stream-json **thu từ Claude Code thật** trên máy dev (`claude` 2.x có sẵn, đã đăng nhập): một lượt ngắn trong thư mục tạm với `--model haiku`, prompt tối thiểu (vd "trả lời: pong", và một lượt gọi tool đọc file nhỏ) — rà bỏ thông tin cá nhân/đường dẫn home (thay `/home/user`), không lưu token. Tối đa vài lượt chạy để tiết kiệm quota người dùng.
- Dart: client với fake HTTP/SSE; bootstrap với fake SSH (upload theo checksum, python thiếu, restart an toàn).
- Smoke tích hợp có điều kiện (`RC_BRIDGE_SMOKE=1`): chạy bridge cục bộ với claude thật, tạo session → gửi "pong" → thấy text delta + completed → dừng. Ghi output vào báo cáo.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh (gồm unittest bridge). 2. `flutter build ios --simulator --debug` OK. 3. Smoke bridge + claude thật chạy xanh (báo cáo kèm output).
