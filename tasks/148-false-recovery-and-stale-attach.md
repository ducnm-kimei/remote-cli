---
id: "148"
title: Không thay phiên Claude nhầm, không tách một chat thành hai dòng, không đánh thức phiên đã stop
phase: 5
depends: []
---
## Mục tiêu
Sửa 3 lỗi của bridge đã tái hiện được trên `main` (a68eeee).

## Đã đo
1. `ClaudeFiles.orphaned_tools` đếm `tool_use` trong **mọi** bản ghi JSONL. Transcript thật có bản ghi không phải hội thoại (`type: "api-request-blob"`, là bản sao yêu cầu API) chứa `tool_use`. Quét ngược gặp bản sao trước kết quả thật → báo mồ côi dù đã có kết quả → `_recover` đổi `nativeId`, cắt ngữ cảnh còn 48000 ký tự. Đo 7 ngày: Mac 115/161 transcript bị gắn cờ sai, HP 333/556.
2. Sau `_recover`, API danh sách gộp native id (`nativeId`, `recoveryHistory`) về id phiên của app, còn `SessionWatcher._claude_transcript` / `_claude_registry` phát sự kiện bằng native id → app có thêm một dòng "Đang chạy ở terminal", tên "Previous conversation (reference only…".
3. `refresh_snapshot` (đo được 13,6 s) bắt đầu trước khi runner `claude stop <id>`. `BackgroundAttachments.sync` dùng snapshot cũ, row chỉ có `{"nativeId"}` (không có thư mục) nên lọt luật không attach phiên task, rồi `claude attach` **mở lại** phiên đã stop.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`.

## Yêu cầu chi tiết
1. `orphaned_tools` chỉ xét `tool_use`/`tool_result` của bản ghi hội thoại (`type` là `user` hoặc `assistant`); vẫn bỏ qua sidechain/`parent_tool_use_id`. Lệnh thật sự không có kết quả vẫn phải bị phát hiện.
2. Kết quả cũ đã lưu trong bảng `claude_recovery` phải bị bỏ sau khi nâng cấp (ví dụ thêm phiên bản cho cache), kể cả khi file transcript không đổi. DB của bản cũ phải mở được. Cờ `needsRecovery` đã lưu sai phải được xoá (đường `clear_recovery_flags` lúc khởi động).
3. Một chỗ ánh xạ dùng chung cho danh sách và watcher: native id thuộc phiên app (`nativeId` hiện tại) thì sự kiện transcript dùng **id phiên app**, giữ tên đã lưu. Native id cũ trong `recoveryHistory` không phát `session.created`/`session.updated` (không để file cũ ghi đè trạng thái phiên hiện tại).
4. `_claude_registry` không tạo dòng "terminal" tạm cho native id đã thuộc một phiên app.
5. Không bao giờ dùng đoạn bắt đầu bằng `Previous conversation (reference only` làm tên phiên (mọi đường tính tên). Không đổi nội dung gửi cho CLI.
6. Attach tự động (`sync`, watcher, thử lại): ngay trước khi spawn phải kiểm tra phiên **còn sống bằng dữ liệu mới** (đọc lại registry/tiến trình hoặc `claude agents` không dùng cache; không dùng `snapshots`/`processes` đã chụp trước đó). Không còn sống thì không attach.
7. Attach tự động: lấy thư mục từ dữ liệu mới; không xác định được thư mục thì **không** attach. Attach thủ công do người dùng bấm giữ hành vi hiện tại.
8. Không log đối số công cụ, prompt hay nội dung hội thoại.

## Tiêu chí nghiệm thu (kiểm tra được)
Test bridge, mỗi mục phải đỏ trên code cũ và xanh sau khi sửa:
- Transcript có `tool_use` + `tool_result` thật, kèm bản ghi `api-request-blob` đứng sau chứa lại `tool_use` → không có mồ côi; `tool_use` thật không có kết quả → vẫn mồ côi.
- DB có sẵn dòng `claude_recovery` sai với đúng mtime/size → sau nâng cấp không còn gắn cờ; `needsRecovery` được xoá.
- Phiên đã `_recover`: sự kiện transcript của native mới mang id phiên app; sự kiện registry không tạo phiên mới; file của native cũ không phát sự kiện; tên không bắt đầu bằng "Previous conversation".
- `sync` với snapshot cũ báo phiên còn sống nhưng thực tế đã stop → không spawn attach. Row không có thư mục và không tra được → không spawn. Phiên nền thật còn sống, thư mục được phép → vẫn attach.
- Các test hiện có của bridge vẫn đạt (`test_bg_attach.py`, `test_handoff_recovery.py` và toàn bộ).

## Ngoài phạm vi
Sửa app, script workflow, gộp nhiều phase của một task thành một dòng, cây phiên (task 147 đang sửa cùng file ở nhánh khác — sửa gọn, không refactor).
