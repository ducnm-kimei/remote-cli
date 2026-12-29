---
id: "138"
title: Nén context được cho phiên đang mở qua rcc
phase: 5
depends: []
---
## Mục tiêu
Bấm "Nén" trên phiên Claude đang chạy ở terminal luôn lỗi (server thật: `POST /sessions/:id/compact status=409 code=session_busy`). Phiên có terminal rcc phải nén được: gửi `/compact` vào hàng đợi terminal.

## Phạm vi
`bridge/rc_bridge.py`, `bridge/rcc` (chỉ khi rcc chặn lệnh `/`), `bridge/tests/`, `app/lib/core/` (đọc kết quả compact), `app/lib/features/chat/chat_controller.dart`, `app/lib/features/chat/chat_screen.dart` (chỉ `_compactNow`/thông báo), test tương ứng.

## Điểm bắt đầu
- Bridge: `compact()` (từ chối mọi `liveOnTerminal`/`liveKind`), class `TerminalQueue` (`find`, `add`, `deliver`, `delivered`, `waiting_reason`), `compact_boundary`.
- App: `compactSession` (`bridge_session_client.dart`, `opencode_client.dart`), `ChatController.compact`.
- Test: `bridge/tests/test_context_compaction.py`, `test_terminal_queue.py`.

## Yêu cầu chi tiết
- Claude + có đúng một terminal rcc cho phiên (`TerminalQueue.find`): `compact` xếp `/compact` vào hàng đợi (mode `idle`, không bao giờ Escape lượt đang chạy), trả `{"accepted": true, "queued": true}`. Đã có `/compact` đang chờ/đang gửi thì không xếp thêm.
- Xác nhận đã nhận lệnh: transcript ghi lệnh slash dạng `<command-name>/compact</command-name>` hoặc `system`/`compact_boundary`, và có thể xuất hiện sau hơn 10 giây. Không được báo `inject_not_delivered` giả cho `/compact` đang chạy, cũng không gõ lại lần hai.
- Terminal đang bận hoặc đang chờ quyền/câu hỏi: lệnh nằm chờ, không gõ.
- Phiên đang ở terminal nhưng không có rcc: vẫn 409, thông báo tiếng Việt nói rõ cách làm (gắn điều khiển hoặc mở bằng `rcc claude`).
- Phiên không ở terminal: giữ đường cũ.
- App: khi `queued`, hiện "Đã xếp lệnh nén, terminal sẽ chạy khi rảnh." và không coi là đã nén xong (không xoá trạng thái lỗi giới hạn context). Lỗi thì hiện đúng thông báo bridge, bỏ câu gợi ý "Đóng phiên" khi lỗi là do phiên đang ở terminal.

## Tiêu chí nghiệm thu
- Test bridge bằng terminal giả: idle → gõ `/compact` đúng một lần; busy → chờ; xác nhận chậm không thành `unknown`; không rcc → 409 với thông báo mới.
- Test app cho nhánh `queued`.
- `scripts/verify.sh` xanh.

## Ngoài phạm vi
Banner/ô context (task 136), tên phiên (task 137).
