---
id: "016"
title: Thông báo gọn — chỉ báo việc cần người dùng và kết luận, không trùng lặp
phase: 5
depends: ["013"]
---
## Bối cảnh
Test máy thật (2026-12-05): "list thông báo đang quá dày chỉ nên bắn lên một vài trạng thái hoặc kết luận cuối thôi hiện tại đang bắn toàn bộ luồng lên và bị duplicate". Chạy song song với task 015 (015 sửa bàn phím/chat/SSH) — **không sửa** `lib/features/chat/**`, `lib/ui/shell/**`, `lib/router.dart`, `lib/core/ssh/**`, `lib/core/connection/**`.

## Yêu cầu
**Thông báo quá dày + trùng lặp**. Chỉ báo những gì cần người dùng hoặc kết luận:
   - Mặc định BẬT: ❓ câu hỏi, ⚠️ xin quyền, ❌ lỗi, ✅ xong (một lần cho mỗi lượt chạy, nội dung = đoạn kết luận cuối của agent ≤140 ký tự), 🔁 chuyển lane.
   - Mặc định TẮT: 🆕 lane mới, ▶ tiến độ từng bước (vẫn bật được trong Cài đặt). Cài đặt đã lưu của người dùng hiện có: migrate một lần sang mặc định mới.
   - Tiến độ (nếu bật): đúng **một** thông báo mỗi lane, **thay nội dung** (cùng notification id ổn định suy từ serverId+sessionId), không âm thanh; tối đa 1 lần cập nhật / 30s; bị gỡ khi lane xong.
   - Chống trùng: mỗi (server, session, kind, runId hoặc requestId) chỉ một thông báo; banner trong app và thông báo hệ thống không cùng bắn cho một sự kiện; reconnect/catch-up không bắn lại cái đã bắn.
   - Banner trong app: chỉ cho câu hỏi/xin quyền/lỗi của lane khác lane đang mở; không banner cho tiến độ/xong.
   - Test: một lượt chạy có 5 bước todo + idle → (mặc định) đúng 1 thông báo ✅; bật tiến độ → cùng 1 id được cập nhật, không thêm id mới; câu hỏi lặp lại sau reconnect → không bắn lại.

## Phạm vi file
`app/lib/core/notify/**`, `app/lib/features/progress/**` (chỉ phần thông báo), `app/lib/features/settings/**` (mặc định + migrate), test tương ứng.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh; không test nào chờ vô hạn.
2. `flutter build ios --simulator --debug` thành công.
