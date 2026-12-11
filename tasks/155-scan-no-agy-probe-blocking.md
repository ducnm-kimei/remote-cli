---
id: "155"
title: Lần quét phiên của bridge không bị chặn bởi thăm dò agy (10 giây mỗi 30 giây)
phase: 5
depends: []
---
## Mục tiêu
`GET /sessions`, lưu trữ/đóng phiên, `/projects/resolve`, `/info` không còn bị treo 5–12 giây vì lần quét phiên. Không còn tiến trình `agy` mồ côi.

## Đã đo (11/12/2026, HP, bridge = `main`)
Chạy `Bridge.refresh_snapshot` trên bản sao trạng thái, 12 lần liên tiếp: lần quét thường mất 0,34–2 giây, cứ khoảng 4 lần lại có một lần 10,3–10,7 giây. Log thật: 192/219 lần `sessions.refresh_snapshot` ≥ 10 giây.
- Lần 10 giây là do `AntigravityAdapter.login_status()` → `agy_login_status()` (`rc_bridge.py` ~2741): mở TUI `agy` trong pty và chờ tối đa 8 giây thấy dòng "logged in as…". Trên HP luôn trả `None` sau ~8,7 giây. Kết quả `None` vẫn chỉ được nhớ 30 giây, nên cứ 30 giây lại lặp lại.
- Việc đó chạy **bên trong** `refresh_snapshot` (qua `conversation_statuses`) khi `scan_running=True`; mọi người gọi khác đứng chờ trong vòng `scan_condition.wait(1)` đến khi xong.
- `AntigravityAdapter.list_native()` mở một tiến trình `agy acp` mỗi lần quét (cache 2 giây): 1–2 giây mỗi lần.
- Trên HP có một tiến trình `agy` mồ côi (PPID 1) chạy hàng giờ; nghi từ thăm dò đăng nhập.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`.

## Yêu cầu chi tiết
1. `refresh_snapshot` không bao giờ chạy tiến trình `agy` (đăng nhập, `conversations list`, `acp`) và không chờ chúng. Nó chỉ đọc giá trị đã lưu (`logged_in`, `status_rows`, `native`). Việc làm mới chạy ở một luồng nền riêng của adapter Antigravity, tối đa một lần cùng lúc, không giữ `Bridge.lock` hay `scan_condition`.
2. Chưa có giá trị nào (khởi động lạnh) thì dùng "chưa biết" như hiện nay khi `agy` không có; không chờ.
3. Thăm dò đăng nhập:
   - Kết quả không kết luận (`None`) chỉ được thử lại sau **10 phút** (đã kết luận `True/False` vẫn 30 giây như cũ, hoặc dài hơn nếu hợp lý nhưng không ngắn hơn).
   - Thoát sớm: pty im lặng liên tục quá 2 giây sau khi đã nhận ít nhất một byte, hoặc quá 3 giây mà chưa nhận byte nào → `None`.
   - Mọi nhánh thoát (kể cả `return True/False` sớm, ngoại lệ, đóng bridge) đều kết thúc **cả nhóm tiến trình** (SIGTERM, rồi SIGKILL sau 2 giây) và `wait()` xong; không để tiến trình mồ côi.
4. `list_native`: cache 30 giây (không phải 2 giây) khi đã có kết quả; bỏ qua hẳn khi `logged_in` là `False`; khi lỗi hoặc không có kết quả thì thử lại theo luật 10 phút của mục 3. Luôn chạy ở luồng nền. Sau khi một phiên `agy` do bridge tạo hoặc gửi tin, được phép làm mới ngay (không đợi 30 giây).
5. Người chờ lần quét: khi đã có snapshot trước đó, `refresh_snapshot` do request HTTP gọi trả ngay snapshot cũ thay vì chờ lần quét đang chạy; chỉ khi chưa có snapshot nào mới chờ. Không đổi hành vi của nơi gọi với `force=True` ở đường khởi động/ghi (vẫn chờ).
6. Log `sessions.refresh_snapshot` khi ≥ 1 giây có thêm thời gian theo bước: `procs_ms`, `index_ms`, `children_ms`, `signals_ms`, `archive_ms`, `attach_ms`. Không log đường dẫn, id phiên hay nội dung.
7. Không đổi API, định dạng dữ liệu hay hành vi lưu trữ; không đụng backend Claude/Codex.

## Tiêu chí nghiệm thu (kiểm tra được)
Dùng `fake_agy.py` (cho phép giả lập chờ lâu/không in gì); mỗi test mới phải đỏ trên code cũ, xanh sau khi sửa:
- `agy` giả treo 8 giây khi hỏi đăng nhập → `refresh_snapshot` xong dưới 1 giây, nhiều lần liên tiếp, kể cả khi hết hạn cache.
- Hai request `GET /sessions` đồng thời lúc đang làm mới agy → cả hai trả dưới 1 giây (khi đã có snapshot).
- Thăm dò trả `None` → không chạy lại trong 10 phút (đồng hồ giả); trả `True` → chạy lại sau 30 giây.
- Pty giả im lặng → thoát trong ≤ 3 giây; sau mọi nhánh (True/False/None/ngoại lệ) không còn tiến trình con (kiểm tra bằng PID).
- `list_native` không mở `agy acp` quá một lần trong 30 giây.
- Log có đủ các trường `*_ms` và không chứa đường dẫn/id.
- Toàn bộ test bridge hiện có vẫn đạt (chỉ sửa test trái với luật cache mới và liệt kê trong báo cáo).

## Ngoài phạm vi
Vấn đề `bg_stop failed` / `process_not_identified` khi đóng phiên, việc app tự restart bridge khi `/info` chậm (`bootstrap.dart`), tối ưu các bước quét khác.
