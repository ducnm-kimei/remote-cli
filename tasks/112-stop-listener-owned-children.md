---
id: "112"
title: Dừng rc-bridge để lại tiến trình claude và helper --mcp-stdio chạy bản cũ
phase: 0
depends: ["111"]
---
## Mục tiêu

Khi app cài bản bridge mới, `--stop-listener` chỉ dừng PID đang nghe cổng. Các tiến trình con (`claude -p` và helper `rc_bridge.py --mcp-stdio`) có thể sống sót và tiếp tục chạy bản cũ. Nguyên nhân khả dĩ: `manage_listener` chỉ chờ 5 giây trước khi SIGKILL daemon, trong khi `Bridge.close()` có thể lâu hơn (chờ tới 2 giây mỗi turn đang chạy, rồi dừng từng runtime). Daemon bị SIGKILL nên các tiến trình con bị bỏ lại.

## Phạm vi

`bridge/rc_bridge.py` (`manage_listener`, các hàm `descendant_pids`, `owned_child`, `signal_child`, `stop_owned_children`), `bridge/tests/test_listener_children.py`.

## Điểm bắt đầu

- `grep -n "def manage_listener\|LISTENER_STOP_GRACE\|def stop_owned_children" bridge/rc_bridge.py`.
- `Bridge.close()` (`grep -n "def close(self)" bridge/rc_bridge.py`, khoảng dòng 7875) gọi `runtime.stop()`; `Claude…stop()` dùng `os.killpg(...)` nên helper cùng nhóm tiến trình cũng bị dừng khi daemon thoát đúng cách.

## Yêu cầu chi tiết

1. Trước khi gửi tín hiệu dừng, lấy snapshot toàn bộ con cháu của daemon (orphan sẽ được chuyển sang launchd nên phải lấy trước).
2. Chỉ dọn tiến trình có lệnh khớp `rc_bridge.py --mcp-stdio` hoặc Claude CLI (`claude` làm tên lệnh). Không đụng tiến trình khác, kể cả `Claude.app`.
3. Tăng thời gian chờ graceful của daemon lên `LISTENER_STOP_GRACE = 15` giây.
4. Sau khi daemon dừng, SIGTERM các tiến trình con còn sống thuộc bridge, chờ 3 giây, rồi SIGKILL phần còn lại (kiểm tra lại lệnh trước khi SIGKILL).
5. Không đổi hành vi khi không có listener (`--stop-listener` trả 0, `--check-listener` trả 73).

## Tiêu chí nghiệm thu

- `python3 -m unittest test_listener_children` trong `bridge/tests` xanh: tiến trình helper thuộc bridge bị dừng, tiến trình ngoài không bị ảnh hưởng.
- `python3 bridge/rc_bridge.py --stop-listener --port <cổng trống>` trả 0.
- Không có test mới fail so với baseline `main`.

## Ngoài phạm vi

Dừng các tiến trình con đang chạy trên máy của người dùng (cần xác nhận riêng vì sẽ ngắt session). Kiểm tra end-to-end bằng cách cập nhật bridge thật trên server.
