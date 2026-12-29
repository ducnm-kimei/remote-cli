---
id: "154"
title: Một phiên chỉ hiện một dòng khi được resume hoặc được mở thay
phase: 5
depends: []
---
Làm trên nền nhánh `task/153` (đã có sẵn trong worktree, chưa vào `main`). Giữ nguyên hành vi của task 153.

## Mục tiêu
Danh sách phiên chỉ hiện bản mới nhất của một phiên, không còn nhiều dòng `S15` giống nhau.

## Đã thấy trên HP (11/12/2026, bridge = `main` a6f1936)
Cùng thư mục `spamkt-cook2-s15`, cùng tài khoản, cùng được một phiên (S11) mở:

| Phiên | Cách tạo | Trạng thái lúc xem |
|---|---|---|
| A `a23eaed8` | mới; có trong bảng `sessions` (người dùng đã chat từ app) | hiện; là cha của S15-13 và S15-01 |
| B `d4104b67` | mới, thay A | hiện 16 phút sau khi dừng |
| C `ebcccda6` | `claude --bg --resume B` (ID mới, chép lịch sử) | hiện 12 phút sau khi dừng |
| D `264d1284` | `claude --bg --resume C` | đang chạy; là cha của S15-02 |

- Bảng `lineage` đã ghi đúng C←B và D←C, nhưng B và C vẫn là dòng riêng.
- `supersede_sessions` (task 135) chỉ xét phiên trong bảng `sessions`, nên B, C, D không được tính là phiên thay thế A, cũng không được xét để lưu trữ.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`.

## Yêu cầu chi tiết
1. **Chuỗi resume/compact (`lineage`):** khi đã có bản mới hơn và bản cũ không còn tiến trình sống, bản cũ được lưu trữ với lý do `superseded` trong tối đa khoảng 30 giây. Không đòi bản cũ phải nằm trong bảng `sessions`. Phiên con của bản cũ không giữ nó lại, vì quan hệ đã tính theo cả chuỗi.
2. **`supersede_sessions` xét cả phiên Claude chạy trong terminal** (chỉ có trong chỉ mục transcript), cả ở vai bản cũ lẫn bản thay thế. Dùng dữ liệu đã có trong bộ nhớ hoặc `stat`, không thêm quét nặng, giữ giới hạn số phiên mỗi tick.
3. **Mở phiên mới để thay (không resume):** coi B là bản kế tiếp của A (ghi `lineage`, nên phiên con của A chuyển sang B) khi đủ tất cả: cùng tài khoản, cùng thư mục, cùng phiên mở (cùng opener đã biết), cùng tên hiển thị, B bắt đầu sau hoạt động cuối của A, A không còn tiến trình sống. Thiếu bằng chứng nào thì giữ như quy tắc task 135.
4. Giữ các lớp bảo vệ của task 135 và 132: còn tiến trình sống hoặc `rcc` gắn vào, có yêu cầu quyền/câu hỏi/tin chờ, lượt đang dở, lưu trữ tay, force close, `restoreHold`, vừa được xem trong 60 giây, ghim/bảo vệ còn hạn → không lưu trữ.
5. Bản cũ có hoạt động mới thì tự khôi phục theo cơ chế hiện có và không bị lưu trữ lại ngay.
6. Phát `session.updated` để app gỡ dòng cũ ngay. Không log nội dung hay đường dẫn đầy đủ.
7. Chỉ áp dụng cho Claude.

## Tiêu chí nghiệm thu (đỏ trước khi sửa, xanh sau)
- Chuỗi B→C→D chỉ có trong terminal, B và C đã thoát → chỉ còn D; phiên con mở bởi C hiện dưới D.
- Như trên nhưng C còn tiến trình sống → C vẫn hiện.
- A (trong `sessions`, đã thoát, có con đang chạy) + B terminal đủ điều kiện yêu cầu 3 → A được lưu trữ, con của A hiện dưới B.
- Hai phiên cùng thư mục nhưng khác opener hoặc khác tên → không nối chuỗi.
- Từng lớp bảo vệ ở yêu cầu 4 → bản cũ được giữ.
- Test task 117, 132, 135 và test lưu trữ phiên con vẫn xanh.

## Ngoài phạm vi
Script workflow của spamkt, giao diện app, CLI khác Claude.
