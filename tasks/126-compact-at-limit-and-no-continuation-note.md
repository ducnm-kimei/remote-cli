---
id: "126"
title: Nén context khi chạm limit và bỏ dòng "tiếp nối từ phiên trước"
phase: 1
depends: ["122"]
---
## Vấn đề
1. Khi token chạm limit, nút "Nén" không bấm được. Nén xong lại phải mở phiên khác, trong khi người dùng muốn nén ngay trong phiên hiện tại.
2. Chat hiển thị dòng "Bạn đang TIẾP TỤC công việc dở từ phiên trước (...)" (từ `continuationPrompt` ở `handoff_transcript.dart`, `handoff_packet.dart` và bridge `continuation_prompt`). Người dùng muốn bỏ.

## Yêu cầu
1. Nén tại chỗ: khi ngân sách context đầy hoặc phiên vừa gặp lỗi limit/context, nút "Nén" vẫn bấm được nếu phiên không chạy lượt thật, không chờ quyền. Xác định vì sao đang bị khoá (`chat_controller.dart` `compact()`, `context_budget_warning.dart`, `chat_screen.dart`, capability `compact`) và gỡ đúng điều kiện đó. Nén xong vẫn ở **cùng phiên**, không tự mở phiên mới, không tự chuyển giao (handoff). Khi context đầy đến mức `/compact` bị CLI từ chối, hiện lỗi rõ nguyên nhân kèm gợi ý, không im lặng.
2. Phiên bị terminal giữ không qua rcc vẫn nén được nếu bridge làm được; nếu không, nêu rõ lý do và dùng "Đóng phiên" của task 122 làm bước đi, không bắt mở phiên khác.
3. Bỏ dòng "tiếp nối từ phiên trước" khỏi **hiển thị** chat, cả tin nhắn đầu của phiên chuyển giao và mọi ghi chú tương tự trong dòng thời gian. Ngữ cảnh gửi cho model giữ nguyên nội dung cần thiết nhưng người dùng không thấy dòng đó. Các thông báo trạng thái chuyển giao khác không đổi.
4. Không đổi hành vi nén của Codex hay Antigravity ngoài việc gỡ chặn nói trên.

## Test
Ca: đầy context nhưng rảnh -> nén được, không tạo phiên mới; đang chạy lượt hoặc chờ quyền -> vẫn khoá; phiên chuyển giao không hiện dòng tiếp nối trong chat.

## Phạm vi file
app/lib/features/chat/*, app/lib/features/handoff/*, app/lib/core/agents/*, bridge/rc_bridge.py nếu cần, test tương ứng
