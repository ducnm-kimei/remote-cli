---
id: "139"
title: Sửa tên phiên đã lưu sẵn và bấm Nén lại sau lệnh chưa xác nhận
phase: 5
depends: []
---
## Mục tiêu
Review task 137/138 (đã có sẵn trong worktree này) thấy 3 lỗi, đã tái hiện được.

## Phạm vi
Chỉ `bridge/rc_bridge.py`, `bridge/tests/test_session_titles.py`, `bridge/tests/test_terminal_queue.py`.

## Yêu cầu chi tiết
1. Phiên Claude đã lưu trong bảng `sessions` từ bản cũ có `title` lấy từ tin user đầu tiên (không có `titleAuto`) vẫn hiện tên cũ dù native đã có tên (`titleNative`). Ví dụ: stored "check s25", transcript có `agent-name` "Native Name" → đang hiện "check s25", phải hiện "Native Name"; phiên lane phải hiện tên thư mục.
   - Coi title đã lưu là tự sinh khi nó khớp tin user đầu tiên của transcript (cắt 120 ký tự, bỏ khoảng trắng đầu cuối) hoặc là fallback `Claude Code · <thư mục>`.
   - Sửa cả hai chỗ gộp (grep `titleAuto`).
   - Phải đúng cả khi tin user đầu nằm ngoài cửa sổ head 32 KiB (phiên leader mở đầu bằng lệnh slash dài) và khi phiên đã có tên lane/agent/ai. Giữ ngân sách đọc của danh sách.
   - Title người dùng tự chọn (khác tin đầu) vẫn giữ.
2. `TerminalQueue.queue_compact`: đang có hàng `/compact` trạng thái `unknown` thì lần bấm Nén sau trả `queued: true` nhưng không gõ gì. Người dùng bấm lại là yêu cầu mới: xoá hàng `/compact` `unknown` rồi xếp hàng mới (mode `idle`). Vẫn không xếp trùng khi đã có hàng `queued`/`sending`. Không tự gõ lại khi người dùng không bấm.
3. `queue_compact` INSERT/DELETE không commit: bọc trong `with self.bridge.db:` như `add`.

## Tiêu chí nghiệm thu
- Test cho: title cũ từ tin đầu → đổi sang tên native và tên lane; tin đầu ngoài cửa sổ head; title tự chọn được giữ; Nén lại sau `compact_unconfirmed` gõ đúng thêm một lần; hàng compact đọc được từ kết nối sqlite thứ hai.
- `test_session_titles`, `test_terminal_queue`, `test_context_compaction` xanh.

## Ngoài phạm vi
App, mọi thay đổi khác.
