---
id: "125"
title: Mọi phiên con chạy tương tác đều qua rcc để app điều khiển được
phase: 1
depends: ["121"]
---
## Vấn đề
Khi một phiên (do app mở hoặc từ terminal) chạy `claude`/`agy`/`opencode` bên trong, tiến trình con đó không qua `rcc` nên app không gửi tin, không ngắt, không xếp hàng được; chuyển account và đóng phiên cũng bị kẹt. Hiện bridge chỉ đặt wrapper `link-bin` (`track_cli` trong `bridge/rc_bridge.py`) để ghi nhận, rồi chạy thẳng binary.

## Yêu cầu
1. Trong `track_cli`, khi lần chạy là **tương tác** (không `-p/--print`, không `opencode run`) và có tty ở stdin/stdout, chạy binary **qua rcc** (cùng cơ chế và cờ như alias `claude` của người dùng; xem `bridge/rcc`), thay vì chạy trực tiếp. Giữ nguyên toàn bộ tham số, cwd, môi trường (kể cả `RC_CLAUDE_ACCOUNT`) và mã thoát.
2. Không bọc lồng: nếu tiến trình cha đã chạy trong rcc (có biến môi trường hoặc dấu hiệu đã có trong rcc) thì phiên con vẫn phải có rcc riêng cho chính nó, nhưng không được bọc hai lần cho cùng một tiến trình.
3. Không tty (headless) hoặc rcc chưa cài: chạy như hiện nay, không lỗi, không treo. Phiên headless không có đầu vào nên không cần rcc.
4. rcc phải liên kết phiên con với đúng ID phiên con (không nhầm với phiên cha), để hàng đợi terminal và "Dừng và gửi ngay" của task 088/121 dùng được.
5. `--resume X --fork-session` vẫn được ghi nhận đúng là phiên khác X.
6. Không ghi nội dung prompt vào log; không thay đổi shell/config của người dùng.

## Test
Dùng binary và rcc giả. Ca: tương tác có tty -> qua rcc; `-p` -> không qua rcc; không tty -> không qua rcc; rcc không cài -> chạy thẳng; tham số/môi trường/mã thoát được giữ; không bọc hai lần.

## Phạm vi file
bridge/rc_bridge.py, bridge/rcc, bridge/tests/*
