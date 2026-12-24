---
id: "123"
title: Bridge không khởi động được trên Linux có shell mặc định là zsh
phase: 1
depends: []
---
## Vấn đề
Trên một server Linux có `$SHELL=/usr/bin/zsh`, app cài và kết nối lại nhiều lần nhưng bridge không bao giờ chạy (log không có `bridge.started` sau lần dừng cuối, không có tiến trình nghe cổng 4097). Claude không kết nối được.

## Nguyên nhân đã tái hiện
`RcBridgeBootstrap.startCommand` ở nhánh không phải Darwin chạy `${SHELL} -lc` với `exec 3<&0` và `nohup python3 rc_bridge.py --port 4097 <&3 3<&- >/dev/null 2>&1 &`. Qua SSH không tty với shell zsh, bridge nhận stdin **rỗng** nên thoát ngay với "Cần mật khẩu không rỗng từ dòng đầu stdin" và `start_failed`/`health_timeout` không lộ nguyên nhân. Khởi động bằng Python `subprocess.Popen(['nohup', python, script, '--port', '4097'], stdin=PIPE, start_new_session=True)` rồi ghi mật khẩu vào pipe thì chạy ổn trên cùng server (đã thử trên cổng khác, bridge sống sau khi phiên SSH đóng).

## Yêu cầu
1. Nhánh Linux của `startCommand` dùng bộ khởi động bằng Python (cùng cách nhánh dự phòng của macOS đang làm), không phụ thuộc cú pháp shell. Mật khẩu vẫn chỉ đi qua stdin của SSH rồi pipe vào bridge; không vào tham số dòng lệnh, biến môi trường, file hay log.
2. Phải chạy đúng với bash, zsh, dash. Không đổi hành vi nhánh macOS.
3. Sau khi khởi động, nếu `/info` không lên, thông báo lỗi nói rõ bridge thoát ngay và hướng dẫn xem `~/.local/state/remote-cli/bridge.log`, không chỉ "không phản hồi".
4. Không in mật khẩu ở bất kỳ đâu.

## Test
Test lệnh khởi động Linux: không chứa `<&3`, có gọi Python launcher, mật khẩu không nằm trong chuỗi lệnh. Cập nhật các test `bootstrap_test.dart` đang so sánh `startCommand`. Thử thật bằng một chương trình mô phỏng shell zsh nếu có sẵn, nếu không thì chỉ test chuỗi.

## Phạm vi file
app/lib/core/bridge/bootstrap.dart, app/test/core/bridge/bootstrap_test.dart
