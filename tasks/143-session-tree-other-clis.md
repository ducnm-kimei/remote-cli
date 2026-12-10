---
id: "143"
title: Truy vết cha con khi Codex, OpenCode, Antigravity tham gia
phase: 5
depends: ["140"]
---
## Mục tiêu
Cây phiên của task 140 phủ cả quan hệ mà `derived-from` không ghi: người mở là Codex/OpenCode/Antigravity, và phiên được mở là CLI khác Claude.

## Đã đo bằng phiên thật trên macOS (Claude 2.1.341, Codex 0.161.0, OpenCode 1.19.6, Antigravity 1.5.25)
Tiến trình con trực tiếp, 12/12 cặp đúng:

| CLI | Cha: biến trong môi trường tiến trình con | Id của phiên con |
|---|---|---|
| Claude | `CLAUDE_CODE_SESSION_ID` | `sessions/<pid>.json` |
| Codex | `CODEX_THREAD_ID` | file `rollout-*.jsonl` tiến trình đang mở |
| OpenCode | `OPENCODE_PID` (pid người mở), hoặc `RC_OPENER` nếu có plugin `shell.env` | file stdout của `opencode run` chứa `sessionID`, hoặc plugin `chat.message` |
| Antigravity | `ANTIGRAVITY_CONVERSATION_ID` | file hội thoại tiến trình đang mở |

- **Không bao giờ đọc môi trường của phiên Claude `--bg`**: đó là môi trường của người khởi động daemon (đã đo: gán nhầm cha).
- Lệnh con của phiên `--bg` có thể mang biến cũ của CLI khác: chọn biến theo CLI **gần nhất** trong cây tiến trình; cây đứt mà có nhiều biến thì không đoán.
- `claude --bg` do Codex/OpenCode mở: không có nguồn đáng tin, để ở gốc.
- Full OpenCode (`opencode run --pure`, không nạp plugin): leader → task chỉ còn `OPENCODE_PID` (cây đứt), task → phase chỉ còn cây tiến trình (biến bị xóa). Phải ghi `pid → sessionID` khi tiến trình còn sống.
- Chưa đo: Linux (`/proc/<pid>/environ`, `fd`), `bwrap --unshare-pid`, phiên chạy trong server dùng chung (OpenCode server, Codex app-server).

## Đã được phép (người dùng, 2026-12-10)
Bridge được đọc môi trường của tiến trình CLI con để lấy id phiên, trong giới hạn của yêu cầu 1.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/*`, `bridge/README.md`.

## Yêu cầu chi tiết
1. Chỉ đọc môi trường của **tiến trình CLI con trực tiếp**, chỉ lấy đúng các biến trong bảng; không giữ, không log phần còn lại. Sửa chú thích quy tắc cũ cho khớp.
2. Ghi cạnh vào `SessionLinks` khi đủ cả cha lẫn con; thiếu một bên thì không đoán theo thư mục hay thời gian.
3. Plugin OpenCode nhỏ (`shell.env` đặt `RC_OPENER=opencode:<sessionID>`) do bridge cài/gỡ, không đè plugin người dùng.
4. Lỗi đọc `/proc`/`ps` không làm hỏng danh sách phiên.

## Tiêu chí nghiệm thu
Test giả cho từng CLI làm cha và làm con; biến thừa hưởng của CLI ngoài không thắng CLI gần nhất; phiên `bg` không bị đọc môi trường; không có biến khác trong DB/log.

## Ngoài phạm vi
Giao diện, sửa script workflow, phiên trong server dùng chung.
