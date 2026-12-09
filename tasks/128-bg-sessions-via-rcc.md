---
id: "128"
title: Phiên nền `claude --bg` (do daemon của Claude sinh) cũng phải điều khiển được qua rcc
phase: 1
depends: ["125"]
---
## Vấn đề (đã điều tra trên server thật)
Một phiên do app mở (chạy `claude -p --input-format stream-json`, không tty) mở phiên con bằng `claude --bg`. Phiên con có `kind: "bg"` trong registry `~/.claude*/sessions/<pid>.json` và chạy dưới `claude bg-spare` / `claude bg-pty-host` do `claude daemon run` sinh (ppid=1, pty riêng, socket ở `/tmp/cc-daemon-<uid>/<hash>/`). Nó không đi qua wrapper `link-bin` nên không có rcc: app không gửi tin, không ngắt, không xếp hàng được. Task 125 chỉ bọc rcc khi stdin/stdout là tty, nên cũng bỏ lọt trường hợp này (Bash tool không có tty).

Claude Code 2.1.x có `claude attach <id|name>` (mở phiên nền vào terminal hiện tại), `claude agents --json` (liệt kê, chạy được không cần terminal), `claude logs`, `claude stop`, `claude respawn`.

## Yêu cầu
1. Mỗi phiên nền (`kind: "bg"` trong registry, hoặc xuất hiện trong `claude agents --json`) phải có một tiến trình **`rcc claude attach <id>`** chạy trong pty riêng, tách khỏi terminal (không cần tty của người gọi), để rcc điều khiển đầu vào như phiên thường: gửi tin, hàng đợi terminal, "Dừng và gửi ngay", ngắt.
2. Bridge phát hiện phiên nền đang chạy chưa có rcc attach (theo registry và `claude agents --json`, đúng tài khoản/config dir) và tự dựng rcc attach cho nó, mỗi phiên tối đa một, không lặp khi bridge quét lại; chết thì dựng lại khi phiên còn sống. Cũng làm khi wrapper `link-bin` thấy lệnh `claude --bg`.
3. Phiên nền được gắn quan hệ cha-con với phiên đã mở nó (nếu biết opener) và hiện trong app như phiên con có thể tương tác.
4. Không tắt, không `respawn`, không thay đổi daemon hay phiên nền của người dùng ngoài việc attach. Attach thất bại (CLI cũ không có lệnh, không có pty) thì bỏ qua, ghi một dòng log không chứa nội dung, không lỗi.
5. Khi app "Đóng phiên" một phiên nền thì dùng `claude stop <id>` đúng tài khoản thay vì SIGTERM tiến trình daemon; không bao giờ dừng `claude daemon run`, `bg-spare` còn rảnh, hay phiên khác.
6. Không ghi nội dung prompt vào log. Không đổi shell hay config của người dùng.

## Test
Dùng binary `claude` và rcc giả, thư mục registry giả. Ca: phiên `kind: bg` chưa có attach -> dựng attach; đã có -> không dựng lại; attach chết -> dựng lại; CLI không có `attach` -> bỏ qua; đóng phiên nền gọi `claude stop`; không đụng daemon hay spare.

## Phạm vi file
bridge/rc_bridge.py, bridge/rcc, bridge/tests/*
