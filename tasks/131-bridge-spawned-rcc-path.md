---
id: "131"
title: rcc do bridge dựng không tìm thấy CLI vì PATH của bridge thiếu ~/.local/bin
phase: 1
depends: ["129"]
---
## Vấn đề (đã tái hiện trên server Linux thật)
Bridge khởi động qua SSH bằng shell đăng nhập không tương tác nên `PATH` của nó không có `~/.local/bin` (chỉ `/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/usr/games:/usr/local/games:/snap/bin`). Claude nằm ở `~/.local/bin/claude`. Bridge tự tìm được binary bằng `find_claude()` cho các phiên của chính nó, nhưng khi dựng `rcc claude attach <id>` (task 128/129), `rcc` tìm `claude` qua `PATH` và không thấy: thoát mã 65 sau ~0,1 giây. Log bridge lặp `sessions.bg_attach status=failed code=65` mỗi 1,5 giây. Thêm `~/.local/bin` vào `PATH` rồi chạy lại cùng lệnh thì attach chạy bình thường.

## Yêu cầu
1. Khi bridge dựng bất kỳ tiến trình `rcc <cli> ...` (attach phiên nền và mọi chỗ khác bridge tự gọi rcc), môi trường phải có `PATH` chứa **thư mục của binary CLI mà bridge đã tìm được** cho đúng CLI đó (Claude, Codex, Antigravity, OpenCode), đặt đầu `PATH`, không trùng lặp. Thêm `~/.local/bin` nếu tồn tại. Không bỏ các mục `PATH` sẵn có.
2. Đồng thời để `rcc` tự bền hơn: khi không tìm thấy CLI qua `PATH`, `rcc` thử các vị trí chuẩn (`~/.local/bin`, thư mục binary mà bridge truyền qua biến môi trường riêng) trước khi thoát; thoát mã 65 thì in **một dòng lỗi ngắn nêu rõ "không tìm thấy <cli>"** ra stderr (không chứa nội dung phiên).
3. Log bridge khi attach thất bại có thêm nguyên nhân phân loại (`reason=cli_not_found|no_pty|other`), không tăng tần suất log. Retry giữ quy tắc task 129 (giới hạn, giãn cách tăng dần); không lặp mỗi 1,5 giây vô hạn: nếu lỗi `cli_not_found` thì dừng thử cho tới khi bridge khởi động lại hoặc đường dẫn CLI đổi.
4. Không đổi quyền, không sửa shell hay config của người dùng; không dùng đường dẫn tuyệt đối cứng của người dùng trong mã (lấy từ binary đã tìm được).

## Test
Binary `claude`/`rcc` giả nằm ngoài `PATH` của tiến trình bridge: attach vẫn chạy vì bridge truyền `PATH` đúng; CLI không tồn tại thì `reason=cli_not_found`, dừng thử, không lặp nhanh; `PATH` không bị trùng lặp; các mục sẵn có được giữ.

## Phạm vi file
bridge/rc_bridge.py, bridge/rcc, bridge/tests/*
