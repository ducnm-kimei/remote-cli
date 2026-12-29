---
id: "136"
title: Bỏ banner cảnh báo context, thay bằng dấu ! đỏ trên ô context
phase: 5
depends: []
---
## Mục tiêu
Banner đỏ "Context gần vượt ngân sách. / Nén / Bàn giao…" che mất nội dung chat. Bỏ hẳn banner; chỉ hiện một dấu `!` đỏ ngay trong ô context (hàng Model).

## Phạm vi
`app/lib/features/chat/` (`chat_controls.dart`, `chat_screen.dart`, `context_budget_warning.dart`), `app/test/features/chat/`.

## Điểm bắt đầu
- `chat_controls.dart`: `ChatContextControl`.
- `chat_screen.dart`: chỗ dựng `ContextBudgetWarning` và dialog `Context của lane` (đã có nút Nén và Chuyển/bàn giao).
- Test: `context_budget_warning_test.dart`, `chat_context_control_test.dart`, `bridge_chat_golden_test.dart`.

## Yêu cầu chi tiết
- Xoá widget `ContextBudgetWarning` và file của nó; test cũ chuyển sang kiểm tra dấu `!` và dialog.
- Khi `decision.needed || decision.warning`: ô context hiện dấu `!` màu `colorScheme.error` (key `context-warning-badge`), có semantics label tiếng Việt. Không làm ô cao thêm, không tràn trên màn rộng 320 px kể cả khi hàng có nút "Gắn điều khiển".
- Chạm vào ô mở dialog như hiện tại; mọi hành động banner từng có (Nén, bàn giao/chuyển tài khoản, lý do không nén được) phải làm được từ dialog, giữ đúng điều kiện khoá nút.
- Khi đang nén, ô hoặc dialog vẫn cho biết "Đang nén…".
- Điều kiện hiện ô context không được làm mất dấu `!` trong trường hợp trước đây banner có nút bấm.

## Tiêu chí nghiệm thu
- Widget test: có cảnh báo → thấy `context-warning-badge`, không còn `context-budget-warning`; không cảnh báo → không có badge; chạm ô → dialog có Nén.
- `scripts/verify.sh` xanh.

## Ngoài phạm vi
Logic ngưỡng context, bridge, luồng nén (task 138).
