# 188 — Lineage khi runner mở phiên leader mới (rollover)

## Lỗi
Runner sprint (cook2) tự mở phiên OpenCode leader mới khi hết context ("mở phiên OpenCode mới (context)") và
`oc_sweep` xóa phiên cũ khỏi OpenCode. OpenCode không ghi liên kết gốc nào (không `parent_id`/`fork_session_id`), nên sổ
`relations` không có hàng `lineage` cũ→mới: các lane của leader cũ tách khỏi cây của leader mới, và phiên mới nhận cạnh lạc
từ `CLAUDE_CODE_SESSION_ID` kế thừa.

## Thay đổi (bridge 1.5.10)
- `_sync_leader_rollover`: với mỗi opener OpenCode chưa có thế hệ kế (có con là lane sprint), tìm thư mục leader duy nhất
  (từ chính nó hoặc từ thư mục các lane), rồi các phiên cùng thư mục, không phải con, mới hơn (thời gian tạo, hoặc thứ tự id
  OpenCode khi phiên cũ đã bị xóa), cùng title nếu phiên cũ còn. Đúng một ứng viên và phiên cũ im lặng → `add_lineage(..., inferred="rollover")`
  (bảng `lineage_inferred`). Nhiều ứng viên / phiên cũ còn hoạt động / không rõ thư mục → bỏ qua, `sessions.link_skip kind=lineage`.
- Cạnh lạc của leader mới (opener không phải leader) bị bỏ (`SessionLinks.drop_edge`); phiên trong thư mục leader không còn
  nhận cạnh từ id kế thừa (`link_skip reason=leader_root`).
- `GET /session-links` thêm `lineage` (khi có) để app biết con của thế hệ cũ thuộc thế hệ mới; `SessionTreeGuard` duyệt con theo cả chuỗi thế hệ.
- Chạy ở tick đồng bộ tiến trình (10 giây/lần) và trước khi kiểm tra leader.

## Nghiệm thu
`bridge/tests/test_leader_rollover.py`, `app/test/features/lanes/session_tree_guard_test.dart` (test "older leader generation").
