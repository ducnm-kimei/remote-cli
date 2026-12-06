---
id: "066"
title: Giữ session Claude được lưu trữ thủ công khi đồng bộ lại danh sách
phase: 6
depends: ["057"]
---
## Mục tiêu
Sửa lỗi session Claude vừa được người dùng lưu trữ thủ công đã tự xuất hiện lại trong danh sách chính.

## Bối cảnh và nguyên nhân
Bridge dùng `updatedAt`/mtime transcript làm tín hiệu tự khôi phục cho cả lưu trữ tự động và thủ công, ở cả `apply_flags` và bộ quét `auto_archive`. Một cập nhật metadata sau thao tác lưu trữ cũng có thể xoá cờ thủ công và phát `session.updated` đưa phiên trở lại danh sách.

## Phạm vi
- `bridge/rc_bridge.py`: điều kiện tự khôi phục cờ lưu trữ.
- `bridge/tests/test_auto_archive.py`: kiểm thử hồi quy đọc danh sách, quét, khởi động lại và thao tác khôi phục/gửi tin.
- `app/test/features/lanes/auto_archive_test.dart`: kiểm tra cờ lưu trữ thủ công qua phản hồi PATCH, SSE và làm mới trên mobile.
- `tasks/066-manual-archive-stays-archived.md`: đặc tả và kết quả kiểm tra.

## Yêu cầu
1. `archivedBy: manual` phải được giữ qua đọc chi tiết, đọc lịch sử, heartbeat, làm mới danh sách và quét nền, kể cả khi mtime/metadata hoặc tin đến muộn thay đổi. Quyết định thủ công chỉ được thay đổi bằng Khôi phục hoặc gửi một lượt mới từ app.
2. Lưu trữ tự động tiếp tục tự khôi phục khi có hoạt động mới. Bridge cũ không có `archivedBy` giữ tương thích.
3. Giữ chặn lưu trữ phiên đang chạy/chờ; không sửa hoặc xoá transcript, không thay đổi secret, không đổi trạng thái các phiên thật để kiểm thử.
4. Bridge được đóng gói sẵn trong app; bản mobile sẽ mang cùng bản sửa khi build. Theo yêu cầu bổ sung của người dùng: không cài hoặc chạy app trên iPhone 16 Pro Max.

## Tiêu chí nghiệm thu
- Kiểm thử hồi quy tái hiện lỗi trước bản sửa và xanh sau bản sửa, với dữ liệu giả trong repo.
- Khôi phục thủ công và gửi tin mới từ app vẫn hoạt động; lưu trữ tự động không thay đổi.
- Dart kiểm tra phiên ghim lưu trữ thủ công không bị app tự khôi phục khi nhận SSE hoặc tải lại danh sách.
- Chạy `scripts/verify.sh` một lần cuối và build iOS Simulator nếu môi trường hỗ trợ; ghi rõ lỗi môi trường hoặc lỗi có sẵn.

## Ngoài phạm vi
Cài app lên thiết bị thật; thay đổi dữ liệu phiên thật; triển khai task khác hoặc sửa những thay đổi đang có của người dùng.

## Yêu cầu bổ sung
Sau khi kiểm tra simulator, tạo PR, review và merge vào `main` theo yêu cầu bổ sung của người dùng ngày 2026-12-06. Dùng nhánh task từ `origin/main`, chỉ đưa đúng file của task vào PR; giữ nguyên các thay đổi khác trong checkout hiện tại.

## Kết quả kiểm tra (2026-12-06)
- Review trên `origin/main` tại `805271c04d5e4c38de06398311ef0a9e9e241549`: đạt, đúng phạm vi bốn file của task.
- `scripts/verify.sh`: `VERIFY: OK`; Flutter 1.101 test đạt, 2 bỏ qua; Python chạy 169 test, 3 bỏ qua, kết quả `OK`.
- `flutter build ios --simulator --debug --no-pub`: thành công, tạo `build/ios/iphonesimulator/Runner.app`.
- Hồi quy bao phủ lưu trữ thủ công qua đọc lịch sử, heartbeat, quét nền, khởi động lại, metadata/tin đến muộn; khôi phục chủ động và gửi lượt mới; PATCH/SSE/refresh của phiên ghim trên app.
- Kiểm thử sử dụng fixture. Không cài hoặc chạy app trên iPhone 16 Pro Max.
