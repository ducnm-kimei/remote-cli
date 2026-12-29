---
id: "095"
title: Danh sách chat chỉ đổi thứ tự khi trợ lý trả lời
phase: 6
depends: []
---

## Mục tiêu

Người dùng yêu cầu (2026-12-08): danh sách chat hiện nhảy theo các lượt hành động/tool trong session; mở task mới để **chỉ nhảy theo response**, không nhảy liên tục như hiện tại.

Hành vi chốt cho task: chat chỉ được đưa lên theo **câu trả lời có nội dung hiển thị của trợ lý đã hoàn tất lượt**. Tool call/result, reasoning/thinking, todo, token/delta đang stream, permission/question, busy/idle/error, đổi tên hoặc cập nhật metadata không tự đẩy chat hay nhóm project lên. Hoạt động của subagent cũng không tự đẩy chat cha lên; khi chat cha có response cuối thì dùng response đó.

## Bằng chứng đã khảo sát

Baseline phát hành `ee0bd71482ef7b79a2a1dc50ee90f07da677977a` (bản90), không dùng thay đổi dirty của checkout điều phối làm đầu vào:

- `lane_state.dart` có `compareLanes`: attention → busy → updatedAt; `compareProjectGroups` dùng attention và cả updatedAt/lastActivityAt. Global list còn có comparator riêng dùng updatedAt. Chuyển trạng thái cũng có thể đổi thứ tự dù chưa có response.
- `lane_reducer.dart` coi message/part/delta/tool/reasoning/permission/question/todo/status/idle là hoạt động và cập nhật thời gian. `message.updated` chưa lọc role; activity của child truyền lên parent.
- Snapshot giữ `session.updatedAt`; bridge Claude native lấy transcript mtime, phiên app điều khiển cập nhật updatedAt khi nhận prompt và chuyển turn state; các mốc này không phải giờ response.
- `session_completion.dart` có `successfulSessionTurn` để tham khảo nhận diện terminal assistant text. Không được chỉ dùng role=assistant, text part hoặc sessionidle vì các bước trung gian cũng có thể thỏa điều kiện một phần.
- Bridge `message.completed` có thể là message trung gian, adapter còn tổng hợp completedAt cho assistant lịch sử khi session không busy. Lịch sử Antigravity hiện thiếu giờ response từng message đáng tin cậy. Bridge phân trang theo `(updatedAt,id)`, cần xem tác động nếu chỉ sort trang đã tải.

## Phạm vi (file/thư mục được phép sửa)

- `app/lib/features/lanes/lane_state.dart`, `lane_reducer.dart`, `lanes_controller.dart`, `lanes_screen.dart`, `global_lanes_screen.dart`, `session_completion.dart` và helper thuần mới cho nhận diện/sắp xếp response tại cùng thư mục.
- Model native và adapter cần để truyền mốc response: `app/lib/core/opencode/models.dart`, `chat_models.dart`, `opencode_event.dart`; `app/lib/core/agents/models.dart`, `agent_client.dart`, `multi_agent_client.dart`; `app/lib/core/bridge/models.dart`, `bridge_session_client.dart`, `rc_bridge_client.dart`, chỉ vùng timestamp/response metadata và contract tương ứng. Nếu class nằm ở file model khác trong `core/agents/`, chỉ mở rộng đúng class đó, ghi rõ báo cáo.
- `app/lib/core/storage/` chỉ vùng cache session/lane cần lưu mốc response qua refresh/reconnect/restart, nếu cache sẵn có chưa đủ; không đổi storage secret/server/account.
- `bridge/rc_bridge.py` chỉ vùng message/turn metadata, transcript discovery/cache, list/session/event và phân trang cần cho mốc response. Giữ nguyên auth/discovery account/provider/SSH và lifecycle/SQLite guard.
- Test tương ứng trong `app/test/features/lanes/`, `app/test/core/agents/`, `app/test/core/bridge/`, `app/test/core/opencode/`, `app/test/core/storage/`, `app/test/support/` và `bridge/tests/`.
- Tài liệu hành vi/chẩn đoán liên quan trong `docs/` nếu cần.

## Yêu cầu chi tiết

1. Thêm/chuẩn hóa mốc riêng cho thứ tự, ví dụ `lastAssistantResponseAt`; không đổi ý nghĩa updatedAt hoặc lastActivityAt đang dùng cho watchdog/stale/autoarchive/recovery. Mốc chỉ tăng theo response cuối có text thật, không theo giờ nhận lại event/snapshot.
2. Xác định hoàn tất lượt từ dữ liệu gốc của từng backend (OpenCode v1/v2, Claude, Antigravity), giữ tín hiệu terminal/interrupted/error cần thiết qua adapter. Assistant trước tool, reasoning-only, tool-only, aborted/interrupted và lượt chỉ idle không được tính là response cuối. Có text trống hoặc whitespace thì không cập nhật. Nếu chưa đủ bằng chứng, giữ mốc cũ.
3. Áp dụng cùng quy tắc cho list theo server, Chat toàn cục, bộ lọc server, thứ tự lane trong project và thứ tự các project. Bỏ ưu tiên tự đổi vị trí theo attention/busy/error trong comparator. Badge/trạng thái vẫn cập nhật ngay. Giữ ghim do người dùng chủ động, bộ lọc và chính sách archive/completed hiện có; không dùng updatedAt động làm tie-breaker.
4. Session chưa có response dùng khóa ổn định (createdAt đáng tin cậy và ID, hoặc fallback cố định được tài liệu hóa). Không dùng DateTime.now/receivedAt/scannedAt/mtime thay cho mốc response. Không tạo timestamp mới cho dữ liệu cũ thiếu giờ, đặc biệt Antigravity.
5. Mỗi response hoàn tất chỉ làm thay đổi khóa một lần. Delta lặp, event cũ/out-of-order, cùng response phát lại sau reconnect, metadata đổi khi reload không làm chat nhảy thêm; giữ monotonic và identity của response. Session con không làm tăng mốc cha.
6. Tải danh sách khi chưa mở chat, refresh, reconnect và restart vẫn giữ được thứ tự đã biết. Dùng cache/metadata bền phù hợp; không tải toàn bộ hội thoại của mọi session mỗi poll, không thêm N+1 request lặp vô hạn hoặc full transcript scan mỗi refresh. Với lịch sử không thể khôi phục giờ response trong ngân sách hữu hạn, dùng fallback ổn định và ghi rõ giới hạn thay vì suy đoán bằng activity.
7. Nếu bridge list phân trang, thứ tự/việc chọn trang phải nhất quán với contract mới; không chỉ sort vài row đang có rồi tuyên bố hỗ trợ toàn danh sách. Giữ cursor ổn định, tie theo ID và tương thích client cũ; test nhiều trang bằng fixture. Chỉ sửa phần API/cache tối thiểu đã chứng minh cần.
8. Không gọi model thật hoặc đọc transcript/database/credential thực tế để phát triển. Chỉ dùng fixture tổng hợp, HTTP loopback và fake time/Event. Không restart/dispose bridge hoặc server OpenCode thật. Không thêm dependency.

## Tiêu chí nghiệm thu

- Test đỏ trước sửa/xanh sau sửa với hai chat/project: user prompt → busy → thinking → tool start/result → permission/todo → child activity giữ nguyên thứ tự; response cuối có text mới đưa chat/project lên; sau đó thêm tool/status không đổi thứ tự. lastActivityAt vẫn tăng đúng.
- Test các backend/adapter: lời dẫn trước tool, reasoning-only, aborted/interrupted/error, text rỗng không tăng mốc; response cuối tăng mốc đúng một lần; identity/timestamp qua duplicate, out-of-order và reconnect đúng.
- Unit/widget test chứng minh cùng thứ tự ở list server/global/project, bộ lọc server, ghim và tie-breaker; đổi attention/busy không tự đưa lên. Giữ hành vi badge/request/stale/cleanup.
- Snapshot/cache/restart khi chưa mở chat vẫn giữ mốc và thứ tự đã biết. Bridge fixture có mtime/metadata thay đổi mà response không đổi, response mới thật, nhiều trang, cache warm và Antigravity thiếu timestamp. Có bằng chứng ngân sách request/scan hữu hạn.
- Worker chỉ chạy test liên quan và analyze; **không chạy full verify hoặc build** trong lượt worker. Wrapper chạy `scripts/verify.sh` cuối một lần; điều phối chỉ chạy simulator sau gate xanh nếu cần nghiệm thu. Không suy ra xanh từ sessionidle hoặc wrapperexit0.
- Flutter trong worker phải đi qua helper cục bộ từ root worktree: `python3 .runs/task-095-20261208/flutter.py --app <lệnh và tham số Flutter>`; helper dùng khóa chung với091–094. Tác vụ chờ khóa hoặc test dài chạy nền, lưu log/exit riêng trong worktree, không để timeout công cụ ngắt giữa chừng.
- Báo cáo ngắn tiếng Việt nêu trigger/hành vi trước-sau, file thay đổi, log/exit thật, những kiểm tra còn chờ và giới hạn lịch sử/backend chưa xác minh.

## Ngoài phạm vi

Không đổi thứ tự message bên trong màn chat, không sửa autoscroll chat; không triển khai task058/083 hoặc thay chính sách thông báo/autoarchive/watchdog. Không sửa phần auth/account của091, UI bàn giao092, quyền thông báo093 hoặc luồng cài provider094. Không sửa checkout chính/checkout khác, tự commit/push/PR/merge/buildRelease/deploy.
