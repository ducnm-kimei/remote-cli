---
id: "149"
title: Lưu trữ được phiên Claude đã chạy subagent, và app báo khi đóng phiên không thành
phase: 5
depends: ["147", "148"]
---
## Mục tiêu
Phiên Claude từng chạy subagent phải lưu trữ thủ công và đóng cưỡng bức được. Khi bridge không đóng được, người dùng phải thấy thông báo.

## Đã đo (trên `main` a68eeee, và trên server HP)
- Subagent được ghi trong `session_links` là phiên con, id dạng `<phiên cha>:agent-<...>`. Nó không phải phiên: `force_archive` trên id này ném `session_not_found`.
- `_force_close_descendants` gom lỗi đó, nên cả `archive` (lưu trữ tay) lẫn `force_archive` trả HTTP 200 với `archived=false` và `errors`, phiên cha không được lưu trữ.
- Phiên cha đã được tự lưu trữ trước đó cũng gặp lỗi này; đường lưu trữ tay còn trả `archived=false` cho phiên đang lưu trữ.
- App không đọc `errors`, nên không hiện gì.
- `test_force_archive.py` và `test_auto_archive.py` vẫn xanh khi lỗi còn.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `app/lib/core/bridge/`, `app/lib/features/lanes/`, `app/lib/features/chat/chat_screen.dart`, `app/test/`.

Task 147 và 148 vừa sửa `bridge/rc_bridge.py`: đọc code hiện tại, không dựa vào số dòng hay hành vi cũ.

## Yêu cầu chi tiết
1. `_force_close_descendants` không gọi `force_archive` cho subagent gốc của Claude (id kết thúc bằng `:agent-<...>`): chúng chạy trong tiến trình của phiên cha, không có gì riêng để đóng. Không tính là lỗi.
2. Phiên con **thật** nằm dưới một subagent (nếu có trong cây) vẫn được đóng. Phiên con thật đóng lỗi vẫn chặn phiên cha và trả `errors` như hiện nay.
3. Mọi phản hồi có `errors` phải trả `archived` đúng với cờ đang lưu (cả `archive` lẫn `force_archive`).
4. App đọc `errors` trong phản hồi lưu trữ. Danh sách không rỗng thì thao tác tính là thất bại: lưu trữ tay, đóng cưỡng bức (màn danh sách và màn chat), lưu trữ hàng loạt (đếm là không thành). Thông báo tiếng Việt, nói là còn phiên con chưa đóng được; không hiện id nội bộ.
5. Trạng thái lưu trữ của phiên trên app vẫn theo `archived` bridge trả về. Bridge cũ không gửi `errors` hoạt động như trước.
6. Luồng chuyển tài khoản dùng đóng cưỡng bức không được coi là đã đóng phiên nguồn khi có `errors`.

## Tiêu chí nghiệm thu (kiểm tra được)
Mỗi test mới phải đỏ trên code trước khi sửa và xanh sau khi sửa:
- Bridge: phiên có 1 subagent → lưu trữ tay và đóng cưỡng bức đều ra `archived=true`, không có `errors`.
- Bridge: phiên có subagent và một phiên con thật → phiên con thật được lưu trữ.
- Bridge: phiên con thật đóng lỗi → phiên cha không được lưu trữ, có `errors`; phiên cha đã lưu trữ sẵn thì lưu trữ tay trả `archived=true`.
- App: phản hồi có `errors` → thao tác báo lỗi và hiện thông báo; phản hồi không có `errors` → như cũ.
- Các test hiện có của bridge và app vẫn đạt.

## Ngoài phạm vi
Luật tự động lưu trữ, nhánh `409 session_busy`, cách ghi quan hệ phiên, refactor.
