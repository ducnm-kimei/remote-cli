---
id: "018"
title: Gộp trạng thái suy nghĩ và chỉ giữ câu trả lời cuối trong chat
phase: 5
depends: ["017"]
---
## Mục tiêu

Tránh chat hiển thị nhiều thẻ/phần suy nghĩ của agent như các câu trả lời riêng. Trong lúc agent đang xử lý, chỉ hiện một trạng thái “Đang suy nghĩ…”; khi agent hoàn tất, bỏ trạng thái đó và hiển thị câu trả lời cuối đúng một lần.

## Bối cảnh

`MessageView` hiện render từng part `reasoning` thành một `ExpansionTile`, kể cả sau khi lượt chạy hoàn tất. Một lượt có nhiều reasoning parts có thể tạo nhiều thẻ “Đang suy nghĩ…”/“Suy nghĩ của agent”, cạnh câu trả lời cuối trong phần text. Người dùng yêu cầu chỉ hiện tín hiệu thinking tạm thời rồi thay bằng kết quả cuối, tránh response bị lặp.

## Phạm vi file

- `app/lib/features/chat/**`
- Test liên quan trong `app/test/features/chat/**`
- Không đổi dependency.

## Yêu cầu chi tiết

1. Chỉ có tối đa một trạng thái “Đang suy nghĩ…” cho một lượt chạy/session, bất kể server gửi bao nhiêu message hoặc reasoning part.
2. Trạng thái thinking là tạm thời; biến mất khi lượt assistant hoàn tất hoặc session chuyển sang idle/error. Không để lại reasoning text/thẻ suy nghĩ như một response thứ hai sau khi hoàn tất.
3. Nội dung text cuối của assistant vẫn stream và hiển thị một lần. Các lần `message.updated`, `message.part.updated` và delta cho cùng message/part không được nhân đôi nội dung.
4. Giữ nguyên user messages, tool cards, permission/question cards, progress lines, thứ tự timeline và hành vi cuộn.
5. Không hiển thị nội dung reasoning thô trong transcript người dùng; chỉ dùng trạng thái thinking tạm thời.

## Kiểm thử

- Widget/reducer test với nhiều reasoning parts và nhiều cập nhật SSE trong cùng lượt: chỉ có một thinking indicator.
- Sau khi lượt hoàn tất/idle, indicator biến mất, reasoning không còn được render và final text chỉ xuất hiện một lần.
- Test session error kết thúc indicator; test streaming final text và tool/progress card hiện có vẫn hoạt động.

## Tiêu chí nghiệm thu

1. `flutter analyze` và test chat liên quan xanh.
2. `bash scripts/verify.sh` xanh.
3. `flutter build ios --simulator --debug` thành công.
4. Không có test chờ vô hạn và không thêm dependency.

## Ngoài phạm vi

- Thay đổi cách model/runner tạo reasoning hoặc cấu hình provider.
- Ghi lại reasoning trong state hay log để thay thế các thẻ UI đã bỏ.
