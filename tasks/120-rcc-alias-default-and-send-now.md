---
id: "120"
title: Bật sẵn alias rcc khi cấu hình bridge; "Dừng và gửi ngay" không hỏi xác nhận
phase: 1
depends: ["087", "088"]
---
Người dùng đã quyết định, thay cho yêu cầu "alias mặc định tắt, phải xác nhận" của task 087/088.

## 1. Alias bật sẵn
- Khi app cấu hình server (`rcc --setup install`, gọi từ `bootstrap.dart` và `server/install.sh`), tự thêm alias như `alias-on` để người dùng chỉ cần gõ `claude` (và `opencode`, `agy`) như bình thường. Alias/hàm người dùng tự định nghĩa vẫn được giữ nguyên.
- Người dùng tắt (`alias-off`, công tắc trong app) thì **lần cài/kết nối sau không được bật lại**: lưu dấu từ chối trên server; `alias-on` xoá dấu. Gỡ cài đặt (`server/uninstall.sh`) vẫn dọn sạch alias và dấu.
- File cấu hình shell hỏng marker hoặc không ghi được: vẫn cài `rcc` bình thường, trả `error` để app hiển thị; không làm hỏng kết nối.
- Công tắc trong app hiển thị đúng trạng thái; bỏ câu "Mặc định tắt" và hộp xác nhận khi bật. Ghi chú trong giao diện: alias chỉ có hiệu lực với terminal mở sau đó.

## 2. Lệnh thường không được hỏng khi đi qua alias
Kiểm tra và đảm bảo bằng test: `rcc claude ...` chạy thẳng CLI (giữ nguyên tham số, mã thoát, stdin/stdout) khi không có TTY, với chế độ in một lần (`-p`/`--print`), `--version`, `--help`, các lệnh con quản trị (vd. `mcp`, `config`, `update`, `doctor`, `auth`), và khi rcc không dựng được hàng đợi (thiếu thành phần). Tương tự cho `opencode` và `agy`. Chỗ nào đã đúng thì chỉ cần test.

## 3. "Dừng và gửi ngay"
Ở phiên đang mở qua rcc, chọn "Dừng và gửi ngay" rồi bấm gửi là gửi luôn, **không có hộp xác nhận**. Hộp xác nhận khi huỷ một tin chưa rõ đã giao thì giữ nguyên.

## Phạm vi file
`bridge/rcc`, test của rcc trong `bridge/tests/`, `server/`, `app/lib`, `app/test`, `docs/`.
**Không sửa `bridge/rc_bridge.py`** (task khác đang sửa). Test không được ghi vào HOME thật.
Không chạy `scripts/verify.sh` (script tự chạy sau khi bạn xong).
