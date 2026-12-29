---
id: "198"
title: "Hiện chi tiết lỗi socket và đường hầm SSH để chẩn đoán trên máy thật"
phase: 6
depends: []
---
## Bối cảnh
Trên iPhone thật, mọi request qua đường hầm SSH (cả opencode lẫn rc-bridge, nhiều server) báo "lỗi socket"
hoặc "không tải được danh sách", trong khi lệnh SSH exec vẫn chạy. Server không nhận được request.
Bản release không xem được `developer.log`, nên cần hiện nguyên nhân ngay trên UI. Đây là bản chẩn đoán tạm.

## Phạm vi (chỉ sửa trong đây)
`app/lib/**`, `app/test/**`. Không sửa `bridge/**`, `app/ios/**`, `scripts/**`.

## Yêu cầu
1. Thêm một bộ ghi nhỏ trong bộ nhớ (ví dụ `app/lib/core/connection/tunnel_diagnostics.dart`) giữ tối đa 3 sự cố
   gần nhất của đường hầm: thời điểm (HH:mm:ss), bước, cổng đích, kiểu và thông điệp exception (cắt còn 160 ký tự).
2. Ghi sự cố ở mọi chỗ hiện đang nuốt hoặc chuyển tiếp lỗi trên đường hầm:
   - `connection_forwarder.dart`: khối `catch` của `_pipe` (mở kênh lỗi, quá `channelTimeout`), lỗi đọc/ghi của socket
     cục bộ và của kênh SSH, `onError` của `server.listen`.
   - `dual_ssh_connection.dart`: `_RoutedChannel._fail` (kèm đường urgent hay bulk, và đường đó có `active` hay không).
3. Với lỗi loại `socket`, `transport`, `timeout`: `OpencodeRequestFailure.description` (file `request_failure.dart`)
   nối thêm thông điệp exception gốc (kể cả `osError.errorCode` và cổng nếu là `SocketException`), rồi sự cố đường hầm
   mới nhất nếu có.
4. Dòng "không tải được danh sách" trên màn Chat và lỗi tải tài khoản Claude: nối thêm cùng chi tiết đó, ngắn gọn.
5. Không đưa mật khẩu, khoá, header Authorization hay query string vào thông điệp. Chỉ lấy path.
6. Không đổi hành vi kết nối, timeout hay retry.

## Tiêu chí nghiệm thu
1. `flutter analyze` sạch; test trong `app/test/core/connection` và `app/test/core/opencode` đạt
   (cập nhật test nào so chuỗi thông báo nếu cần).
2. Có test: kênh SSH mở lỗi thì bộ ghi có một sự cố đúng bước và mô tả lỗi chứa thông điệp đó.
3. Báo cáo liệt kê file đã sửa.
