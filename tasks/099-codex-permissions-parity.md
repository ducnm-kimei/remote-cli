---
id: "099"
title: Codex CLI: quyền, thông báo và tính năng ngang hàng
phase: 6
depends: ["098"]
---

## Mục tiêu

Phần 3/3: đưa Codex ngang với các CLI khác trong những gì Codex thực sự hỗ trợ.

## Phạm vi

`app/lib`, `app/test`, `app/assets/cli`, `bridge/rc_bridge.py`, `bridge/tests`, `docs/multi-cli`. Không thêm dependency.

## Yêu cầu chi tiết

1. Chuyển yêu cầu quyền lên app để duyệt hoặc từ chối; tự duyệt theo chính sách hiện có (`permission_automation_policy.dart`), mặc định tắt như các CLI khác, thao tác không phân tích được thì phải hỏi.
2. Thông báo khi xong hoặc cần quyền; tự lưu trữ phiên không hoạt động.
3. Chọn model, gửi ảnh, đổi tên, lưu trữ, xoá phiên. Cái nào Codex không hỗ trợ thì ẩn hoặc tắt kèm lý do, không giả lập. Xoá vĩnh viễn phải xác nhận.

## Tiêu chí nghiệm thu

- Test fake cho duyệt, từ chối, tự duyệt, thông báo, tự lưu trữ và từng khả năng được bật hoặc tắt.
- Hành vi opencode, Claude Code, Antigravity không đổi; `scripts/verify.sh` xanh.
- Chỉ dùng fixture/fake; không đọc credential hay transcript thật; không đưa secret hoặc mã đăng nhập vào log, test.

## Ngoài phạm vi

Đăng nhập API key, nhiều tài khoản, bàn giao phiên với CLI khác, điều khiển trực tiếp phiên đang chạy ở terminal.
