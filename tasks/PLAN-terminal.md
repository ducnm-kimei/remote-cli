# Kế hoạch: màn Terminal trong app

Trạng thái: chờ người dùng duyệt. Chưa viết đặc tả task, chưa giao opencode.

## Mục tiêu
Làm được trên điện thoại những việc CLI bắt chạy trực tiếp ở terminal: `sudo`, nhập mật khẩu, xác nhận y/n, đăng nhập, TUI.

## Quyết định đề xuất: màn terminal thật kiểu Termius
Không làm dạng tin nhắn:
- Lời hỏi mật khẩu của `sudo`, y/n, menu chọn, `vim`/`top` cần PTY; dạng tin nhắn không hiển thị đúng được.
- Ô chat có lịch sử, nháp và hàng đợi gửi, mật khẩu gõ vào đó dễ bị lưu lại.

Phần lấy từ chat: nút "Mở trong terminal" trên khối lệnh trong tin nhắn, dán sẵn lệnh và **không tự nhấn Enter**.

## Thiết kế
- Lối vào: menu ⋯ của chat ("Mở terminal", đứng tại thư mục của phiên) và menu ⋮ của server.
- Đường đi: app → SSH PTY thẳng tới server, dùng `openPty` sẵn có. Không sửa bridge.
- Widget: package `xterm` (Dart, bản 4.0.0 từ 02/2024). Rủi ro: ít cập nhật, gõ tiếng Việt / bàn phím iOS có thể lỗi. Phương án dự phòng: xterm.js trong `webview_flutter` (đã có trong app).
- Thanh phím phụ: Esc, Tab, Ctrl, Alt, mũi tên, `|` `/` `-` `~`, Dán.
- Rời màn hình không đóng shell; có nút "Đóng terminal" riêng.

## Quyền root và mật khẩu
- Không có "chế độ root" riêng: gõ `sudo …` và nhập mật khẩu như trên máy tính. User SSH phải có quyền sudo.
- App không lưu, không log nội dung terminal; bàn phím tắt autocorrect và gợi ý.
- `sudo` mặc định nhớ mật khẩu theo từng tty: nhập ở terminal này **không** cấp quyền root cho agent đang chạy. Lệnh cần root phải chạy trong terminal.

## Task
| Task | Nội dung | Phụ thuộc | Nghiệm thu |
|---|---|---|---|
| 201 | PTY: chiều cao, đổi kích thước, mở login shell tại thư mục; controller giữ phiên | — | Unit test mở / ghi / resize / đóng |
| 202 | Màn terminal + thanh phím phụ, copy/dán, cỡ chữ | 201 | Trên iPhone thật: `sudo -k; sudo true`, `vim`, `top`, gõ tiếng Việt |
| 203 | Lối vào từ menu chat, menu server, khối lệnh trong tin nhắn | 202 | Mở đúng thư mục; lệnh dán không tự chạy |
| 204 | Giữ phiên bằng `tmux` (nếu server có) và nối lại sau khi rớt mạng | 202 | Tắt Wi-Fi rồi bật lại, lệnh đang chạy vẫn còn |

Trước 204: rớt SSH là mất shell, màn hình phải báo rõ và cho mở phiên mới.

## Ngoài phạm vi
SFTP/quản lý file, nhiều tab terminal, gõ vào phiên CLI đang chạy sẵn, tự điền mật khẩu sudo.
