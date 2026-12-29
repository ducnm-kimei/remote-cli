---
id: "038"
title: Gửi ảnh trong chat lên server để agent phân tích
phase: 6
depends: ["023", "031"]
---
## Mục tiêu
Trong chat, người dùng chọn ảnh hoặc chụp ảnh màn hình, gửi kèm mô tả; app chuyển ảnh trực tiếp qua SSH lên server và agent của session đọc được ảnh để hỗ trợ chẩn đoán vấn đề. Không gửi ảnh qua dịch vụ trung gian bên ngoài.

## Yêu cầu
1. Thêm nút đính kèm ảnh trong ô soạn tin, dùng thư viện ảnh và camera trên iOS/Android. Hiển thị preview ảnh đã chọn, cho bỏ từng ảnh trước khi gửi; cho phép gửi ảnh cùng mô tả hoặc chỉ gửi ảnh. Huỷ picker không làm mất bản nháp.
2. Chỉ chuyển ảnh lên server sau khi người dùng bấm Gửi. Dùng kết nối SSH/SFTP của đúng server, lưu trong thư mục riêng theo session dưới working directory mà agent có quyền đọc; không ghi đè file trùng tên, không để đường dẫn do người dùng nhập thoát khỏi thư mục đích. Giới hạn kích thước/số lượng theo khả năng hiện có và báo lỗi tiếng Việt rõ ràng.
3. Đưa ảnh vào tin nhắn theo giao thức ảnh được backend hỗ trợ, không chỉ gửi tên file: agent phải nhận được ảnh để phân tích. Bổ sung capability `imageInput` (hoặc cơ chế tương đương) cho backend; bật nút đính kèm với backend hỗ trợ, backend chưa hỗ trợ thì ẩn/disable kèm lý do dễ hiểu. Không làm hỏng chat văn bản hay outbox hiện có.
4. Trạng thái tải lên/gửi hiển thị rõ. Nếu tải lên hoặc gửi thất bại, giữ ảnh và mô tả trong bản nháp để thử lại; retry không tạo nhiều bản upload không cần thiết. Không log nội dung ảnh, dữ liệu nhị phân, credential hoặc đường dẫn có thể chứa thông tin nhạy cảm.
5. Tin đã gửi hiển thị dấu hiệu có ảnh và tên file trong lịch sử chat; ảnh vẫn được agent truy cập trong lúc xử lý lượt. Không tự xoá file khi agent còn đang xử lý.
6. Dùng thư viện chọn ảnh có sẵn nếu phù hợp; nếu cần thêm dependency cho picker/camera, chỉ thêm package Flutter chuyên dụng, tối thiểu cần thiết và nêu package/lý do trong báo cáo.

## Phạm vi file
`app/lib/core/agents/**`, `app/lib/core/ssh/**`, `app/lib/core/opencode/**`, `app/lib/core/bridge/**`, `app/lib/features/chat/**`, model/lưu trữ tin nhắn liên quan, `app/pubspec.yaml` nếu cần dependency picker, test tương ứng. Chỉ sửa `bridge/**` nếu giao thức backend cần nhận ảnh qua bridge thay vì chuyển trực tiếp bằng SSH.

## Kiểm thử
- Unit/widget: chọn, bỏ ảnh; huỷ picker giữ nguyên bản nháp; hiển thị preview và trạng thái gửi; tin text-only vẫn hoạt động.
- Fake SSH/SFTP và backend: ảnh được chuyển đúng server/session, prompt gửi chứa attachment theo giao thức backend; lỗi upload/gửi giữ nguyên bản nháp và retry không upload trùng không cần thiết.
- Kiểm tra từng backend đã bật capability: backend hỗ trợ nhận ảnh; backend không hỗ trợ không cho gửi ảnh và có thông báo rõ.
- Smoke với ảnh kiểm thử không nhạy cảm: gửi kèm yêu cầu mô tả ảnh đến agent trên backend hỗ trợ và xác nhận câu trả lời dựa trên nội dung ảnh.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Ảnh được gửi qua SSH tới đúng server và agent backend hỗ trợ thực sự đọc được nội dung ảnh; báo cáo nêu backend đã thử và kết quả.

## Ngoài phạm vi
- Gửi video, tài liệu hoặc tệp tuỳ ý.
- Chỉnh sửa/markup ảnh trong app.
