---
id: "191"
title: "Bridge: chế độ bỏ qua quyền cho 4 CLI và session con"
phase: 0
depends: []
model: glm
---
## Mục tiêu
Một công tắc trên bridge "bỏ qua quyền" (mặc định TẮT). Khi BẬT: mọi session do app mở/tiếp quản và mọi session con của chúng (Claude, OpenCode, Antigravity `agy`, Codex) chạy không hỏi xin quyền, tương đương người dùng gõ cờ bypass trên terminal. Khi TẮT: hành vi y hệt hiện tại.

## Phạm vi (file/thư mục được phép sửa)
- `bridge/rc_bridge.py`, `bridge/rcc/**` (chỉ khi cần), `bridge/tests/**`, `bridge/README.md`

Không sửa `app/` (task 192 làm song song).

## Yêu cầu chi tiết

### A. Hợp đồng API (task 192 dùng đúng như sau)
1. `GET /info` thêm trường `"bypassPermissions": <bool>` (có trường = bridge hỗ trợ).
2. `POST /bypass-permissions` body `{"enabled": <bool>}` → `{"enabled": <bool>}`. Sai kiểu → 400 `invalid_request`. Cùng cơ chế xác thực như các route khác.
3. Lưu bền trong thư mục state (file quyền 0600), còn nguyên sau khi bridge khởi động lại, đọc được từ tiến trình `--track-cli` (đọc file, không dùng biến môi trường để tắt/bật có hiệu lực ngay). File thiếu/hỏng = TẮT.

### B. Session bridge điều khiển (khi BẬT)
4. **Claude headless**: thêm `--permission-mode bypassPermissions` (khi uid = 0 và không có `IS_SANDBOX` thì không thêm, vì CLI từ chối chạy). `approve()` trả `allow` cho mọi yêu cầu **trừ câu hỏi** (`permission_is_question` / AskUserQuestion): câu hỏi vẫn hiện thẻ trên app. Phải chạy thử CLI thật (`claude --help`, và một probe `-p` stream-json ngắn nếu đã đăng nhập) để xác nhận AskUserQuestion vẫn đi qua `--permission-prompt-tool` khi ở bypass mode; nếu KHÔNG, bỏ cờ và chỉ dựa vào `approve()` tự allow. Ghi kết quả vào báo cáo.
5. **Antigravity**: nhánh headless thay `--settings {... "request-review"}` bằng `--dangerously-skip-permissions`; `require_safe_permissions` không được chặn khi BẬT. Nhánh ACP: thêm cờ nếu `agy` chấp nhận cờ cùng `acp` (kiểm bằng binary thật), và trong mọi trường hợp `approve_agy` tự chọn `allow_once` (không có thì `allow_always`) cho yêu cầu không phải câu hỏi.
6. **Codex app-server**: `thread/start`, `thread/resume` dùng `approvalPolicy="never"`, `sandbox="danger-full-access"`; `turn/start` dùng `approvalPolicy="never"`, `sandboxPolicy={"type":"dangerFullAccess"}` (đối chiếu `codex app-server generate-json-schema`). `verify_safe` chấp nhận đúng chính sách này khi BẬT, giữ nguyên kiểm tra chặt khi TẮT. Mọi request approval còn đến thì tự chấp nhận (cả `item/permissions/requestApproval`, cả khi `requiresManualApproval`). Nếu `configRequirements` không cho `danger-full-access` hoặc `never`: giữ sandbox giới hạn như hiện tại và chỉ tự chấp nhận request (không làm hỏng việc mở phiên). `config.sandbox_mode = "read-only"` của người dùng bị bypass ghi đè.
7. **OpenCode**: `process_opencode_permission` trả lời `once` cho mọi yêu cầu trừ câu hỏi, không phụ thuộc Auto access/Auto merge/luật; áp dụng cả session con (subagent) và các yêu cầu đang chờ lúc vừa BẬT (quét như `sweep_automation`). Không khởi động lại `opencode serve`, không sửa config opencode của người dùng. Giữ chống gửi trùng hiện có.
8. Khi BẬT, việc tự duyệt ở mục 4–7 bỏ qua Auto access, Auto merge, luật deny/allow của app và lý do "duyệt tay"; vẫn phát `permission.automated` như hiện tại nếu yêu cầu đi qua bridge. Yêu cầu quyền đang chờ (không phải câu hỏi) được duyệt ngay khi BẬT.
9. Đổi công tắc: tiến trình/thread đang RẢNH được đóng hoặc nạp lại để lượt kế tiếp dùng đúng chế độ; lượt đang CHẠY không bị ngắt, chế độ mới áp dụng từ lượt sau (kiểm cả `reusable` runtime của Claude/agy và `codex.loaded`). Đặc biệt sau khi TẮT không được còn lượt mới nào chạy bằng tiến trình bypass cũ.

### C. Session con và mở trên terminal PC (khi BẬT)
10. `track_cli` (wrapper `link-bin`) khi mở session con (có parent) thêm cờ, đúng vị trí cú pháp từng CLI (kiểm bằng `--help` thật):
    - claude: `--dangerously-skip-permissions` (bỏ qua nếu uid 0 không sandbox, hoặc lệnh đã có `--permission-mode`/`--dangerously-skip-permissions`);
    - codex (`exec`, TUI, `resume`): `--dangerously-bypass-approvals-and-sandbox` (bỏ qua nếu lệnh đã có `-a/--ask-for-approval`, `-s/--sandbox` hoặc `--full-auto`);
    - opencode (`run`, TUI): `--auto` (chỉ khi binary hỗ trợ; kiểm `--help`);
    - agy: `--dangerously-skip-permissions`.
    Áp dụng cả đường headless, `rcc` tương tác, `--bg` và resume. KHÔNG thêm cho subcommand quản trị (`auth`, `mcp`, `config`, `agents`, `--version`, `--help`, `login`, `models`, `serve`…). Không thêm trùng cờ; không chèn sau `--`.
11. Không có parent (người dùng tự gõ lệnh trong terminal) → không thêm gì.
12. Route `open-terminal` (claude, antigravity) thêm cờ tương ứng vào `launch_cmd`.

### D. Khác
13. Tăng `VERSION` (1.5.4 → 1.6.0) để app tự nâng bridge; cập nhật test/hằng phụ thuộc version trong `bridge/`.
14. README: mục ngắn mô tả công tắc, hệ quả (không hỏi quyền, không sandbox Codex, lệnh merge/xoá chạy thẳng, áp dụng cho mọi session OpenCode trên server đó) và giới hạn (session con gọi CLI bằng đường dẫn tuyệt đối không qua wrapper thì không được thêm cờ).

## Tiêu chí nghiệm thu (kiểm tra được)
- Test cho: API + lưu bền; mặc định TẮT giữ nguyên argv/params hiện tại (test cũ không bị nới lỏng); argv Claude/agy, params Codex khi BẬT; câu hỏi vẫn chờ người dùng ở Claude/agy/OpenCode; OpenCode tự reply kể cả lệnh merge; track_cli thêm/không thêm cờ cho 4 CLI (gồm subcommand, cờ có sẵn, không parent); bật→tắt thì runtime rảnh bị đóng.
- `python3 -m unittest` cho các test liên quan xanh; `scripts/verify.sh` không đỏ thêm so với `origin/main`.
- Test dùng CLI giả; mọi tiến trình con trong test có timeout và được dọn.

## Ngoài phạm vi
- UI app (task 192).
- Session người dùng tự mở trong terminal; `opencode serve`/config toàn cục của CLI.
