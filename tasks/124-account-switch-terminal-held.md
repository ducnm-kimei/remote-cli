---
id: "124"
title: Chuyển account Claude khi phiên đang bị terminal giữ (không có rcc)
phase: 1
depends: ["122"]
---
## Vấn đề
Chuyển account (handoff) từ chối phiên có `liveOnTerminal`/`liveKind` với thông báo "Hãy dừng (interrupt) trước khi chuyển". Nhưng phiên chạy ở terminal không qua `rcc` (mở trước khi cài alias, hoặc do một phiên khác sinh ra) thì app không ngắt được, nên người dùng bị kẹt: không chuyển được, không dừng được. Phiên hết token vẫn bị terminal giữ.

Nơi chặn: `app/lib/features/handoff/account_handoff_service.dart` (`_ensureSourceIdle`) và kiểm tra bận ở `handoff_controller.dart`.

## Yêu cầu
1. Khi nguồn chỉ bị chặn vì terminal/workflow giữ (không có quyền hoặc câu hỏi đang chờ, không có lượt đang chạy thật), hoặc lượt đã chết vì hết token/giới hạn: app đề nghị **"Đóng phiên rồi chuyển"**, có xác nhận ghi rõ tiến trình terminal của phiên sẽ bị dừng và lịch sử vẫn giữ. Đồng ý thì gọi đường `forceArchive`/"Đóng phiên" của task 122 cho **phiên nguồn**, rồi mới tạo phiên mới ở account đích bằng gói chuyển giao. Không xoá dữ liệu.
2. Dựng gói chuyển giao (đọc transcript) **trước** khi dừng tiến trình; nếu dựng lỗi thì không dừng gì.
3. Phiên đang chạy lượt thật hoặc chờ quyền/câu hỏi: vẫn từ chối như cũ (người dùng phải trả lời hoặc dừng lượt), không tự cắt.
4. Server không có capability `forceArchive` thì giữ hành vi cũ nhưng thông báo nói rõ nguyên nhân thật: phiên đang mở ở terminal không có rcc, nên cần đóng tay hoặc cập nhật bridge.
5. Nếu bridge cảnh báo `process_not_identified` thì báo người dùng tiến trình terminal có thể còn chạy và hỏi có tiếp tục chuyển không; mặc định không tiếp tục.
6. Không đổi cách bridge ghi nhận ownership; không thêm gọi mạng mới ngoài API đã có.

## Test
Dùng client giả. Ca: bị terminal giữ và rảnh -> hiện đề nghị, đồng ý thì gọi force close rồi chuyển; dựng gói lỗi -> không đóng; đang chạy lượt/chờ quyền -> từ chối; thiếu capability -> thông báo mới; `process_not_identified` -> hỏi lại.

## Phạm vi file
app/lib/features/handoff/*, app/lib/features/lanes/session_cleanup.dart, test tương ứng
