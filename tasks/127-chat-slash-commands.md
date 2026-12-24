---
id: "127"
title: Gõ /compact và /clear trong chat thì app thực hiện cho phiên
phase: 1
depends: ["126"]
---
## Yêu cầu
Khi người dùng gửi đúng lệnh `/compact` hoặc `/clear` trong ô chat:
1. `/compact` (có thể kèm hướng dẫn tóm tắt phía sau): app gọi đường nén tại chỗ của phiên hiện tại (cùng đường nút "Nén"), không gửi chữ `/compact` như tin nhắn thường. Không hỗ trợ thì báo lý do như nút Nén.
2. `/clear`: tạo **phiên mới trống** cùng thư mục, account, model và chế độ quyền, chuyển chat sang phiên mới. Phiên cũ giữ nguyên (không xoá, không lưu trữ tự động). Không đưa nội dung phiên cũ vào phiên mới.
3. Chỉ nhận lệnh khi là toàn bộ tin nhắn (sau khi cắt khoảng trắng đầu/cuối), không phân biệt hoa thường; `/compactx`, `xin /clear`, nội dung nhiều dòng thì gửi như tin thường. Trong khối mã hoặc khi có ảnh đính kèm thì không coi là lệnh.
4. Phiên đang chạy lượt, chờ quyền, hoặc đang nén: từ chối với thông báo như nút Nén, không mất nội dung đang gõ. Lệnh không được vào outbox hay hàng đợi terminal.
5. Áp dụng cho mọi backend app hỗ trợ; backend không hỗ trợ lệnh nào thì thông báo rõ và giữ nguyên chữ trong ô nhập.
6. Gợi ý lệnh khi người dùng gõ `/` ở đầu ô nhập (danh sách ngắn `/compact`, `/clear`).

## Test
Ca đúng/sai cú pháp, đang bận, backend không hỗ trợ, `/clear` tạo phiên mới đúng thuộc tính và không xoá phiên cũ, không đi vào outbox.

## Phạm vi file
app/lib/features/chat/*, app/lib/features/lanes/*, test tương ứng
