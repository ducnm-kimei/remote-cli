---
id: "142"
title: Phiên leader/task hiện đúng mã (S10, S10-01), không lấy tin nhắn
phase: 5
depends: []
---
## Mục tiêu
Phiên của workflow luôn mang mã của nó, ví dụ `S10`, `S10-01` (người dùng yêu cầu, 2026-12-10), không bao giờ là câu chat.

## Hiện trạng (`origin/main` 55d9f28, đang chạy trên HP)
- Task 137/139 đã đặt tên theo **cả basename** thư mục (`spamkt-cook2-s10-01`), cho Claude.
- Còn phiên giữ tên là câu chat: tiêu đề đã lưu trong `bridge.sqlite3` lấy từ tin gửi qua app **không phải tin đầu** và không có `titleAuto`, nên `stored_title_auto` coi là người dùng đặt. Kiểm trên HP: 2 trong 16 phiên còn transcript, cả hai là phiên chuyển account (tin đầu là "Previous conversation (reference only…"), ví dụ `check s25` đáng lẽ là tên của `wcrm-cook2-S25`.

## Phạm vi
`bridge/rc_bridge.py`, `bridge/tests/test_session_titles.py`.

## Yêu cầu chi tiết
1. Tên phiên trong thư mục leader/task là **mã lane** viết hoa: `…-cook2-s10` → `S10`, `…-S25-16c` → `S25-16C`. Mẫu lấy mã cấu hình được cùng `attach.json`; không rút được mã thì dùng basename như hiện nay. Dự án đã hiện ở nhóm nên không lặp trong tên.
2. Chỉ tên người dùng **chủ động đặt** (đổi tên trong app, tạo kèm tên, `custom-title`) được đè mã lane. Phân biệt bằng dấu ghi lúc đặt; tiêu đề tự gán từ tin nhắn không bao giờ thắng, kể cả tin không phải tin đầu.
3. Dữ liệu cũ không có dấu: trong thư mục lane, tiêu đề đã lưu trùng một tin user trong transcript hoặc gửi qua app thì coi là tự gán. Không xác minh được thì giữ nguyên.
4. Áp dụng cho mọi CLI có thư mục lane (Claude, Codex, OpenCode, Antigravity).
5. Phiên phase (con của phiên task, cùng thư mục) hiện `<mã> · phase` để không trùng tên cha.
6. Phiên nối tiếp (chuyển account, `--resume`, `compact`) giữ cùng tên.

## Tiêu chí nghiệm thu
Test: tin gửi qua app sau handoff không đổi tên; tên người dùng đặt được giữ; `s10` → `S10`; thư mục không phải lane giữ hành vi cũ; mỗi CLI một ca.

## Ngoài phạm vi
Giao diện cây (141), quan hệ cha con (140).
