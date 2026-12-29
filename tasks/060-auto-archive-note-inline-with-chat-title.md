---
id: "060"
title: Dòng "Tự lưu trữ sau N phút không hoạt động" quá to và chiếm một hàng riêng — thu nhỏ, đặt cùng hàng với tiêu đề "Chat"
phase: 6
depends: ["057"]
---
## Bối cảnh (người dùng 2026-12-06 18:55)
> Đã được thay thế bởi task 067 theo phản hồi mới khi test mobile: bỏ hẳn dòng nhắc tự lưu trữ, không chuyển lên cạnh tiêu đề Chat. Không triển khai đặc tả cũ bên dưới.

Khi chọn một server ở tab Chat, widget `AutoArchiveServerInfo` (`app/lib/features/lanes/auto_archive_server_info.dart`) in "Tự lưu trữ sau N phút không hoạt động" (hoặc "Tự lưu trữ đang tắt") thành một dòng chữ cỡ thường, có padding riêng, nằm ngay đầu danh sách (`global_lanes_screen.dart` ~dòng 288, và `lanes_screen.dart` ~dòng 176). Nó chiếm cả một hàng và đẩy danh sách xuống. Người dùng muốn chữ **nhỏ lại và nằm cùng hàng với chữ "Chat"** (tiêu đề `GroupedPage`).

## Yêu cầu
1. Chữ nhỏ (cỡ chú thích, ví dụ `caption`/12pt, màu phụ `secondaryLabel`), một dòng, cắt bằng `…` nếu dài, không xuống dòng.
2. Đặt cùng hàng với tiêu đề "Chat": ngay cạnh/sau chữ "Chat" ở phía trái, căn đáy chữ (baseline) với tiêu đề; các nút "Sửa" và "＋ Session mới" bên phải giữ nguyên. Nếu không đủ chỗ trên màn hẹp (iPhone SE), chữ này co lại/ẩn bớt chứ không đẩy các nút ra khỏi màn hình hay làm tiêu đề xuống dòng.
3. Bỏ hàng riêng ở đầu danh sách (không còn khoảng trống thừa). Khi không chọn server cụ thể (Tất cả) hoặc chưa biết `autoArchiveMinutes` thì không hiện gì, như hiện nay.
4. Áp dụng nhất quán cho cả `global_lanes_screen.dart` và `lanes_screen.dart` (màn của một server), dùng chung một widget; có thể thêm tham số hoặc tách widget nhỏ. Mở rộng `GroupedPage` bằng một tham số tuỳ chọn (ví dụ `titleSubtitle`/`titleAccessory`) thay vì hack bằng Stack.
5. Giữ nguyên nội dung chữ và logic (`minutes == 0` → "Tự lưu trữ đang tắt"). Không đổi hành vi tự lưu trữ.

## Phạm vi file
`app/lib/features/lanes/auto_archive_server_info.dart`, `app/lib/features/lanes/global_lanes_screen.dart`, `app/lib/features/lanes/lanes_screen.dart`, `GroupedPage` (`app/lib/ui/**`), test widget tương ứng.

## Kiểm thử
- Widget: chọn một server có `autoArchiveMinutes = 5` → tìm thấy chữ nhỏ trong cùng hàng tiêu đề "Chat" (cùng ancestor hàng tiêu đề), không còn widget `AutoArchiveServerInfo` trong danh sách cuộn.
- Widget: `autoArchiveMinutes = 0` → "Tự lưu trữ đang tắt"; `null` hoặc "Tất cả" → không hiện.
- Widget: màn hẹp 320pt → không overflow, hai nút bên phải vẫn hiển thị đủ.
- Golden hoặc kiểm tra cỡ chữ nhỏ hơn cỡ chữ thân của danh sách.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Chữ tự lưu trữ nhỏ, cùng hàng với "Chat", không còn hàng riêng ở đầu danh sách, không overflow trên màn hẹp.
