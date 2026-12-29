---
id: "092"
title: Hết limit vẫn chuyển được account/CLI, và làm lại giao diện chuyển
phase: 6
depends: []
---

## Mục tiêu

Người dùng báo (2026-12-08): phiên Claude trên app, dùng account đã hết limit, không chuyển được sang account khác lẫn agent khác; giao diện xấu.

## Hiện trạng (đọc code `ee0bd71`, chưa tái hiện trên máy thật)

1. `account_handoff_service.dart` `_ensureSourceIdle` từ chối khi nguồn có `liveOnTerminal`, `liveKind`, `running`, `busy`/`active`, kể cả khi đã hết limit và không còn lượt nào chạy. Nút "Dừng trước khi chuyển" không đóng được tiến trình ở terminal nên không có lối ra.
2. `account_handoff_widgets.dart`: `disabled` khoá mọi đích khi `snapshot.error`, `busy`, `waiting`, `loading`, mất kết nối.
3. `account_handoff_controller.dart` `_load`: lỗi `info(checkAuth: true)` hoặc `accounts()` làm mất toàn bộ đích, kể cả CLI khác; lỗi từng CLI bị nuốt im lặng.
4. `handoffTargets` bỏ hẳn account ẩn/chưa đăng nhập nên người dùng không biết vì sao không có đích.
5. UI: một `Card` nhồi dropdown độ sâu, `ListTile` có subtitle 4–6 dòng lặp lại mô tả, dropdown model rời; panel trong chat bị giới hạn 35% chiều cao.

## Phạm vi

`app/lib/features/handoff/**`, điểm nối ở `app/lib/features/chat/chat_screen.dart`, test Dart tương ứng. `bridge/rc_bridge.py` chỉ khi test chứng minh trạng thái limit/live bị báo sai.

## Yêu cầu

1. Viết test tái hiện từng ca chặn ở trên trước khi sửa; ghi rõ ca nào đúng là lỗi.
2. Người dùng chốt: nguồn đã `usage_limit` thì **chuyển được ngay**. Không đòi dừng, không kiểm "rảnh" (`liveOnTerminal`, `liveKind`, `active`), không chờ quyền/câu hỏi còn sót của lượt đã chết, không hỏi xác nhận. Nguồn còn tiến trình terminal/workflow giữ thì chỉ **không lưu trữ** phiên nguồn (không báo lỗi). Nguồn chưa hết limit giữ nguyên các chặn hiện tại.
3. Lỗi ở một nguồn đích không làm mất đích khác. Hiện lỗi và nút thử lại theo từng nhóm.
4. Account ẩn hoặc chưa đăng nhập vẫn liệt kê, mờ đi, kèm lý do và nút dẫn tới màn đăng nhập/khôi phục. `account.busy` không khoá đích: bỏ điều kiện đó trong `account_handoff_models.dart` và `account_handoff_service.dart` (giống commit `4b6a3ef`). Task 091 đang chạy song song: không sửa `claude_account_picker.dart`, `claude_accounts.dart`, `models.dart`, bridge client.
5. Giao diện: bottom sheet theo phong cách các màn iOS của app (`GroupedSection`). Đầu sheet: account hiện tại và giờ reset. Nhóm "Tài khoản Claude" và "CLI khác", mỗi đích một dòng tên + một dòng trạng thái. Chọn đích rồi mới hiện model, độ sâu, cảnh báo gửi code sang nhà cung cấp khác, và một nút "Chuyển". Trong chat chỉ hiện một banner gọn "Hết limit · reset HH:MM · Chuyển" mở sheet đó.
6. Giữ nguyên chống tạo trùng, khôi phục bàn giao dở, "chờ reset rồi tự tiếp tục", bảo vệ cây phiên.

## Tiêu chí nghiệm thu

- Test: limit + terminal còn mở / headless / quyền còn sót vẫn chuyển được, không archive nguồn đang bị giữ; chưa limit mà đang chạy vẫn bị chặn; một CLI lỗi vẫn còn đích khác; account chưa đăng nhập hiện lý do.
- Widget test ở cỡ iPhone, chữ lớn, không tràn.
- `scripts/verify.sh` xanh; `flutter build ios --simulator --debug` thành công.
- Báo rõ chưa thử với hai account thật nếu chưa thử.

## Ngoài phạm vi

Tự động đổi account khi hết limit (079).
