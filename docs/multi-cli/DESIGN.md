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

### Quy ước chi tiết v1 (task 028, xác minh Claude Code 2.1.337)

- Mốc thời gian là chuỗi RFC 3339 UTC. ID session Claude là UUID. Session mới được
  lưu ngay trong metadata của bridge; CLI chỉ khởi chạy khi gửi prompt đầu tiên.
- `POST /sessions` trả HTTP 201. Prompt trả HTTP 202 với
  `{"id","accepted":true,"duplicate":bool}`; interrupt/reply trả `{"ok":true}`.
  ID prompt thuộc từng session, được lưu bền qua restart; gửi lại cùng ID/nội dung
  không thực thi lại, đổi nội dung hoặc model với cùng ID trả 409 `id_conflict`.
  Một session nhận một lượt tại một thời điểm (409 `session_busy` nếu đang chạy).
  Bridge ghi nhận ID trước khi chuyển stdin để bảo đảm không chạy trùng kể cả khi
  crash; retry ID đã nhận không tự chạy lại một lượt có kết quả giao nhận chưa rõ.
- `messages` trả các tin cũ → mới; mặc định `limit=100`, hợp lệ 1–500. `before` là
  ID tin đầu trang trước, loại trừ tin đó. Trang rỗng kết thúc phân trang. Tin user
  gửi từ app giữ ID app; bridge ánh xạ sang UUID trong transcript Claude. Các block
  assistant cùng `message.id` được gộp; `tool_result` cập nhật tool part tương ứng,
  không tạo một tin user rỗng. `input` là JSON object, `output` giữ string/JSON gốc;
  tool status là `started|running|completed|error`.
- `session.created/updated`: `data` là session; `session.status`: `{"status"}`;
  `message.created`: `data` là message; `part.delta`:
  `{"messageId","partId","type":"text|reasoning","delta"}`;
  `part.updated`: `{"messageId","part":{...}}`;
  `message.completed`: `{"messageId","interrupted":bool}`;
  `session.error`: `{"code","message"}`. Mỗi assistant message có một completion;
  trạng thái session `idle` xác nhận cả lượt đã xong.
- `GET /permissions` và `permission.requested.data` dùng
  `{"id","backend","sessionId","tool","input","createdAt","toolUseId"?}`.
  `permission.resolved.data` là `{"id","decision"}`. `once` chỉ duyệt yêu cầu này;
  `always` ghi nhớ đúng tool + input trong session cho tới khi daemon restart.
  MCP trả `{"behavior":"allow","updatedInput":{...}}` hoặc
  `{"behavior":"deny","message":...}` trong text content của tool response.
  Timeout 30 phút, interrupt, CLI thoát hoặc daemon đóng đều reject yêu cầu chờ.
- SSE không replay sự kiện đã lỡ. Sau reconnect, tải lại sessions, permissions,
  lịch sử session đang xem. Client có timeout mở kết nối/nhận header, timeout khi
  không có byte (heartbeat 15 giây giữ luồng sống), huỷ request/socket khi đóng.
  Đọc danh sách/histories cũng thấy các session từ terminal ngoài bridge; SSE chỉ
  phát sinh từ lượt mà bridge quản lý.
- Khảo sát CLI thật: `claude --version` → `2.1.337`, `claude auth status --json`
  có boolean `loggedIn`; cờ `--permission-prompt-tool` được hỗ trợ nhưng ẩn khỏi
  help thông thường. Fixture và smoke dùng `--model haiku`, không bypass quyền.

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
