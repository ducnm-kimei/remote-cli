---
id: "137"
title: Tên phiên Claude theo tên của phiên, không lấy tin nhắn đầu tiên
phase: 5
depends: []
---
## Mục tiêu
Danh sách đang hiện tên phiên bằng tin nhắn đầu ("check s25", "là s10-25 còn chờ gì") hoặc "Claude Code · <thư mục>". Phiên leader/task do script gọi phải giữ tên của nó.

## Phạm vi
`bridge/rc_bridge.py`, `bridge/tests/`.

## Điểm bắt đầu
- `ClaudeFiles.metadata` (chỉ đọc `custom-title`, fallback tin user đầu; `METADATA_VERSION`, `scannedTitle`, `titlePending`).
- `AttachPolicy.is_leader` / `is_task` (mẫu tên thư mục lane, cấu hình được).
- Chỗ gộp title đã lưu trong sqlite với title native (grep `real_user_title(stored["title"])`, `real_user_title(session["title"])`) và `_prompt` (gán `title = text[:120]`).

## Yêu cầu chi tiết
Thứ tự ưu tiên title cho phiên Claude:
1. `custom-title` (`customTitle`) — người dùng đặt.
2. Thư mục làm việc là lane (`is_leader` hoặc `is_task`, theo cấu hình đang dùng) → basename thư mục, ví dụ `wcrm-cook2-S25`, `wcrm-cook2-S25-11`.
3. Dòng `agent-name` (`agentName`) mới nhất.
4. Dòng `ai-title` (`aiTitle`) mới nhất.
5. Tin user đầu tiên, rồi `Claude Code · <thư mục>` như hiện tại.

- Giữ ngân sách đọc head/tail 32 KiB cho danh sách; tên đã tìm thấy không được mất khi dòng tên trôi ra ngoài cửa sổ (dùng `previous`). Tăng `METADATA_VERSION`.
- Phiên do app tạo/gửi tin: title tự gán từ tin đầu không được đè lên title native mức 1–4. Title người dùng đặt qua app (tạo kèm title hoặc đổi tên) vẫn giữ.
- Backend khác không đổi.

## Tiêu chí nghiệm thu
- Test cho từng mức ưu tiên; phiên lane có tin đầu "check s25" → title là tên thư mục; phiên thường có `agent-name`/`ai-title` → dùng tên đó; phiên app đã gửi tin vẫn lấy tên native; tên còn giữ sau khi transcript dài thêm.
- `scripts/verify.sh` xanh.

## Ngoài phạm vi
UI app, chính sách attach.
