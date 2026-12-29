---
id: "085"
title: Tự lưu trữ session OpenCode im lặng quá 5 phút, kể cả lượt dở dang hoặc vừa khôi phục
phase: 6
depends: ["069"]
---
## Bối cảnh (người dùng 2026-12-07)
Bridge đã tự lưu trữ session Claude/Antigravity im quá 5 phút, kể cả sau khi khôi phục (PR #65). OpenCode chỉ được lưu trữ khi hoàn tất thành công (069), nên session lỗi/huỷ/dừng còn todo dở (ví dụ worker 074, 083 dừng với todo `in_progress`) nằm mãi trong danh sách. Người dùng yêu cầu áp dụng cùng quy tắc 5 phút cho OpenCode.

## Quy tắc
Lưu trữ (không xoá, không abort) session OpenCode v1/v2 khi **tất cả** đúng:
- mốc muộn nhất trong: hoạt động cuối của session và các session con, lần người dùng xem/tương tác, lần khôi phục thủ công — đã cách hiện tại >= 5 phút;
- server báo idle (không busy/retry), kể cả mọi agent con cháu;
- không có quyền/câu hỏi đang chờ (của session hoặc con cháu);
- không ghim, không đang mở xem trong app, không còn tin trong outbox, không đang bàn giao.

Todo dở, lượt lỗi hoặc bị huỷ **không** ngăn lưu trữ. Không đọc được trạng thái/quyền/con thì giữ nguyên.

## Yêu cầu
1. Chạy khi app đang kết nối server: sau khi tải danh sách và định kỳ ~1 phút; dừng khi ngắt kết nối. Lô có giới hạn, không tải transcript để quyết định, không chạy chồng.
2. Khôi phục thủ công tính lại 5 phút từ lúc khôi phục, bền qua khởi động lại app (hiện có `completionHoldAt`); không miễn trừ vĩnh viễn.
3. Kiểm tra lại điều kiện ngay trước khi PATCH archive; dùng đúng API v1/v2 như 069. Server không hỗ trợ archive thì bỏ qua.
4. Session cha/con: không lưu trữ cha khi còn con hoạt động.
5. Không đổi luồng hoàn tất 069 và không đổi bridge.

## Phạm vi
Logic đặt ở file mới trong `app/lib/features/lanes/`; sửa `lanes_controller.dart` ở mức nối tối thiểu (task 083 đang sửa file này và chưa merge). `session_preferences.dart` nếu cần mốc lưu. Test tương ứng, `docs/multi-cli/SESSION_COMPLETION.md`.

## Kiểm thử
Fake clock: 4:59 giữ, 5:00 lưu trữ; todo dở/lỗi/huỷ vẫn lưu trữ; busy, retry, chờ quyền/câu hỏi, con đang chạy, ghim, đang xem, outbox, đọc trạng thái lỗi → giữ; khôi phục → tính lại 5 phút, qua restart; v1 và v2.

## Tiêu chí nghiệm thu
`scripts/verify.sh` xanh; `flutter build ios --simulator --debug` thành công.
