---
id: "024"
title: Chat kiểu Claude — gom lệnh/thinking vào dòng thu gọn, chỉ để lời nói và báo cáo cuối hiện ra
phase: 5
depends: ["021"]
---
## Bối cảnh (người dùng, 2026-12-05, kèm ảnh app Claude)
"dùng cách claude remote đang dùng để áp dụng cho app của tôi: các command opencode chạy sẽ được collapse hết lại như claude làm, các kết quả command và thinking nằm gọn trong phần collapse, chỉ report lại 1 tin nhắn đầy đủ thông tin người dùng cần ở cuối."

Ảnh tham chiếu (app Claude): bên dưới tin của người dùng là luồng **không có bong bóng**, xen kẽ:
```
Tôi xem nhanh nguyên nhân rồi chạy lại.          ← câu nói ngắn của agent (text thường)
☰ Ran 4 commands  ›                               ← MỘT dòng thu gọn, chữ xám, bấm để mở
Lúc 03:29 cả ba runner bị gửi tín hiệu tắt…       ← câu nói tiếp
☰ Ran 2 commands  ›
S23 đã chạy lại: …  (báo cáo cuối đầy đủ, markdown)
```
Hiện tại `MessageView` (`app/lib/features/chat/message_view.dart`) vẽ mỗi tool thành một `ToolCard` có nền riêng, mỗi cái một dòng → một lượt chạy dài thành hàng chục thẻ, câu trả lời cuối bị chìm.

## Yêu cầu
1. **Đơn vị hiển thị là "lượt" của agent**: mọi message assistant liên tiếp giữa hai tin của người dùng (opencode tách mỗi bước thành một message riêng) được dựng thành **một** timeline phẳng các khối, theo đúng thứ tự part:
   - **Khối lời nói**: part `text` của assistant → markdown full-width, không bong bóng, không nền (như ảnh).
   - **Khối hoạt động**: một chuỗi liên tiếp các part `tool` / `reasoning` / `retry` (không bị ngắt bởi text) → gom thành **một dòng thu gọn** duy nhất.
2. **Dòng thu gọn** (mặc định đóng): icon danh sách + nhãn tóm tắt chữ xám + chevron `›`, không nền thẻ. Nhãn tóm tắt theo loại, tiếng Việt, gộp tối đa 2 cụm, vd: "Đã chạy 4 lệnh", "Đã đọc 3 file, sửa 2 file", "Đã tìm 2 lần", "Đã suy nghĩ" (chỉ có reasoning). Có tool lỗi → thêm "· 1 lỗi" màu đỏ nhưng vẫn đóng.
   - **Đang chạy** (khối cuối của lượt khi session busy): nhãn là hành động hiện tại kèm spinner nhỏ, vd "Đang chạy `flutter test`…", "Đang đọc lane_state.dart…", "Đang suy nghĩ…" — thay thế indicator "Đang suy nghĩ…" của task 018 (vẫn đảm bảo chỉ một indicator mỗi lượt). Xong thì về nhãn tóm tắt dạng quá khứ.
   - **Bấm mở**: mở ngay tại chỗ (animation ngắn) danh sách các bước trong khối, mỗi bước một dòng gọn: icon trạng thái + động từ + tiêu đề (lệnh/đường dẫn/pattern). Bấm một bước → mở chi tiết của bước đó (input, output đã giới hạn chiều cao như `LimitedCode` hiện có, diff cho edit). Reasoning là một bước "Suy nghĩ" mở ra thấy nội dung reasoning (chữ xám, nhỏ). Trạng thái mở/đóng giữ khi cuộn (PageStorageKey) nhưng không lưu giữa các lần mở app.
   - Sub-agent (`task` tool) là một bước; không bung session con vào đây.
3. **Báo cáo cuối**: khối lời nói cuối cùng của lượt (sau khối hoạt động cuối) hiển thị đầy đủ, đây là thứ người dùng đọc. Lời nói ngắn ở giữa lượt vẫn hiện như ảnh (không ẩn). Dòng token/chi phí hiện một lần ở cuối lượt, không lặp mỗi message.
4. **Không bị gom, luôn hiện rõ**: thẻ xin quyền / câu hỏi (request cards), lỗi của message (`ErrorBox`), dòng hệ thống (vd "đã tự dừng" của task 021). Chúng tách khối hoạt động tại vị trí của chúng.
5. Tin của người dùng giữ bong bóng như hiện tại.
6. Hiệu năng: lượt có 200+ tool vẫn cuộn mượt — khối đóng không dựng widget con; reducer không tính lại toàn bộ timeline cho mỗi delta (chỉ khối bị ảnh hưởng).
7. Stream ổn định: delta text/tool cập nhật không làm khối nhảy vị trí, không nhân đôi nội dung (giữ đảm bảo của task 017/018).

## Phạm vi file
`app/lib/features/chat/**`, `app/lib/ui/**` (widget dùng chung nếu cần), test trong `app/test/features/chat/**`. Không đổi `core/opencode/**` (task 022/023 đang sửa), không thêm dependency.

## Kiểm thử
- Unit cho hàm dựng timeline: [text, tool, tool, reasoning, text, tool, text] trải qua 3 message assistant → [lời, hoạt động(3), lời, hoạt động(1), lời]; permission card ở giữa tách khối; nhãn tóm tắt đúng cho các tổ hợp (bash×4; read×3+edit×2; chỉ reasoning; có lỗi).
- Widget: mặc định đóng; bấm mở thấy các bước; bấm bước thấy output; khi busy khối cuối hiện hành động hiện tại + spinner, chỉ một indicator; idle → nhãn quá khứ.
- Widget: 300 tool parts trong một lượt dựng nhanh (đo số widget/không dựng con khi đóng).
- Test cũ của 017/018 (không lặp text, thinking tạm thời) vẫn xanh hoặc được cập nhật tương ứng với hành vi mới.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo kèm ảnh chụp simulator (hoặc golden test) một lượt có ≥ 2 khối hoạt động: trạng thái đóng, mở khối, mở một bước.

## Ngoài phạm vi
Đổi cách agent viết câu trả lời; tóm tắt bằng model; thay đổi danh sách session.
