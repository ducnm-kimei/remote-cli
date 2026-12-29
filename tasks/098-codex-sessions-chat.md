---
id: "098"
title: Codex CLI: danh sách phiên, lịch sử và chat
phase: 6
depends: ["097"]
---

## Mục tiêu

Phần 2/3: xem, tạo và trò chuyện với phiên Codex qua bridge, theo giao diện đã chốt trong `docs/multi-cli/CODEX.md`.

## Phạm vi

`app/lib`, `app/test`, `app/assets/cli`, `bridge/rc_bridge.py`, `bridge/tests`, `docs/multi-cli`. Không thêm dependency.

## Yêu cầu chi tiết

1. Bridge liệt kê phiên, đọc lịch sử, tạo phiên (chọn thư mục), gửi tin, stream câu trả lời và tool, dừng, tiếp tục; khôi phục đúng sau khi bridge khởi động lại.
2. App: chọn Codex khi tạo phiên; hiện trong danh sách và chat. Thứ tự danh sách chỉ đổi theo câu trả lời hoàn tất (quy tắc 095).
3. Phiên đang chạy ở terminal: chỉ xem, không gửi tin; cho tiếp tục khi phiên đã dừng. Không để hai tiến trình cùng ghi một phiên.
4. Chưa có xử lý quyền (099): chạy ở chế độ sandbox/approval an toàn nhất, yêu cầu quyền bị từ chối và hiện rõ trong chat, không tự duyệt.

## Tiêu chí nghiệm thu

- Test fake cho danh sách, phân trang, lịch sử, stream, dừng, tiếp tục, khởi động lại bridge và phiên terminal đang chạy.
- Hành vi opencode, Claude Code, Antigravity không đổi; `scripts/verify.sh` xanh.
- Chỉ dùng fixture/fake; không đọc credential hay transcript thật; không đưa secret hoặc mã đăng nhập vào log, test.

## Ngoài phạm vi

Duyệt quyền, thông báo, ảnh, model, đổi tên/xoá (099).
