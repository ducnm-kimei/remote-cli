---
id: "049"
title: Xoá hoặc lưu trữ từng session Claude/Antigravity (đặc biệt phiên hỏng/không còn dùng) ngay trong app
phase: 6
depends: ["045", "048"]
---
## Bối cảnh (người dùng 2026-12-06)
"cho phép xoá hoặc lưu trữ các session hỏng hoặc không còn dùng đến của claude và agy trên app."

045 làm lưu trữ hàng loạt + giải phóng dung lượng (cờ `archived` ở bridge, màn "Dọn dẹp"), 048 làm trạng thái chính thức (running/waiting/stopped/finished). Task này bổ sung **thao tác trên từng session** và **nhận diện phiên hỏng**, dùng lại hạ tầng của 045/048, không làm lại.

## Yêu cầu
1. **Menu thao tác theo session** (vuốt/giữ lâu trên dòng session và trong màn chat, cùng chế độ "Sửa" chọn nhiều) cho Claude và Antigravity: **Lưu trữ / Bỏ lưu trữ** (dùng cờ archived của 045) và **Xoá**. opencode giữ hành vi hiện có.
2. **Xoá có thể hoàn tác (thùng rác của bridge)**: `DELETE /sessions/{id}` KHÔNG xoá ngay mà chuyển các tệp của phiên vào `~/.local/state/remote-cli/trash/<trashId>/` (quyền 700) kèm manifest (đường dẫn gốc, thời điểm, kích thước); `GET /trash`, `POST /trash/{trashId}/restore` (trả đúng vị trí gốc, từ chối nếu đích đã tồn tại), `DELETE /trash/{trashId}` (xoá hẳn), tự xoá hẳn mục >7 ngày (có thể chỉnh trong Cài đặt) và có nút "Dọn thùng rác". Claude: chỉ các tệp đã biết của đúng phiên trong gốc cấu hình của đúng tài khoản — `projects/<slug>/<id>.jsonl`, thư mục cùng id (subagents/tool-results), `file-history/<id>`, `session-env/<id>`; kiểm tra realpath nằm trong gốc, không theo symlink, không dùng mẫu glob rộng. Antigravity: dùng **lệnh `agy conversations` của chính CLI** nếu có thao tác xoá theo ID (kiểm tra `agy conversations --help` thật; không xoá file nội bộ của agy bằng tay). Nếu agy không cho xoá theo ID → agy chỉ hỗ trợ **Lưu trữ** (ẩn ở bridge) và app nói rõ "Antigravity chưa hỗ trợ xoá".
3. **Nhận diện phiên hỏng (`health`)** trong bridge, chỉ từ metadata/cấu trúc, rẻ, không đọc nội dung ngoài cấu trúc: `corrupt` (transcript cắt cụt/không parse được quá ngưỡng), `empty` (không có tin user/assistant), `orphan_tool_use` (resume sẽ lỗi, xem 040), `dir_missing` (thư mục làm việc không còn), `unreadable` (lỗi quyền/IO), `ok`. Trả `health` + lý do ngắn trong `/sessions`. Antigravity: phiên mà ACP `session/load` lỗi liên tục/`untitled` rỗng được đánh dấu `empty`/`unreadable`.
4. **Nhận diện "không còn dùng"**: dựa trên ngưỡng của 045 (không hoạt động >N, đã xong/dừng, không ghim, không outbox) — chỉ là bộ lọc; không tự xoá.
5. **Màn "Dọn session hỏng/không dùng"**: liệt kê theo nhóm (Hỏng — theo từng loại; Trống; Không còn dùng), hiện lý do, dung lượng, thời gian hoạt động cuối; cho chọn từng mục/nhóm rồi **Lưu trữ** hoặc **Xoá (vào thùng rác)**; xác nhận nêu số mục + dung lượng + "có thể hoàn tác trong 7 ngày"; sau khi xong hiện số mục đã xử lý và nút **Hoàn tác** ngay.
6. **Bảo vệ** (như 045): không bao giờ lưu trữ/xoá phiên `running`/`waiting`/`busy`, phiên live ở terminal (048), phiên đang mở trong app, phiên đã ghim, phiên có tin chưa gửi trong outbox; từ chối kèm lý do. Phiên hỏng nhưng đang live vẫn không xoá.
7. **Phiên hỏng trong chat**: mở một phiên `health != ok` hiện banner giải thích + hành động "Lưu trữ", "Xoá", và (với `orphan_tool_use`) "Tiếp tục phiên (bỏ lượt chờ quyền)" của 040.
8. **Riêng tư/an toàn**: không log đường dẫn/tên tệp/tiêu đề; mọi lỗi từng mục không dừng cả lô; báo kết quả từng mục; không đổi dependency.
9. Tương thích: bridge cũ không có endpoint mới → ẩn nút Xoá và dùng cờ cục bộ cho Lưu trữ (hành vi 045); client cũ bỏ qua trường `health`.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/core/bridge/**`, `app/lib/core/agents/**`, `app/lib/features/lanes/**` (menu, màn dọn), `app/lib/features/chat/**` (banner), `app/lib/features/servers/**` (thùng rác/cài đặt), `docs/multi-cli/DESIGN.md`, test tương ứng. Làm **sau 045 và 048** (cùng chạm bridge liệt kê/lanes).

## Kiểm thử
- Python (cây `~/.claude` giả): xoá → tệp vào thùng rác đúng chỗ, phiên biến mất khỏi `/sessions`; restore đưa về đúng vị trí (từ chối nếu đích tồn tại); symlink/`..` bị từ chối; phiên `busy`/live/pinned không xoá được; `health` đúng cho transcript cắt cụt/trống/orphan/thiếu thư mục; thùng rác tự dọn >7 ngày; tài khoản khác không bị chạm; `agy` giả: có lệnh xoá → gọi đúng ID, không có → trả "không hỗ trợ".
- Dart: menu thao tác, chọn nhiều, màn dọn theo nhóm, xác nhận, hoàn tác, bảo vệ phiên đang chạy/ghim/outbox, banner phiên hỏng, bridge cũ ẩn nút Xoá.
- Thật (Mac này, **chỉ đọc**): chạy nhận diện `health` trên `~/.claude` thật và nêu số phiên theo loại (không nêu nội dung); **không xoá dữ liệu thật** trong kiểm thử/báo cáo.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo nêu số phiên hỏng/trống/không dùng theo loại trên Mac và xác nhận xoá luôn đi qua thùng rác hoàn tác được.

## Ngoài phạm vi
- Xoá hẳn không qua thùng rác (ngoài nút "Dọn thùng rác"/"Xoá hẳn" chủ động); xoá session opencode (đã có).
