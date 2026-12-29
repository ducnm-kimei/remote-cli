---
id: "202"
title: Sửa verify đỏ tồn đọng trên main
phase: 5
depends: []
---
## Mục tiêu
`scripts/verify.sh` xanh hoàn toàn trên main.

## Bối cảnh
Nhánh này đã chứa commit task 201 (terminal trong app, đã review). Giữ nguyên tính năng đó.

## Hiện trạng (đo trên origin/main ngày 2026-12-26, trước task 201)
- 7 test Flutter đỏ: `activity_golden_test`, `bridge_chat_golden_test`, `model_picker_test` (2 test `shared:`), `multi_cli_screen_test` (CLI selection), `new_session_sheet_test` (bàn phím 336pt), `session_tree_screen_test` (golden three-level).
- `dart format --set-exit-if-changed lib test` báo 24 file.
- `python3 -m unittest discover bridge/tests`: khoảng 50 test đỏ, chủ yếu `test_antigravity` (25), `test_abort_resume` (7), `test_images` (6), `test_login_status` (4), còn lại rải ở `test_credentials`, `test_refresh_isolation`, `test_hidden_sessions`, `test_official_state`, `test_session_completion`, `test_system_stats`. Lỗi phổ biến nhất: `401 != 202` và `401 auth_required`.
- Có dấu hiệu test không cô lập khỏi máy thật: một assert so DB thấy session opencode thật đang chạy trên máy.

## Phạm vi (được phép sửa)
`app/lib`, `app/test`, `app/assets`, `bridge/`, `scripts/verify.sh` (chỉ khi lỗi nằm ở chính script).

## Yêu cầu chi tiết
- Tìm nguyên nhân gốc cho từng nhóm, ghi vào báo cáo: test lỗi thời, test phụ thuộc máy (HOME, keychain, CLI đã đăng nhập, biến môi trường) hay bug thật.
- Test phụ thuộc máy: cô lập bằng HOME tạm / stub; test không được đọc hay ghi dữ liệu thật của người dùng.
- Bug thật trong `bridge/rc_bridge.py` hoặc `app/lib`: sửa code. Nếu đổi `rc_bridge.py` thì tăng `VERSION` (patch) và đóng gói lại `app/assets/rc_bridge.gz` theo cách repo đang làm.
- Golden: chỉ cập nhật sau khi xem ảnh lệch và xác nhận giao diện hiện tại là đúng ý đồ; ghi lý do từng ảnh.
- Format bằng `dart format`.
- Không xoá, `skip` hay nới assert chỉ để test xanh.

## Tiêu chí nghiệm thu
- `scripts/verify.sh` in `VERIFY: OK`.
- Chạy bộ test bridge hai lần liên tiếp đều xanh.
- Báo cáo nêu nguyên nhân gốc từng nhóm lỗi.

## Ngoài phạm vi
Tính năng mới, refactor không liên quan.
