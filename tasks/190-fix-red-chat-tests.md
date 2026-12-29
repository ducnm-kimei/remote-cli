---
id: "190"
title: App — sửa 18 test chat đang đỏ trên nhánh tích hợp
phase: 6
depends: []
---

## Bối cảnh
Nhánh gốc `integrate/170-on-175-182`, worktree đã tạo sẵn. `flutter test test/features/chat/` (trong `app/`) cho `+521 -18`. Task 189 đang sửa song song phần hàng đợi (`terminal_queue_controller.dart`, lý do chờ, polling): không làm lại phần đó, giữ thay đổi ở các file này tối thiểu.

## Test đỏ
- `bridge_chat_golden_test.dart`: Claude history has collapsed activity, permission card and supported controls
- `activity_golden_test.dart`: a turn with two activity blocks
- `model_picker_test.dart`: showModelLevelPicker returns the selected effort variant
- `chat_image_picker_test.dart`: 3 test (huỷ picker giữ nháp; preview và xoá ảnh; camera và nút bị khoá)
- `cli_auth_required_test.dart`: banner đăng nhập claude và antigravity
- `image_markup_test.dart`: mic, edit trên khay ảnh, paste
- `terminal_session_test.dart`: takeover approve=false/true; poll history 45 giây
- `bridge_images_test.dart`: 6 test nút đính kèm theo imageInput

## Yêu cầu
- Với mỗi nhóm, tìm nguyên nhân gốc (commit nào làm đỏ) rồi mới sửa. Nếu app sai (hồi quy thật, ví dụ sau task 174) thì sửa app; nếu test lỗi thời do đổi hành vi có chủ đích thì sửa test và nói rõ hành vi nào đã đổi theo đặc tả nào (`tasks/173`, `174`, …).
- Không xoá, `skip`, hay nới lỏng assertion chỉ để xanh.
- Golden: không chạy `--update-goldens` cho đến khi giải thích được khác biệt. Lệch 31,57% ở thẻ quyền phải được xem như nghi hồi quy. Golden lệch 0,07% phải xác định do code hay do môi trường render. Liệt kê trong báo cáo mọi golden đã cập nhật.
- Test phải không phụ thuộc thời gian thật.

## Tiêu chí nghiệm thu
- `flutter test test/features/chat/` không còn test đỏ; `flutter analyze` sạch.
- Báo cáo có bảng: test, nguyên nhân gốc, sửa app hay sửa test.
- Không sửa `bridge/`. Không chạy `scripts/verify.sh`.
