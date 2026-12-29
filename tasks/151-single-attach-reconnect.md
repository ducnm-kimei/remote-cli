---
id: "151"
title: Gắn điều khiển không bị hỏng vì hai attach cùng một phiên, và tự nối lại khi lỗi
phase: 5
depends: ["147", "148"]
---
## Đã thấy (10/12/2026, HP)
- Phiên nền `003c5272` có hai `rcc claude attach` sinh cùng giây: một do `track_background` (không kiểm tra gì), một do bridge (`_existing` dựa trên ảnh chụp tiến trình có thể đã cũ).
- `TerminalQueue.find` thấy hai terminal cho một phiên thì trả `None`, nên app không điều khiển được; cả hai tiến trình còn sống nên không tự hết.

**Từ code, chưa thấy trong log:** attach chết nhanh quá `max_retries` (khoảng 7 giây) thì vào `exhausted`, không tự gắn lại; attach còn sống nhưng không dùng được vẫn bị coi là đã gắn.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/rcc`, `bridge/tests/`, `app/lib/features/chat/bg_attach_control.dart`, `app/test/`.

## Yêu cầu chi tiết
1. Mỗi phiên nền chỉ có một attach do hệ thống dựng, kể cả khi `rcc` và bridge dựng cùng lúc (khoá hoặc kiểm tra nguyên tử giữa hai tiến trình).
2. Đã lỡ có hai: bridge vẫn gõ được vào một cái theo luật cố định, và tắt cái thừa **do hệ thống dựng**. Không bao giờ tắt terminal người dùng tự mở (có tty).
3. Phiên còn sống thì tiếp tục thử gắn lại với khoảng cách tăng dần, trần vài phút; không bỏ hẳn. Người dùng bấm ngắt thì không tự gắn lại.
4. Bấm gắn khi attach hiện có không trả lời `status` đúng phiên → dựng lại; vẫn không được thì trả lỗi, app hiện thông báo thay vì báo đã gắn.
5. Không log nội dung terminal hay tin nhắn.

## Tiêu chí nghiệm thu (kiểm tra được)
Mỗi test mới phải đỏ trên code trước khi sửa và xanh sau khi sửa:
- Hai đường dựng attach chạy đồng thời → một tiến trình.
- Hai wrapper hệ thống cho một phiên → `find` trả một, cái thừa bị tắt; có một cái là terminal người dùng thì không bị tắt.
- Attach lỗi nhiều lần rồi daemon hồi phục → tự gắn lại; đã bấm ngắt → không.
- Bấm gắn khi wrapper hỏng → dựng lại hoặc báo lỗi.
- Các test hiện có vẫn đạt.

## Ngoài phạm vi
Giao thức của daemon Claude, refactor.
