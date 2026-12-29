---
id: "061"
title: Auto merge bật không được nối đoạn hướng dẫn vào tin gửi (hiện trong chat) — chỉ lưu cờ, kiểm tra khi có yêu cầu quyền merge
phase: 6
depends: ["019", "051"]
---
## Bối cảnh (người dùng 2026-12-06 18:58)
Khi **Auto merge** bật, mọi tin người dùng gửi đều bị nối thêm đoạn `autoMergeInstruction` ("Người dùng đã đồng ý merge phần việc được giao sau khi các kiểm tra và review… không kế thừa sang session mới, fork hoặc handoff.") qua `promptWithAutoMerge` (`permission_automation_policy.dart` dòng 5–13), gọi ở `chat_controller.dart` ~dòng 1132 (`enqueue`). Đoạn này nằm trong nội dung tin nên **hiện thẳng trong chat** như lời người dùng, làm bẩn lịch sử, dài, lặp mỗi lượt, và còn đi vào outbox/gửi lại.

Quyết định của người dùng: Auto merge **không ghi trực tiếp vào chat**. Chỉ **lưu cờ** (đã có ở `session_policy_store`); khi cần dùng thì **kiểm tra cờ** tại thời điểm xử lý, không chèn chữ vào tin.

## Yêu cầu
1. **Bỏ việc nối `autoMergeInstruction` vào nội dung tin gửi**: `enqueue` luôn gửi `text` nguyên văn của người dùng (kể cả khi Auto merge bật). Xoá `promptWithAutoMerge`, `autoMergeInstruction` và chỗ so sánh `promptWithAutoMerge(text, enabled: true)` ở `chat_screen.dart` ~dòng 219 (chỉ còn so với `text.trim()`). Không để code chết.
2. **Giữ phần kiểm tra khi cần**: yêu cầu quyền là thao tác merge thật (`git merge` không phải `merge-base`/`--merged`, `gh pr merge`, `scripts/ship.sh`, tương đương) vẫn tự trả lời `once` khi Auto merge bật (và vẫn không duyệt khi tắt); Auto merge không duyệt quyền access chung (đúng như 019 mục 3–5). Cờ chỉ được **đọc** lúc có yêu cầu quyền, không sinh ra thêm tin/dòng nào trong chat.
3. **Không thêm dòng nào vào transcript** khi Auto merge duyệt (khớp 051: nếu có hiển thị thì chỉ chỉ báo tạm khi đang chạy, không lưu).
4. **Tin cũ đã có đoạn này** (do bản trước gửi): không cần di trú dữ liệu, nhưng nếu hiển thị tin có đuôi `autoMergeInstruction` thì ẩn đoạn đuôi đó khi render để chat cũ không còn dài dòng.
5. Cập nhật chú thích của nút Auto merge cho đúng hành vi mới: "Tự duyệt khi agent xin quyền merge. Chỉ khi app đang mở." (bỏ ý "thêm hướng dẫn vào tin").
6. Không đổi lưu trữ cờ, không đổi Auto access, không đổi bridge/server.

## Phạm vi file
`app/lib/features/chat/permission_automation_policy.dart`, `chat_controller.dart`, `chat_screen.dart`, `session_automation_controls.dart` (chú thích), widget render tin người dùng nếu cần ẩn đuôi cũ, test tương ứng.

## Kiểm thử
- Controller: Auto merge bật, gửi "xin chào" → tin vào outbox và gửi đi có `text == "xin chào"` đúng nguyên văn; tắt thì như cũ.
- Controller: yêu cầu quyền `gh pr merge 12` khi bật → tự trả lời `once`; `git merge-base` hoặc quyền access chung → không tự duyệt qua đường merge; tắt → không duyệt.
- Widget: transcript sau khi gửi với Auto merge bật không chứa chữ "Người dùng đã đồng ý merge"; tin cũ có đuôi đó hiển thị không có đuôi.
- Gửi lại (outbox retry) và gửi kèm ảnh (038) không bị hỏng, không mang đuôi.
- Sửa các test 019 đang kỳ vọng đoạn hướng dẫn trong prompt cho khớp quyết định này.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Với Auto merge bật, nội dung tin gửi đi và hiển thị trong chat đúng bằng thứ người dùng gõ; việc tự duyệt merge vẫn hoạt động.

## Ngoài phạm vi
Bất kỳ cách nào khác để nhắn agent "đã đồng ý merge" (system prompt phía CLI, bridge); nếu agent hỏi lại "có merge không?" thì người dùng tự trả lời, hoặc làm task riêng sau.
