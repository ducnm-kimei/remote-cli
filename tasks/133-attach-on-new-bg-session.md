---
id: "133"
title: Dựng rcc attach ngay khi phiên nền mới xuất hiện (không chờ quét 5 phút)
phase: 1
depends: ["130", "131"]
---
## Vấn đề (đã đo trên server thật)
Workflow tạo phiên `claude --bg` mới mỗi lần handoff (khoảng mỗi giờ mỗi lane). Phiên mới (ví dụ bắt đầu 21:32:55) đến 21:37 vẫn chưa có `rcc claude attach`, vì `BackgroundAttachments.sync` chỉ chạy trong `refresh_snapshot` (quét 300 giây). Task 130 thêm `LiveSessionWatcher` (1,5 giây) phát `session.created` nhưng không gọi `sync`.

## Yêu cầu
1. Khi `LiveSessionWatcher` (hoặc thông báo `notify.sock` đã xác minh) phát hiện một phiên Claude **`kind: bg` mới có tiến trình sống** (registry đúng tài khoản, pid sống, khớp `procStart`), bridge dựng `rcc claude attach` cho đúng phiên đó **ngay**, trong vài giây, đi qua cùng đường và cùng quy tắc của `BackgroundAttachments` (id ngắn, `PATH`, tối đa một attach mỗi phiên, thử lại có giới hạn, chỉ phiên có tiến trình sống). Không chạy lại toàn bộ `refresh_snapshot` hay quét nặng.
2. Phiên bg đổi từ trạng thái không có tiến trình sang có (ví dụ vừa được daemon cấp pid) cũng kích hoạt tương tự. Phiên đã có attach sống thì không dựng lại.
3. Nếu `claude agents --json` cần để lấy id ngắn thì gọi **một lần** cho cả đợt thay đổi (có giới hạn tần suất, ví dụ không quá một lần mỗi 5 giây mỗi tài khoản), có timeout, và không giữ `Bridge.lock` khi chạy.
4. Giữ nguyên lần quét định kỳ như lưới an toàn. Không tăng tải: số lần gọi CLI và `stat` có giới hạn.
5. Áp dụng cho mọi CLI mà bridge đã biết dựng attach/wrapper; hiện chỉ Claude có phiên nền kiểu này, các CLI khác giữ nguyên.
6. Log một dòng `sessions.bg_attach trigger=watcher` khi kích hoạt, không chứa nội dung.

## Test
Registry giả: thêm file bg mới -> attach được dựng trong ≤3 giây mà không cần `refresh_snapshot`; đã có attach -> không dựng lại; pid chết -> không dựng; nhiều phiên cùng lúc -> một lần `agents --json` trong giới hạn tần suất; `agents --json` treo -> timeout, không khoá bridge.

## Phạm vi file
bridge/rc_bridge.py, bridge/tests/*
