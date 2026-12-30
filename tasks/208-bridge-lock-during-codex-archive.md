---
id: "208"
title: "Bridge không khoá mọi yêu cầu khi dọn phiên Codex, bớt ghi đĩa khi kiểm tra cây phiên"
phase: 6
depends: []
---
## Bối cảnh
Đo trên server thật ngày 30/12 (chỉ đọc):
- Khoảng mỗi 60 giây `CodexAdapter.archive_inactive` giữ `Bridge.lock` suốt lượt dọn, gồm cả kiểm tra cây phiên: trung bình 6,6 giây, lâu nhất 18,3 giây (670 lượt). Mọi route cần khoá, kể cả `/info`, đứng chờ và nhả ra cùng lúc; app chỉ chờ `/info` 3 giây.
- Bước quan hệ trong `bridge.reap` khoảng 1,65 giây mỗi lượt. Mỗi quan sát ghi lại dù không đổi; mỗi lần đóng kết nối cuối, SQLite checkpoint, fsync và xoá WAL (khoảng 10 ms). Việc tạo/xoá WAL còn đổi mtime thư mục `links`, làm `import_files()` đọc lại mọi file.

## Yêu cầu
1. Dọn Codex: chọn ứng viên và quyết định lưu trữ dưới khoá ngắn; kiểm tra quan hệ và tiến trình ngoài khoá; kiểm tra lại hoạt động, lượt xem, quyền đang chờ ngay trước khi lưu trữ. Chỉ một lượt dọn chạy mỗi lúc.
2. `observe`, `observe_many`, `check` không ghi khi trạng thái không đổi; cửa sổ im 5 phút giữ nguyên hành vi.
3. Bridge giữ một kết nối SQLite rảnh tới sổ quan hệ.
4. Tăng phiên bản bridge lên 1.6.6 và đóng gói lại asset của app.

## Nghiệm thu
Test: `/info` trả lời ngay khi lượt dọn đang kiểm tra chậm; hoạt động mới trong lúc kiểm tra huỷ việc lưu trữ; kiểm tra lặp lại không lấy khoá ghi; WAL không bị xoá/tạo lại. Toàn bộ test bridge và app đạt.

## Ngoài phạm vi
Cập nhật bridge đang chạy trên server (cần người dùng đồng ý vì phải khởi động lại).
