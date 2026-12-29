---
id: "052"
title: Phiên Claude đang chạy ở terminal không được nhận là "live" — procStart của Claude là UTC, bridge so với giờ địa phương
phase: 6
depends: ["048"]
---
## Bối cảnh (người dùng 2026-12-06: "tại sao trên app không thấy phiên claude này")
Sau khi 048 ship, phiên Claude đang chạy ở terminal không hiện là "Đang chạy ở terminal" (`liveOnTerminal:false`, `status:idle`) dù tiến trình vẫn sống.

**Nguyên nhân đã tái hiện trên Mac này (múi giờ Asia/Saigon, UTC+7):** `~/.claude/sessions/9085.json` có `procStart: "Sun Dec  6 01:14:22 2026"` trong khi `ps -o lstart= -p 9085` (LC_ALL=C) in `Sun Dec  6 08:14:22 2026` (giờ địa phương). Chênh đúng 7 giờ: Claude ghi `procStart` theo **UTC**, còn `process_started()` + `start_second()` trong `bridge/rc_bridge.py` phân tích chuỗi `"%a %b %d %H:%M:%S %Y"` bằng `time.mktime` (giờ địa phương) rồi so bằng. Hai giá trị không bao giờ khớp ở múi giờ khác UTC ⇒ mọi bản ghi bị coi là "pid tái sử dụng" và bỏ qua. Test cũ chỉ chạy trong UTC nên không bắt được.
Bằng chứng thứ hai: bản ghi pid 31415 có `procStart: "Sun Dec  6 08:18:54 2026"` được tạo ~2 phút trước lúc giờ UTC là ~08:20 (giờ địa phương ~15:20) ⇒ cũng UTC.

## Yêu cầu
1. Sửa so khớp `procStart`: chuỗi dạng `"%a %b %d %H:%M:%S %Y"` (không có múi giờ) trong sổ phiên Claude được hiểu là **UTC** (`calendar.timegm`); thời điểm khởi động thật của pid lấy từ `ps -o lstart=` là **giờ địa phương** (`time.mktime`), hoặc chuẩn hoá cả hai về epoch. Để chịu được phiên bản Claude/hệ điều hành khác, chấp nhận khớp nếu **một trong hai** cách diễn giải (UTC hoặc địa phương) của chuỗi `procStart` bằng thời điểm thật (sai số ≤ 2 giây). Chặn nhầm pid tái sử dụng vẫn phải hoạt động: pid khác thời điểm khởi động ⇒ không tính sống.
2. Giá trị số (epoch giây/ms) và ISO 8601 có `Z`/offset vẫn xử lý như hiện nay (không đổi).
3. **Test chạy ở nhiều múi giờ**: parametrize bằng `TZ` (đặt `TZ=Asia/Saigon`, `America/Los_Angeles`, `UTC`, `Asia/Kolkata` (+5:30) qua `time.tzset()` trong test): bản ghi UTC khớp pid thật; pid tái sử dụng (khởi động khác giờ) vẫn bị từ chối ở mọi múi giờ; chuỗi `procStart` chuẩn hoá DST biên (không nổ). Thêm test dùng pid của tiến trình thật (vd `sleep`) và ghi `procStart` đúng định dạng của Claude.
4. Thêm chẩn đoán nhẹ: khi bản ghi có `sessionId` hợp lệ và pid sống nhưng `procStart` không khớp ở cả hai cách diễn giải, đếm vào bộ đếm nội bộ (không log nội dung) để `/info` hoặc chẩn đoán 043 có thể hiển thị "n phiên bị bỏ qua vì procStart lệch".
5. Cập nhật `docs/multi-cli/DESIGN.md` (ghi rõ: `procStart` của Claude là UTC; kiểm chứng trên Claude Code 2.1.337, macOS, UTC+7).
6. Không đổi hành vi khác của 048; giữ test 404 và các test khác xanh.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**`, `docs/multi-cli/DESIGN.md`.

## Kiểm thử và nghiệm thu
- Python: các test ở mục 3 xanh ở mọi múi giờ liệt kê.
- Thật (Mac này, chỉ đọc): chạy bộ đọc sổ phiên trên `~/.claude/sessions` thật và nêu số phiên được nhận là live; phiên Claude đang chạy (pid trong sổ, sống) phải được nhận. Không in token/đường dẫn socket.
- `scripts/verify.sh` xanh; `flutter build ios --simulator --debug` thành công.

## Ngoài phạm vi
- Đổi cách Claude ghi sổ phiên; thay đổi giao diện app.
