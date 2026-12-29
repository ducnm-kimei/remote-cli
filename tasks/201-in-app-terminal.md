---
id: "201"
title: Terminal trong app (gõ và chạy lệnh qua SSH)
phase: 5
depends: []
---
## Mục tiêu
Người dùng mở được một terminal thật (kiểu Termius) ngay trong app, gõ lệnh, chạy, trả lời được lời hỏi mật khẩu của `sudo`, y/n và dùng được TUI (`vim`, `top`). Ưu tiên kết nối và hoạt động trơn tru.

## Phạm vi (được phép sửa)
- `app/pubspec.yaml`, `app/pubspec.lock`
- `app/lib/core/ssh/ssh_connector.dart`, `app/lib/core/ssh/dartssh_connector.dart`
- `app/lib/core/connection/dual_ssh_connection.dart`
- `app/lib/features/terminal/` (mới)
- `app/lib/router.dart`
- `app/lib/features/chat/chat_screen.dart`, `app/lib/features/servers/server_list_screen.dart` (chỉ thêm lối vào)
- `app/test/`

## Yêu cầu chi tiết

### SSH PTY
- Đã có `SshPtyConnection.openPty` / `SshPtySession` (đang dùng cho đăng nhập CLI). Tái sử dụng, không viết đường SSH thứ hai.
- Thêm chiều cao lúc mở và đổi kích thước (`SSHSession.resizeTerminal` của dartssh2). Luồng đăng nhập CLI và các fake trong test hiện có phải giữ nguyên hành vi (thêm tham số tuỳ chọn hoặc interface riêng).
- `DualSshConnection` chuyển tiếp đủ tham số mới.
- Lệnh mở: chuyển vào thư mục được yêu cầu (dùng `shellQuote`; thư mục không tồn tại thì ở lại HOME) rồi `exec "${SHELL:-/bin/sh}" -l`. TERM `xterm-256color`. Chạy đúng cả khi login shell của server là zsh, bash hoặc fish (bọc trong `/bin/sh -c`).

### Phiên terminal
- Controller riverpod giữ phiên theo (serverId, thư mục). Rời màn hình **không** đóng shell; quay lại thấy nguyên nội dung.
- Giải mã UTF-8 theo luồng (ký tự nhiều byte bị cắt giữa hai gói không được vỡ). Scrollback giới hạn (khoảng 5000 dòng).
- Ghi vào PTY theo đúng thứ tự phím gõ.
- Trạng thái rõ ràng: đang mở / đang chạy / đã kết thúc (kèm exit code) / mất kết nối / lỗi mở. Khi đã kết thúc hoặc mất kết nối: hiện thông báo và nút "Mở phiên mới"; không tự chạy lại lệnh nào.
- Ngắt kết nối server hoặc xoá server thì đóng phiên và giải phóng. SSH nối lại (đối tượng connection mới) thì phiên cũ chuyển "mất kết nối".
- Nút "Đóng terminal" đóng hẳn phiên.

### Màn hình
- Dùng package `xterm` (pub.dev). Nếu không tương thích với Flutter hiện tại, ghi rõ lý do trong báo cáo trước khi chọn phương án khác.
- Toàn màn hình, tự tính cols/rows theo kích thước, resize khi xoay máy và khi bàn phím hiện/ẩn. Bàn phím không che dòng đang gõ.
- Thanh phím phụ trên bàn phím: Esc, Tab, Ctrl (giữ trạng thái cho phím kế tiếp), ↑ ↓ ← →, `|`, `/`, `-`, `~`, Dán; nút ẩn/hiện bàn phím. Cuộn ngang được trên máy hẹp.
- Chọn chữ và copy được. Gõ tiếng Việt (bộ gõ iOS) không bị mất hoặc lặp ký tự.
- Bàn phím tắt autocorrect, gợi ý, tự viết hoa, smart quotes/dashes.

### Lối vào
- Menu ⋯ của chat: mục "Terminal trong app", mở tại thư mục của phiên. Khác với mục "Mở trên terminal PC" đang có (giữ nguyên mục đó). Hiện cho mọi backend khi server đang kết nối.
- Menu ⋮ của server ở danh sách server: mục "Terminal", mở tại HOME. Chỉ hiện khi server đang kết nối.

### Bảo mật
- Không log, không lưu xuống đĩa, không đưa vào outbox/nháp bất kỳ nội dung vào/ra nào của terminal; thông báo lỗi không chứa nội dung đó.
- Không tự điền mật khẩu.

## Tiêu chí nghiệm thu
- Test controller với PTY giả: mở (đúng lệnh, thư mục có dấu cách và dấu nháy được quote an toàn), ghi đúng thứ tự, resize, UTF-8 bị cắt giữa gói, exit, mất kết nối, đóng, rời màn rồi quay lại giữ phiên.
- Widget test: thanh phím phụ gửi đúng byte (gồm Ctrl+C = 0x03, mũi tên); hai lối vào xuất hiện đúng điều kiện.
- `flutter analyze` sạch, `flutter test` xanh, test đăng nhập CLI cũ vẫn xanh.

## Ngoài phạm vi
Nút chuyển lệnh từ tin nhắn chat sang terminal, `tmux`/giữ lệnh khi rớt mạng, nhiều tab, SFTP, tự điền mật khẩu. Không sửa `bridge/`.
