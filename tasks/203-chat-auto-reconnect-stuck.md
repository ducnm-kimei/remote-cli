---
id: "203"
title: "Chat tự nối lại khi luồng bridge đứt (không cần bấm Kết nối lại/refresh)"
phase: 6
depends: []
---
## Bối cảnh
Người dùng báo (iPhone, 29/12 13:47): khi mạng/luồng đứt, màn chat một session Claude hiện "Mất kết nối Claude Code. Hãy thử kết nối lại." + nút "Kết nối lại", header "Không phản hồi 42 phút", tin nhắn kẹt "Chưa rõ đã gửi chưa", và "Không đồng bộ được cờ tự duyệt với bridge". App **không tự nối lại**; chỉ khi người dùng thoát ra ngoài và refresh danh sách thì các session mới nối lại.

**Lưu ý:** các quan sát dưới đây (kể cả số dòng) đọc từ code cũ hơn 109 commit. `main` hiện tại đã có task 199, 200 và #136 (tự nối lại bridge). Kiểm tra lại trên code hiện tại trước: phần nào đã được xử lý thì chỉ thêm test xác nhận, không viết trùng cơ chế.

Quan sát từ code cũ (chưa tái hiện được):
- Banner nằm ở `features/chat/chat_screen.dart` (~dòng 1590): hiện khi `!state.connected` và SSH `ConnectionStatus != reconnecting`, tức tầng SSH coi là `ready` nhưng luồng sự kiện bridge của chat đã mất.
- `state.connected` chỉ trở lại `true` khi chat nhận `reconnected`/`server.connected` (`chat_controller.dart` ~405–420), phát từ vòng SSE `core/bridge/rc_bridge_client.dart` (`_run`, ~1064–1165).
- Nút "Kết nối lại" gọi `ConnectionManager.retryNow` (`connection_manager.dart` ~1149). Nhánh không-reconnecting chỉ gọi `checkHealth`, vốn `return` ngay nếu `attempt.running`/status ≠ ready hoặc probe HTTP/SSH thành công; không có đảm bảo nó đánh thức vòng SSE (`retryEventsNow` chỉ gọi qua `transportRetries` ở `lanes_controller.dart` ~297).
- Vòng SSE `_run` thoát hẳn (không còn thử lại) nếu `client._scope.closed` hoặc `operation.superseded`; `await client.beforeReconnect` (checkHealth) nằm giữa các lần thử lại.
Nghi vấn chính: vòng SSE bridge chết/treo (hoặc chat không còn nhận tín hiệu `reconnected`) trong khi tầng SSH vẫn "ready", nên không tầng nào kích hoạt nối lại.

## Phạm vi
`app/lib/features/chat/**`, `app/lib/features/lanes/lanes_controller.dart`, `app/lib/core/bridge/rc_bridge_client.dart`, `app/lib/core/connection/**`, `app/test/**` tương ứng. Không đổi bridge Python, host key/xác thực, keepalive 30+30 giây; không thêm cơ chế giữ app chạy nền.

## Yêu cầu
1. Tái hiện bằng test (fake bridge/SSE): luồng bridge đứt khi SSH vẫn `ready` (cả trường hợp server đóng stream, lỗi idle-timeout, và `beforeReconnect` chậm) → xác định bước nào khiến chat kẹt `connected=false`. Ghi nguyên nhân gốc vào mô tả PR.
2. Sửa để chat **tự** nối lại với backoff sẵn có (1/2/5/10/30 s), không cần bấm nút, không cần refresh danh sách. Vòng SSE không bao giờ thoát vĩnh viễn trong khi client còn sống; nếu scope bị thay (đường hầm mới) thì client/luồng mới phải được gắn lại và phát `reconnected`.
3. Nút "Kết nối lại" luôn đánh thức vòng SSE bridge ngay (kể cả khi `checkHealth` thoát sớm) và nối lại phía lane.
4. Khi app resume từ nền, nếu chat đang `connected=false` thì thử nối lại ngay một lần.
5. Sau khi nối lại: đồng bộ lại lịch sử (đã có `refresh`), gửi lại hộp thư đi "Chưa rõ đã gửi chưa" theo cơ chế outbox hiện có, và đồng bộ lại cờ tự duyệt với bridge (thông báo "Không đồng bộ được cờ tự duyệt" phải tự biến mất khi đồng bộ thành công).
6. Header "Không phản hồi N phút" phải xóa khi luồng nối lại và có sự kiện mới.

## Nghiệm thu
1. Test: stream đứt khi SSH ready → chat tự về `connected=true` không có thao tác người dùng; vòng SSE không thoát vĩnh viễn; nút nối lại đánh thức ngay; resume kích hoạt nối lại; cờ tự duyệt đồng bộ lại sau nối lại.
2. `flutter analyze` sạch; chạy test liên quan. Baseline đỏ sẵn: không sửa, chỉ ghi rõ, không thêm lỗi mới.
3. Chỉ format file bạn sửa. Không commit thư mục tạm của test.
