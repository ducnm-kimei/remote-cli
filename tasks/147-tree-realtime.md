---
id: "147"
title: Cây phiên cập nhật realtime từ bridge, không có null giả, leader luôn là gốc
phase: 5
depends: []
---
## Mục tiêu
Cây phiên trên app vào đúng chỗ ngay khi phiên xuất hiện (không chờ app làm mới hay bridge quét 300 giây), không bị đẩy ra gốc rồi vào lại, và phiên leader không bao giờ là con của phiên nào (người dùng chốt, 2026-12-10: "bắn dữ liệu realtime, không chờ app scan hay bridge scan").

## Nguyên nhân (đã tái hiện bằng bridge `main` trên cấu trúc thật của HP)
1. **Vào cây chậm.** `SessionWatcher._claude_transcript` phát `session.created` với giá trị từ `files.metadata(...)`, **không qua `classify_session`** nên không có `treeParentId`: con hiện ở gốc. Danh sách (`session_page`) dùng chỉ mục `ClaudeFiles.index` chỉ dựng lại trong `refresh_snapshot` (cold, `refresh=true` cách lần quét trước ≥3 giây, hoặc `scan_interval = 300`). Task mới không có trong danh sách sau 40 giây, đến lúc quét mới có cha đúng.
2. **Null giả.** Cạnh cha con chỉ được ghi bởi `sync_derived_links` trong `session_page` và sweep. `Bridge.session()` gọi `classify_session` mà không đồng bộ: phiên chưa có cạnh nhận `treeParentId: null` (khoá có mặt), `lane_reducer.dart` (`info.containsKey('treeParentId')`) hiểu là xoá cha.
3. **Leader bị làm con.** Trên HP: 207 transcript leader, chỉ 17 là gốc; 105 có người mở là phiên tương tác ở thư mục gốc dự án, 12 là task, 5 là leader khác. `derived-from` ghi cả việc chạy `claude --bg` từ phiên khác, đúng với quan hệ tiến trình nhưng không đúng ý hiển thị.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`, `app/lib/features/lanes/lane_reducer.dart`, `app/test/features/lanes/`.

## Điểm bắt đầu
`SessionWatcher._claude_transcript`/`_emit`, `ClaudeFiles.entries`/`index`/`paths`, `Bridge.refresh_snapshot` (chỗ gán `files.index`/`files.paths`), `Bridge.sync_derived_links`, `_claude_key_for_native`, `classify_session`, `Bridge.session`, `Bridge.session_page`, `AttachPolicy.is_leader`.

## Yêu cầu chi tiết
1. **Realtime khi file đổi.** Khi watcher thấy transcript Claude mới hoặc đổi (đã có, khoảng 1 giây), trước khi phát sự kiện bridge phải: (a) thêm/cập nhật mục của file vào `files.index` và `files.paths` tăng dần (giữ thứ tự và tính nhất quán, không quét lại cả thư mục, không giữ `Bridge.lock` khi đọc đĩa lâu); (b) ghi cạnh cha con của riêng phiên đó (dùng `derivedOpener`/`derivedPrevious` của metadata vừa đọc). Tìm phiên mở bằng **tra trực tiếp** `<opener>.jsonl` ở thư mục project của các tài khoản (không phụ thuộc chỉ mục chưa cập nhật); không thấy hoặc thấy ở nhiều tài khoản thì không ghi cạnh, như hiện nay; (c) phát sự kiện với payload đã qua `classify_session`, tức có `treeParentId` đã giải quyết. Danh sách phải thấy phiên mới ngay sau đó, không cần quét.
2. **Không null giả.** Mọi đường trả một phiên đơn lẻ (sự kiện watcher, `Bridge.session()`, các emit `session.updated` khác) phải đồng bộ cạnh của phiên đó trước khi `classify_session`. Nếu metadata của phiên chưa đọc đủ để biết có người mở hay không thì **bỏ khoá `treeParentId`** thay vì gửi `null`. `null` chỉ được gửi khi chắc chắn là gốc (đã đọc đủ và không có người mở, hoặc luật leader ở mục 3). Danh sách (`session_page`) vẫn luôn gửi khoá.
3. **Leader luôn là gốc.** Phiên có thư mục thỏa `AttachPolicy.is_leader` (theo `attach.json` đang dùng, không gán cứng tên) có `treeParentId = null` và `parentSessionId` không dùng làm cha hiển thị, dù sổ quan hệ có người mở. Leader vẫn có thể là cha của task. Không đổi sổ quan hệ (cạnh vẫn ghi để bảo vệ khi lưu trữ). Phiên nối tiếp (`fork`/`compact`) của leader cũng là gốc.
4. **App.** `lane_reducer.dart`: sự kiện (`session.created`/`session.updated`) mang `treeParentId` là chuỗi thì áp dụng ngay; sự kiện mang `null` **không** được xoá `treeParentId` đang biết (chỉ danh sách đầy đủ hoặc sự kiện có đánh dấu xác thực mới được xoá). Nếu bridge cũ vẫn gửi `null` giả thì app không nháy.
5. Không làm chậm danh sách: giữ ngân sách đọc head/tail hiện có; test hiệu năng `test_relations_scale`, `test_session_list_policy` vẫn xanh.
6. `bridge/README.md`: ghi ngắn quy tắc realtime và luật leader.

## Tiêu chí nghiệm thu (kiểm tra được)
Test bridge (fixture như các test `test_live_sessions`, `test_session_tree`):
- Tạo transcript con có `derived-from` trỏ tới leader đã có: trong 3 giây có `session.created` với `treeParentId` đúng, và `session_page` (không `refresh`) liệt kê nó với cha đúng, không cần `scan_interval`.
- `Bridge.session(child)` ngay sau khi file xuất hiện (chưa có `list` nào) trả `treeParentId` đúng hoặc không có khoá, không bao giờ `null`.
- Phiên thư mục leader có người mở là phiên khác: `treeParentId` là `null` ở list, ở `session()` và ở sự kiện; task của leader đó vẫn có cha là leader.
- Phiên nối tiếp của leader cũng là gốc.
- Gốc thật (không có người mở, đã đọc đủ) vẫn trả `null`.
Test app (`lane_reducer_test.dart`): sự kiện có `treeParentId` chuỗi đưa lane vào đúng cha; sự kiện `null` sau đó không đổi cha; danh sách đầy đủ có `null` thì xoá được.

## Ngoài phạm vi
Nguyên nhân nháy vào/ra liên tục chưa tái hiện được (điều tra riêng, cần dòng sự kiện thật từ HP); `treeRev`; tên phiên; chế độ nhiều tài khoản mới; CLI khác Claude.
