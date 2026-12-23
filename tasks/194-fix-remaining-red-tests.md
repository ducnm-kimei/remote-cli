---
id: "194"
title: "Sửa 29 test Flutter còn đỏ trên bản gộp"
phase: 0
depends: ["190", "193"]
---
## Mục tiêu
Toàn bộ `flutter test` xanh trên `integrate/191-192`. Danh sách đỏ: stale_child_activity (11), ipad_shell (4), ios_shell (3), usage_screen (2), codex_parity (1), live_status (1), sse_client (1), speech (1), completed_sessions_screen (1), lanes_screen (1), multi_cli_screen (1), session_tree_screen golden (1), stale_lane_reconnect (1).

## Phạm vi
- `app/lib/**`, `app/test/**`

## Yêu cầu
1. Tìm nguyên nhân gốc từng nhóm (so với commit làm đỏ). Lỗi app thật thì sửa app; không nới lỏng assertion hay cập nhật golden để che lỗi.
2. Golden đổi phải xem ảnh và nêu khác gì.
3. Phần phụ thuộc môi trường/tải máy: nói rõ, làm test ổn định, không skip.

## Tiêu chí nghiệm thu
- `flutter test` toàn bộ xanh, `flutter analyze` sạch.

## Ngoài phạm vi
- `bridge/` (task 191 đang sửa).
