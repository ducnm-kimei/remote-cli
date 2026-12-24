---
id: "115"
title: Khởi động lại rc-bridge khi tiến trình đang chạy khác bản của app
phase: 1
depends: []
---
## Mục tiêu
Cập nhật rc-bridge bị đứt giữa chừng (file mới đã chép, tiến trình cũ còn chạy) phải tự sửa ở lần kết nối sau.

## Yêu cầu
- `/info` trả `scriptSha256` của code tiến trình đã nạp.
- App chỉ dùng lại tiến trình khi mã băm đó trùng bản đóng gói; thiếu hoặc khác thì khởi động lại.
- Lệnh dừng bridge được chờ 30 giây (daemon 15s + tiến trình con 3s), không dùng timeout SSH mặc định 10s.

## Phạm vi
`bridge/rc_bridge.py`, `bridge/tests/`, `app/lib/core/bridge/`, `app/test/core/bridge/`.

## Ngoài phạm vi
Hoãn khởi động lại khi đang có lượt chạy dở (giữ hành vi hiện có).
