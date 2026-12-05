# Đa CLI: opencode + Claude Code + Antigravity (thiết kế, 2026-12-05)

## Mục tiêu (người dùng)
- Sau khi SSH thành công, người dùng **chọn CLI** sẽ dùng trên server (opencode / Claude Code / Antigravity, chọn nhiều được). CLI chưa có → app tự cài. Chưa đăng nhập → đăng nhập **ngay trên màn kết nối**. Lần sau đã có → kết nối tự động như bình thường.
- Màn Chat hiện **session của mọi CLI** trên server trong một danh sách, mỗi session có logo CLI ở đầu; mở session nào thì điều khiển trực tiếp session đó (đọc lịch sử, gửi, dừng, duyệt quyền).

## Kiến trúc
```
App ──SSH tunnel──► opencode serve :4096        (giữ nguyên: v1/v2 client hiện có)
    └─SSH tunnel──► rc-bridge     :4097          (mới) ──► claude -p (stream-json, --resume)
                                                       └─► agy -p (json)
```
- opencode có server riêng nên app nói chuyện trực tiếp như hiện nay.
- Claude Code và Antigravity **không có server**: app cài một daemon nhỏ **rc-bridge** lên server (một file Python 3 chỉ dùng thư viện chuẩn, Python ≥ 3.8, `~/.local/share/remote-cli/bridge/rc_bridge.py`), chạy nền như `opencode serve`, giữ tiến trình CLI sống khi điện thoại ngắt kết nối/vào nền. Không có `python3` → báo lỗi rõ, gợi ý cài.
- Xác thực bridge giống opencode v2: HTTP Basic user `rc`, mật khẩu riêng mỗi server (secure storage), truyền vào daemon qua **stdin**, chỉ nghe `127.0.0.1:4097`.
- Trong app: một giao diện `AgentBackend` chung (`opencode`, `claude`, `antigravity`). `Lane` có thêm trường `backend`; danh sách lane gộp session của mọi backend đang bật trên server.

## Giao thức rc-bridge (v1) — nguồn sự thật cho task 028/030/031
Mọi response JSON; lỗi `{"error":{"code","message"}}`.
| Method | Path | Mô tả |
|---|---|---|
| GET | `/info` | `{"version","pid","backends":[{"id":"claude","installed":bool,"version":str?,"loggedIn":bool?,"binary":str?}]}` |
| GET | `/sessions?backend=` | `[{"id","backend","title","directory","createdAt","updatedAt","status":"idle|busy|error","model"?}]` |
| POST | `/sessions` | `{"backend","directory","model"?,"title"?}` → session |
| GET | `/sessions/{id}/messages?limit=&before=` | lịch sử chuẩn hoá: `[{"id","role":"user|assistant","createdAt","parts":[{"id","type":"text|reasoning|tool","text"?,"tool"?,"input"?,"output"?,"status"?}]}]` |
| POST | `/sessions/{id}/prompt` | `{"id","text","model"?}` — `id` idempotent (gửi lại cùng id không tạo tin trùng) |
| POST | `/sessions/{id}/interrupt` | dừng lượt đang chạy |
| GET | `/permissions` | yêu cầu quyền đang chờ |
| POST | `/permissions/{id}/reply` | `{"decision":"once|always|reject","message"?}` |
| GET | `/events` | SSE, mỗi dòng `data: {"id","type","backend","sessionId","at","data":{...}}`; heartbeat `: hb` mỗi 15s. Loại: `session.created/updated/status`, `message.created`, `part.delta` (text/reasoning), `part.updated` (tool started/running/completed/error), `permission.requested/resolved`, `message.completed`, `session.error` |

Ánh xạ Claude Code (`claude` ≥ 2.x):
- Session = session Claude (`~/.claude/projects/<cwd-slug>/<session-id>.jsonl`). Danh sách/lịch sử đọc từ các file jsonl (đọc lười, theo mtime; không tải toàn bộ file lớn).
- Gửi: giữ một tiến trình `claude -p --input-format stream-json --output-format stream-json --include-partial-messages --verbose --resume <id>` mỗi session đang hoạt động (session mới: `--session-id <uuid>`), cwd = directory; ghi user message dạng stream-json vào stdin; parse stdout → sự kiện chuẩn hoá. Tiến trình rảnh > 10 phút thì đóng; gửi tiếp thì `--resume` lại.
- Dừng: gửi tín hiệu interrupt (SIGINT) cho tiến trình của session.
- Quyền: `--permission-prompt-tool mcp__rcbridge__approve` + `--mcp-config` trỏ tới MCP stdio server nhỏ do chính bridge cung cấp; tool đó gọi ngược về bridge (Unix socket) và chờ quyết định từ app (`permission.requested`).
- Đăng nhập: `claude auth status` (hoặc tương đương) để biết đã đăng nhập; đăng nhập tương tác qua PTY (task 029) hoặc `claude setup-token`.

Ánh xạ Antigravity (`agy`, cài: `curl -fsSL https://antigravity.google/cli/install.sh | bash`, binary `~/.local/bin/agy`):
- Có chế độ headless `agy -p "<prompt>" --output-format json`; cần đăng nhập tương tác **một lần** trước (credential được cache); headless cần luật quyền tường minh. Task 030 khảo sát CLI thật (session lưu ở đâu, resume, stream) và ghi bổ sung vào file này trước khi code; tính năng không có thì ẩn trên UI.

## Cài đặt CLI (chạy qua SSH, có tiến trình hiển thị)
| CLI | Kiểm tra | Cài |
|---|---|---|
| opencode | luồng hiện có | luồng hiện có |
| Claude Code | `command -v claude` + các đường dẫn phổ biến (`~/.local/bin/claude`, `~/.claude/local/claude`) | `curl -fsSL https://claude.ai/install.sh \| bash` |
| Antigravity | `command -v agy`, `~/.local/bin/agy` | `curl -fsSL https://antigravity.google/cli/install.sh \| bash` |

## Thứ tự task
- **027** Khung đa CLI trong app: chọn CLI sau SSH, phát hiện/cài, nhớ lựa chọn, `Lane.backend` + logo, danh sách gộp (opencode là backend đầu tiên). depends 025, 026.
- **028** rc-bridge (Python) + adapter Claude Code + client Dart cho bridge. Độc lập (thư mục mới).
- **029** Đăng nhập tương tác trên màn kết nối (PTY qua SSH, bắt URL, ô nhập code) cho claude/agy/opencode auth. depends 027.
- **030** Adapter Antigravity trong bridge. depends 028.
- **031** Nối UI: lane Claude/Antigravity trong danh sách + chat (timeline 024, quyền, dừng, outbox 026) qua bridge. depends 027, 028.
