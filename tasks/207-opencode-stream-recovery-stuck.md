---
id: "207"
title: "Luồng OpenCode tự nối lại không bị kẹt, danh sách ghi rõ backend đang nối lại"
phase: 6
depends: ["206"]
---
## Bối cảnh
Danh sách session xoay loading liên tục trong khi chat Claude vẫn chạy. Trên server, OpenCode vẫn khoẻ nhưng không có kết nối nào từ app, còn bridge thì có; nối lại toàn bộ thì OpenCode lên lại.

`BackendRecovery`: khi hẹn giờ nổ lúc lượt thử trước còn chạy, `retryNow` bỏ qua mà `_timer` không được xoá. Lượt đang chạy thất bại thì `failed()` thấy `_timer != null` và không lên lịch nữa: ngừng thử vĩnh viễn. Đã tái hiện bằng test; chưa có log iPhone để khẳng định đây là nguyên nhân duy nhất ngoài thực tế.

## Yêu cầu
1. Hẹn giờ đã nổ luôn được xoá, các lượt thử không chạy chồng nhau, và lỗi sau đó luôn lên lịch lại.
2. Dòng trạng thái của danh sách ghi tên phần đang nối lại (OpenCode, rc-bridge). Lọc theo CLI thì ẩn lỗi của backend khác.
3. Luồng sự kiện đứt thì không tự tải lại danh sách (không sửa được luồng, chỉ thêm tải cho bridge); lỗi tải danh sách vẫn tự tải lại.

## Nghiệm thu
Test cho từng mục; `flutter analyze` sạch; toàn bộ test đạt.

## Ngoài phạm vi
Bridge trả `/info` chậm (có lần trên 10 giây); file `opencode.password` bị thiếu trên server.
