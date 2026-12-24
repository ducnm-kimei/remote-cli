---
id: "121"
title: "Dừng và gửi ngay" phải dừng được lượt đang chạy, không lặng lẽ thành tin chờ
phase: 1
depends: ["072", "088", "120"]
---
## Lỗi
Người dùng chọn "Dừng và gửi ngay" nhưng tin chỉ nằm trong danh sách chờ.

`TerminalQueue.add` chỉ thử ngắt **đúng một lần** lúc nhận tin, và chỉ khi `responded()` đúng. `mode` không được lưu, lỗi trả về từ `interrupt` bị bỏ qua. Nên nếu lúc đó lượt mới đang suy nghĩ (chưa có text/tool_use), dòng `user` cuối trong transcript là dòng chèn tự động (`isMeta`, thông báo nội bộ), đang có thẻ xin quyền, hay terminal có chữ gõ dở, thì tin âm thầm thành "gửi khi rảnh".

## Yêu cầu
1. Lưu `mode` cùng tin (thêm cột, tương thích DB cũ). Với tin `now` còn `queued`, vòng giao tin **tiếp tục thử ngắt** mỗi nhịp cho tới khi ngắt được hoặc terminal rảnh. Mỗi tin gửi Escape thành công **tối đa một lần**, kể cả sau khi bridge khởi động lại.
2. Giữ nguyên quy tắc an toàn: không Escape khi đang có thẻ xin quyền, khi terminal có chữ gõ dở, hoặc trước khi lượt có phản hồi.
3. `responded()` bỏ qua các dòng không phải lời nhắc thật (`isMeta` và các dòng chèn tự động mà Claude ghi dưới `type: user`). Khảo sát transcript thật để xác định loại dòng; không đoán.
4. Tin `now` được ưu tiên giao trước các tin `idle` cũ hơn của cùng phiên.
5. Khi chưa ngắt được, `GET /sessions/{id}/queue` trả lý do cho tin (`terminal_draft`, `permission_prompt`, `waiting_response`), trả thêm `mode`. App hiện lý do bằng tiếng Việt, ví dụ "Terminal đang có chữ gõ dở nên chưa dừng được".
6. Test (rcc giả/phiên giả): lượt chưa phản hồi lúc gửi rồi mới phản hồi thì được ngắt đúng một lần; có dòng `isMeta` sau câu trả lời vẫn ngắt được; draft/thẻ quyền thì không Escape và trả đúng lý do.

## Phạm vi file
`bridge/rc_bridge.py` (chỉ `TerminalQueue`), `bridge/tests/`, `app/lib`, `app/test`. Không ghi nội dung prompt vào log.
Không chạy `scripts/verify.sh` (script tự chạy sau khi bạn xong).

## Bổ sung
## Ưu tiên số 1 (mới phát hiện, làm trước mọi mục khác)

Trên cả hai server thật, terminal rcc **đang rảnh** nhưng `draft = true`, nên tin từ app không bao giờ được gõ vào và "Dừng và gửi ngay" treo. `Draft.typed` trong `bridge/rcc` coi mọi byte lạ là chữ gõ dở. Đã kiểm chứng các đầu vào sau đang đặt `dirty=True` dù không đưa chữ vào ô nhập:

- chuột: SGR `ESC[<64;10;5M` / `...m`, và kiểu X10 `ESC[M` + 3 byte
- tín hiệu terminal tự gửi: `ESC[8;40;120t`, `ESC[6;18;9t`, `ESC[4;..t`, `ESC[?997;1n` (báo đổi sáng/tối), APC `ESC_Gi=31;OK ESC\`
- phím không chèn chữ: Escape đơn lẻ, Shift+Tab `ESC[Z`, mũi tên trái/phải, Home, End, PageUp/PageDown, phím chức năng (kể cả dạng có modifier và dạng `ESC O x`)

Yêu cầu: các đầu vào trên **không đổi** `dirty`/`entered`. Giữ nguyên là chữ dở: ký tự in được, paste, Tab, Backspace/Delete sau khi đã dirty, mũi tên **lên/xuống** (gọi lại lịch sử vào ô nhập). Chuỗi lạ chưa nhận ra vẫn coi là dirty (an toàn). Chuỗi bị cắt giữa hai lần đọc không được tạo dirty giả. Kitty keyboard protocol (`ESC[<code>;<mod>u`) phải phân biệt phím gõ chữ với phím điều khiển.
Test từng đầu vào trên trong `bridge/tests/test_rcc.py`.

Khi tin chờ vì `draft`, app phải nói rõ: "Ô nhập trên terminal đang có chữ chưa gửi. Gửi hoặc xoá nó (Ctrl-C) trên terminal để tin được gõ vào." Ctrl-C khi rảnh đã xoá dấu dirty.

**Phạm vi file được mở thêm:** `bridge/rcc`. Không chạy `scripts/verify.sh`.
Không tự xoá chữ trong ô nhập của người dùng.
