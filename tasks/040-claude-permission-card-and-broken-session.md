---
id: "040"
title: Mất kết nối server khi Claude đang chờ quyền — khôi phục thẻ xin quyền và session sau khi kết nối lại
phase: 6
depends: ["031", "038", "041"]
---
## Bối cảnh (người dùng 2026-12-06)
"khi chat xin quyền thì bấm vào không thấy phần xin quyền trong chat và session chat đó hỏng luôn không load lại được."

Luồng hiện có: Claude chạy với `--permission-prompt-tool mcp__rcbridge__approve`; `mcp_stdio` chuyển yêu cầu sang `Bridge.approve()` (`bridge/rc_bridge.py` ~1321) → `permission.requested` (SSE) → app `permission.asked` → thẻ `PermissionCard`; sau khi tải lại, thẻ chỉ khôi phục từ `GET /permissions` (`chat_controller.dart` ~335 `permissionRequests`). **Người dùng làm rõ (2026-12-06): lúc đó app không kết nối được server nên không thấy thẻ xin quyền.** Gốc là mất kết nối; cần đảm bảo sau khi kết nối lại thẻ và session phục hồi, và lúc đang mất kết nối UI nói rõ lý do thay vì im lặng/hỏng. Các giả thuyết còn lại (bước 1 xác nhận):
- **A. Mất thẻ**: thẻ chỉ nằm ở `state.requests` + `requestAnchors`; nếu SSE rơi lúc app nền/mạng đổi hoặc anchor không tìm được tin để gắn, timeline không vẽ thẻ dù bridge còn `pending`. `permissions()` trả mọi yêu cầu của mọi session — kiểm tra lọc đúng session và `_applyRequests` không bỏ vì `sessionID` đã `scoped()`.
- **B. Session kẹt**: `approve()` chặn tối đa 30 phút (`permission_seconds`); runtime vẫn `busy` nên mọi prompt mới nhận `409 session_busy`, tải lại thấy "đang chạy" mãi. Nếu bridge/daemon khởi động lại hoặc `reject`/hết hạn, file jsonl của Claude có `tool_use` không có `tool_result` → `--resume` có thể lỗi 400 (Claude API yêu cầu `tool_result` cho mỗi `tool_use`) → session "hỏng", không tải được tiếp.
- **C. Lỗi parse làm hỏng cả lần tải**: `BridgePermission.fromJson`/`bridgeList` ném nếu một yêu cầu có trường lạ (vd `tool_use_id`/`createdAt`/`input` không đúng kiểu) → `refresh()` của chat thất bại, màn session không tải.

## Triệu chứng đang xảy ra (người dùng 2026-12-06, 08:5x)
"app thực sự đang bị treo và mất kết nối nhưng vẫn hiển thị là đang suy nghĩ và vẫn có hộp chat xin quyền nhưng bấm duyệt quyền thì không duyệt được."
Đã kiểm tra phía Mac cùng lúc: opencode `:4096` trả `GET /permission` = `[]` và `GET /session/status` = `{}` (không có quyền chờ, không có phiên chạy); bridge `:4097` chỉ LISTEN, không có kết nối nào. Vậy **UI app đang giữ trạng thái cũ** ("đang suy nghĩ", thẻ quyền) không còn tồn tại trên server; app không phát hiện kết nối chết nên không dọn, và nút duyệt gọi vào yêu cầu/kết nối không còn (404 `permission_not_found` hoặc lỗi mạng) mà không giải thích.

## Yêu cầu bổ sung (ưu tiên cao nhất)
A. **Phát hiện kết nối chết nhanh**: khi SSE/tunnel/bridge không phản hồi (mất heartbeat > ~20s, hoặc request lỗi liên tiếp), chuyển ngay chat sang trạng thái "Mất kết nối" — **ngừng hiển thị "đang suy nghĩ"/tiến trình giả**, hiện banner và nút "Kết nối lại".
B. **Thẻ quyền khi mất kết nối**: không xoá thẻ nhưng vô hiệu nút duyệt kèm lý do "Mất kết nối — không thể duyệt. Đang kết nối lại…" (không để người dùng bấm vào nút không làm gì).
C. **Đối chiếu sau khi kết nối lại**: lấy lại quyền đang chờ và trạng thái session từ server; thẻ quyền không còn trên server bị gỡ khỏi UI (hiện dòng "Yêu cầu quyền đã kết thúc"), "đang suy nghĩ" chỉ giữ nếu server báo `busy`; nếu server báo idle mà UI đang busy thì về idle.
D. **Duyệt thất bại phải có phản hồi**: lỗi 404/timeout khi trả lời quyền → thông báo rõ nguyên nhân ("yêu cầu đã hết hạn" / "mất kết nối") và đồng bộ lại danh sách quyền; không im lặng, không để nút quay mãi.
E. Test các mục A–D bằng fake (SSE ngắt giữa lúc `busy` + quyền đang chờ; kết nối lại khi server đã `idle` và `permissions=[]`; trả lời quyền khi 404).

## Yêu cầu
0. **Trạng thái mất kết nối rõ ràng trong chat**: khi SSH/bridge mất kết nối lúc session `busy` hoặc đang chờ quyền, hiện banner "Mất kết nối server — có thể Claude đang chờ bạn duyệt quyền", tự thử kết nối lại (backoff), không để màn chat trống/lỗi chung; kết nối lại xong tự đồng bộ `GET /permissions`, trạng thái session và lịch sử. Không đánh dấu session là hỏng khi chỉ do mất kết nối.
1. **Tái hiện và ghi bằng chứng** bằng fake: gọi `Bridge.approve` với claude giả đang `busy`, rồi (a) ngắt SSE giữa chừng, (b) restart bridge, (c) tool_use thiếu `tool_result` trong jsonl; ghi cái nào gây "không có thẻ" và cái nào gây "session hỏng". Nêu rõ giả thuyết nào đúng.
2. **Thẻ luôn hiện khi bridge còn pending**: sau mỗi lần tải/kết nối lại và định kỳ khi session `busy`, app đồng bộ `GET /permissions` cho đúng session và vẽ thẻ ngay cả khi không có anchor (neo cuối timeline). Bấm vào mục "đang chờ quyền" (nếu có chỉ báo) cuộn tới thẻ. Hiển thị lệnh/đường dẫn của công cụ Claude (`Bash`, `Edit`, `Write`… từ `tool` + `input`), không chỉ chuỗi JSON.
3. **Parse chịu lỗi**: một yêu cầu quyền hỏng không được làm hỏng cả lần tải (bỏ qua mục đó, ghi cảnh báo không chứa nội dung); thiếu trường tuỳ chọn không ném.
4. **Không để session kẹt/hỏng**: 
   - Khởi động lại bridge → mọi `pending` cũ của Claude được từ chối sạch và session ở trạng thái idle, gửi tiếp được.
   - `--resume` gặp `tool_use` mồ côi: bridge phát hiện (hoặc bắt lỗi khởi động) và phục hồi — bổ sung `tool_result` lỗi cho tool_use mồ côi vào bối cảnh gửi tiếp, hoặc báo lỗi rõ ràng + nút "Tiếp tục phiên (bỏ lượt chờ quyền)"; không được khiến lịch sử không đọc được. Chọn cách an toàn và không sửa file jsonl gốc của người dùng nếu có phương án khác; nếu buộc phải sửa thì sao lưu trước và nêu trong báo cáo.
   - Hết 30 phút/từ chối từ app → Claude nhận `deny`, lượt kết thúc, session về idle.
5. Tải lịch sử không phụ thuộc vào đọc quyền: `GET /permissions` lỗi vẫn hiện lịch sử tin nhắn (đã có `_readPart` độc lập — giữ và thêm test).
6. Không log `input` của công cụ (có thể chứa secret/đường dẫn).

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/core/bridge/**`, `app/lib/core/agents/bridge_backend.dart`, `app/lib/features/chat/**` (reducer, controller, timeline, `request_cards.dart`), test tương ứng. Làm sau 038 vì cùng đụng chat controller/composer.

## Kiểm thử
- Python: claude giả xin quyền → `/permissions` có đúng 1 mục; reply once/always/reject; restart → pending bị từ chối, session gửi tiếp được; jsonl có `tool_use` mồ côi → resume không lỗi hoặc báo lỗi có hướng phục hồi.
- Dart: mất SSE rồi tải lại vẫn thấy thẻ; yêu cầu thiếu anchor vẫn có thẻ; một yêu cầu parse lỗi không làm hỏng lần tải; `GET /permissions` lỗi vẫn hiện lịch sử; thẻ hiện lệnh Bash/đường dẫn Edit.
- Widget: bấm chỉ báo chờ quyền cuộn tới thẻ; trả lời xong thẻ biến mất, lượt chạy tiếp.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo nêu nguyên nhân thật của "không thấy thẻ" và "session hỏng" kèm bằng chứng từ bước 1.

## Ngoài phạm vi
- Đổi chế độ quyền của Claude (bypass/accept-edits) — thuộc quyết định sản phẩm riêng.
