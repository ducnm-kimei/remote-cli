---
id: "159"
title: Mỗi tin nhắn trong khung chat hiện giờ gửi, người dùng biết tin đó xảy ra lúc nào
phase: 5
depends: []
---
## Mục tiêu
Trong khung chat của một phiên, mỗi tin nhắn (người dùng, trợ lý, thẻ công cụ/tiến trình) cho người dùng thấy **giờ của tin đó**. Hiện app không vẽ giờ nào (`app/lib/features/chat/` chỉ đọc `createdAt` để gom nhóm, không hiển thị).

## Quyết định sản phẩm (người dùng yêu cầu 11/12/2026)
- Hiện giờ vào các tin nhắn nằm trong session chat để người dùng biết.

## Phạm vi (file/thư mục được phép sửa)
`app/lib/features/chat/`, `app/lib/ui/`, `app/test/features/chat/`.

## Yêu cầu chi tiết
1. Giờ lấy từ `createdAt` của tin (đã có trong model), hiển thị theo **múi giờ của máy**, dạng `HH:mm`. Tin không phải của hôm nay thì thêm ngày ngắn (`dd/MM HH:mm`); tin năm khác thêm năm.
2. Vị trí: chữ nhỏ, màu phụ, ở góc dưới của bong bóng tin (người dùng và trợ lý); thẻ công cụ/tiến trình/`workerTask` hiện giờ ở dòng phụ của thẻ. Không làm bong bóng rộng ra hay đổi bố cục khi giờ dài.
3. Tin liên tiếp của cùng một bên trong cùng phút: chỉ tin cuối nhóm hiện giờ (tránh lặp), trừ khi cách nhau qua ranh giới ngày thì có dải ngày.
4. Tin đang stream: giờ là lúc bắt đầu; không nhảy vị trí/cuộn khi giờ xuất hiện.
5. Tin chưa có `createdAt` hợp lệ: không hiện giờ, không lỗi.
6. Không thêm trường bridge mới; không log nội dung.

## Tiêu chí nghiệm thu
Mỗi test mới đỏ trước khi sửa, xanh sau khi sửa (test widget):
- Tin người dùng và tin trợ lý có giờ `HH:mm` đúng múi giờ máy (đặt múi giờ giả trong test).
- Tin hôm qua hiện `dd/MM HH:mm`; tin cùng nhóm cùng phút chỉ hiện giờ ở tin cuối.
- Thẻ công cụ và thẻ `workerTask` hiện giờ ở dòng phụ.
- `createdAt` thiếu/không hợp lệ: không crash, không hiện giờ.
- Tin stream: thêm giờ không làm đổi vị trí cuộn.
- Các test hiện có vẫn đạt; chỉ sửa test trái luật mới và liệt kê trong báo cáo.

## Ngoài phạm vi
Thay đổi bridge, danh sách phiên, định dạng ngày trong màn hình khác.
