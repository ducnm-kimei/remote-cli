---
id: "129"
title: rcc attach cho phiên nền phải dùng id ngắn, không dùng UUID đầy đủ
phase: 1
depends: ["128"]
---
## Vấn đề (đã thử trên server thật, Claude Code 2.1.340)
Task 128 dựng `rcc claude attach <UUID đầy đủ>` nhưng `claude attach` trả lỗi "No session matching '<UUID>'. Run 'claude agents' to list running sessions." và thoát mã 1 ngay lập tức. Nên mọi tiến trình attach chết sau vài giây và phiên nền không có rcc. Bridge log chỉ ghi `status=started` vì không kiểm tra kết quả.

Thử trực tiếp trong pty: `claude attach 0406ccb5` (8 ký tự đầu của sessionId, trùng trường `id` trong `claude agents --json`) và `claude attach s10-coordinator-resume` (tên) đều chạy được ("Attaching…" rồi vào phiên). UUID đầy đủ thì không.

## Yêu cầu
1. Mmọi chỗ gọi `claude attach` (bridge `spawn_background_attach`, wrapper `--bg`, rcc) dùng **id ngắn** lấy từ trường `id` của `claude agents --json` của đúng tài khoản; nếu mục đó không có `id` thì dùng 8 ký tự đầu của sessionId, và chỉ khi id ngắn đó là duy nhất trong danh sách của tài khoản (trùng thì bỏ qua, ghi một dòng log, không đoán).
2. Chạy với `CLAUDE_CONFIG_DIR` đúng tài khoản của phiên.
3. Kiểm tra kết quả: attach thoát trong vài giây với mã khác 0 thì ghi một dòng log `status=failed code=N` (không có nội dung), thử lại tối đa 3 lần với giãn cách tăng dần rồi dừng đến khi phiên đổi; không vòng lặp dựng lại nhanh. `status=started` chỉ ghi khi tiến trình còn sống sau ~3 giây.
4. Một phiên nền chỉ có tối đa một attach; không attach phiên nền không có tiến trình sống (giữ nguyên quy tắc task 128). Không `respawn`, `rm`, hay gửi phím.
5. rcc nhận id ngắn đúng cách để liên kết với phiên (UUID đầy đủ lấy từ registry), vì liên kết quan hệ/hàng đợi dùng UUID.

## Test
Binary `claude` giả: `attach` chỉ chấp nhận id ngắn hoặc tên và trả mã 1 với UUID; kiểm tra bridge truyền id ngắn, thử lại có giới hạn, id ngắn trùng thì bỏ qua, log không chứa nội dung.

## Phạm vi file
bridge/rc_bridge.py, bridge/rcc, bridge/tests/test_bg_attach.py
