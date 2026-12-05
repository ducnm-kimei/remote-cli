---
id: "037"
title: Nhiều tài khoản Claude trên một server (CLAUDE_CONFIG_DIR / alias) + danh sách session chịu được hàng nghìn transcript
phase: 6
depends: ["034"]
---
## Bối cảnh (server HP của người dùng, 2026-12-05)
App bật Claude cho HP, rc-bridge chạy, nhưng màn Chat **không có session Claude nào**. Người dùng có 3 alias:
```
claude1='CLAUDE_CONFIG_DIR=$HOME/.claude-acc1 claude'
claude2='CLAUDE_CONFIG_DIR=$HOME/.claude-acc2 claude'
claude3='CLAUDE_CONFIG_DIR=$HOME/.claude-acc3 claude'
```
Số file `*.jsonl` (tính cả subagent): `.claude-acc1` 5226, `.claude-acc2` 995, `.claude-acc3` 1836 (43 đang hoạt động trong 1 giờ), `.claude` 1963 (3 hoạt động). Shell `zsh`, Python 3.12.

Nguyên nhân Claude xác định:
1. `Bridge` chỉ đọc `~/.claude/projects` (`ClaudeFiles(projects or Path.home()/".claude/projects")`) → session của các tài khoản alias không bao giờ thấy.
2. **Không chịu được quy mô**: `ClaudeFiles.sessions()` đọc 64KB đầu + 64KB cuối và `json.loads` từng dòng của **mọi** transcript mỗi lần (cache chỉ trong RAM) → hàng nghìn file = hàng trăm MB đọc + parse. App `RcBridgeClient` timeout 10s → lỗi → 0 session.
3. **App gọi lặp**: với opencode v1, `LanesController._loadSnapshot` gọi `client.sessions(project.worktree)` cho **từng project**; `MultiAgentClient.projects()` sinh 1 project cho mỗi thư mục session bridge, và `BridgeSessionClient.sessions(dir)` / `sessionStatus` mỗi lần tải **toàn bộ** danh sách từ bridge rồi lọc → N thư mục × toàn bộ danh sách. Cũng gây giật UI khi kết nối.

## Yêu cầu
### A. Nhiều tài khoản Claude
1. Bridge phát hiện "tài khoản Claude" = thư mục cấu hình: `~/.claude` (mặc định), `$CLAUDE_CONFIG_DIR` nếu đặt, các thư mục `~/.claude-*`/`~/.claude*` có `projects/` hoặc `.credentials.json`, và alias trong `zsh -ic alias` / `bash -ic alias` dạng `CLAUDE_CONFIG_DIR=… claude` (lấy tên alias làm nhãn: `claude3`). Không chạy alias, chỉ parse; không đọc/ghi secret; bỏ qua mọi biến khác trong alias.
2. Mỗi tài khoản có `id` ổn định (vd hash đường dẫn), `label` (tên alias hoặc tên thư mục), `configDir`, trạng thái đăng nhập + `email/plan` (qua `CLAUDE_CONFIG_DIR=… claude auth status --json`, dùng chung cơ chế 034/035).
3. Session mang `account`; `--resume`, `prompt`, `interrupt`, `messages`, quyền… chạy `claude` với `CLAUDE_CONFIG_DIR` của đúng tài khoản. ID session trong app phải gồm tài khoản để không trùng.
4. App: danh sách Chat hiện nhãn tài khoản cạnh logo Claude (vd "claude3"); bộ lọc theo tài khoản khi có >1; Session mới chọn tài khoản (mặc định tài khoản dùng gần nhất); màn CLI liệt kê các tài khoản với trạng thái đăng nhập, đăng nhập/đổi tài khoản từng cái (luồng 029 với `CLAUDE_CONFIG_DIR`).

### B. Quy mô (mục tiêu: 10.000 transcript)
5. Bridge: liệt kê bằng `os.scandir` + `stat`, sắp theo mtime, **chỉ đọc metadata cho N mục mới nhất** (mặc định 200/tài khoản, `?limit=&before=` để tải thêm); đọc đầu file tối đa 16KB, cuối 16KB cho title/model; cache metadata **bền** trong SQLite theo (path, mtime, size) để khởi động lại vẫn nhanh. Hỗ trợ `?directory=` lọc phía server.
6. Session có mtime < 2 phút hoặc có tiến trình `claude` của user đang mở file đó (nếu xác định rẻ, vd `/proc/*/cmdline` chứa id) → `status: "active"`; app hiện chấm "Đang chạy ở terminal" (không gửi tin vào session active khi chưa xác nhận: hỏi "Session đang chạy ở terminal — vẫn gửi?").
7. App: mỗi lần refresh chỉ **một** request danh sách cho mỗi backend (cache trong `BridgeSessionClient` theo vòng refresh; `sessions(dir)`/`sessionStatus` lọc từ cache); `projects()` không gây N request. Timeout danh sách phù hợp (vd 30s) và lỗi bridge hiện rõ thay vì danh sách trống im lặng. "Tải thêm" ở cuối danh sách cho Claude.
8. Đo: script/test tạo 10.000 transcript giả (kích thước đa dạng, có file vài MB) trong 4 config dir → `/sessions` lần đầu < 5s, lần sau (cache) < 1s trên máy dev; app refresh gọi bridge đúng 1 lần/backend. Ghi số đo vào báo cáo.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/core/bridge/**`, `app/lib/core/agents/**`, `app/lib/features/lanes/**`, `app/lib/features/servers/cli_*.dart`, `server_cli_settings.dart`, `docs/multi-cli/DESIGN.md`, test tương ứng. Task 035 (tài khoản/lỗi thật/thư mục session) và 036 (hiệu năng UI) đang chạy song song và sửa một phần các file này — rebase cẩn thận, giữ tính năng của cả hai.

## Kiểm thử
- Python: 4 config dir giả + alias zsh giả → `/info` liệt kê 4 tài khoản đúng nhãn; session mang account; prompt/resume dùng đúng `CLAUDE_CONFIG_DIR` (fake claude ghi lại env); không đọc biến KEY/TOKEN trong alias.
- Python: quy mô 10k như mục 8; cache SQLite sống qua restart.
- Dart: refresh với 300 thư mục → bridge `/sessions` gọi 1 lần; nhãn tài khoản và bộ lọc; session active hỏi xác nhận trước khi gửi.
- Test cũ xanh.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo số đo và luồng nhiều tài khoản.
