---
id: "077"
title: App không được đóng SSH và reload chat chỉ vì SSE rớt hoặc bridge trả 5xx — kiểm tra health trước
phase: 6
depends: ["007", "069"]
---
## Bối cảnh (người dùng 2026-12-07)
App liên tục "kiểm tra kết nối" rồi reload chat; đồng bộ server rất lâu. Đã xác minh trong code:
- `ConnectionManager.reportSseFailure` (`app/lib/core/connection/connection_manager.dart` ~1104) gọi **ngay** `_connectionLost` (đóng toàn bộ SSH rồi nối lại) khi server đang `ready`, không kiểm tra health. Được gọi từ `chat_controller.dart` ~787 và `lanes_controller.dart` ~495, ~529.
- `rc_bridge_client.dart` ~397–401 coi **hai phản hồi 5xx liên tiếp** của bridge là lỗi transport. 5xx là bridge/CLI trả lời được, tức đường SSH vẫn sống.
- Trong khi đó `checkHealth` đã có logic thử nhiều lần trước khi kết luận mất tunnel.

## Mục tiêu
Chỉ dựng lại SSH khi chính đường SSH/tunnel hỏng. Lỗi SSE hoặc lỗi backend chỉ phục hồi luồng SSE/yêu cầu đó trên tunnel hiện có.

## Phạm vi
`app/lib/core/connection/**`, `app/lib/core/bridge/rc_bridge_client.dart`, `app/lib/core/ssh/**` (chỉ nếu cần hỏi trạng thái tunnel), `app/lib/features/chat/chat_controller.dart` và `app/lib/features/lanes/lanes_controller.dart` (chỉ phần xử lý lỗi SSE/reconnect), test tương ứng. Không đổi bảo mật SSH.

## Yêu cầu
1. `reportSseFailure` không đóng SSH ngay: chạy probe health (timeout ngắn, thử lại như `checkHealth`) trên tunnel hiện tại. Health sống → chỉ mở lại SSE với backoff; health chết (timeout/socket/tunnel đóng) → mới `_connectionLost`. Nhiều báo lỗi đồng thời chỉ sinh một probe.
2. Server chỉ có bridge hoặc opencode lỗi riêng: một backend lỗi không làm đứt backend còn lại; phải probe đúng backend và chỉ đóng SSH khi không đường nào qua tunnel trả lời.
3. HTTP 5xx từ bridge **không** tính là lỗi transport. Timeout/socket error mới tính, và vẫn đi qua probe ở mục 1.
4. Mở lại SSE trên tunnel còn sống thì bù sự kiện bị lỡ như hiện nay nhưng **không** reload toàn bộ chat/đưa transcript về trạng thái loading; giữ vị trí cuộn.
5. SSE rớt liên tục (backend hỏng kéo dài): backoff tăng dần có trần, một thông báo lỗi nêu đúng backend, không nhấp nháy "đang kết nối lại" toàn server.
6. Ghi log chẩn đoán gọn (không secret): lý do reconnect, kết quả probe, thời gian từng bước của một lần kết nối/đồng bộ server (SSH, kiểm tra bridge, info, danh sách session) để biết bước nào chậm.

7. Tiêu chí duy nhất để dựng lại SSH: ping/probe trên chính SSH thất bại (không suy ra từ lỗi HTTP/SSE). Request quá hạn khi main isolate bận (giải mã, vẽ) không được tính ngay là mất mạng — probe lại trước.
8. App quay lại foreground hoặc đổi mạng khi đang chờ backoff → thử nối/probe ngay.
9. Một thông báo mất kết nối duy nhất: khi banner "Đang kết nối lại…" hiện thì ẩn khối "Mất kết nối server…"; bỏ chữ "Claude" gắn cứng, dùng đúng tên backend của session (chuyển từ task 058).


## Bổ sung 2026-12-07: mở chat của session bị treo làm đứt SSH liên tục (đã điều tra trên server HP)
Bằng chứng: session cha `busy` 18 phút, tool `task` đang chạy; session con `busy`, tool `read` chờ quyền `external_directory`. Lịch sử session cha **47 tin = 2,4 MB** (tin lớn nhất 230 KiB), server trả trong 0,04s. App tải `limit=100` (cả 2,4 MB) với timeout 5s (`OpencodeClient.timeout`), lặp mỗi 5s khi `busy` (`_startPolling`), giải mã trên main isolate; `_readPart` đếm 2 lần timeout khi `busy` rồi `_disconnected(report: true)` → `reportSseFailure` → đóng SSH → nối lại → tải lại → lặp vô hạn. Session treo thì `busy` mãi nên không bao giờ thoát. Phần quá hạn trên iPhone là suy luận (chưa đo trên thiết bị) — hãy tái hiện bằng fake server chậm/nặng trước khi sửa.

10. Quá hạn/lỗi khi đọc **lịch sử** không bao giờ được tính là mất tunnel hay gọi `reportSseFailure`; chỉ hiện lỗi tại chat kèm "Thử lại". Timeout đọc lịch sử tính riêng (đủ cho vài MB, ví dụ 30s), không dùng 5s của health.
11. Không tải lại cả trang lịch sử mỗi 5s khi SSE đang khoẻ (chuyển từ task 058 mục 4); khi cần đối chiếu lúc `busy` chỉ lấy vài tin cuối. Không chạy chồng hai lần tải lịch sử.
12. Lần mở đầu tải trang nhỏ (ví dụ 20 tin) rồi "tải thêm"; không tự phình `_historyLimit` sau mỗi lần nối lại.
13. (Quyền của session con và xử lý session treo → task 083.)
14. Test: fake server trả lịch sử 3 MB chậm 8s cho session `busy` → số lần mở SSH không đổi, chat vẫn dùng được; không có request lịch sử định kỳ khi SSE khoẻ.

## Kiểm thử
- SSE lỗi một lần, health sống → số lần mở SSH không đổi, SSE mở lại, transcript không về loading.
- Health chết → reconnect đúng một lần dù nhiều nơi cùng báo.
- Bridge trả 500 năm lần liên tiếp, tunnel sống → không đóng SSH.
- Bridge hỏng, opencode sống → chat opencode không gián đoạn.
- Resumed khi đang backoff → thử ngay; tunnel sống → không reconnect.
- Widget: chỉ một thông báo mất kết nối; session opencode không nhắc "Claude".
- Test reconnect cũ (007) vẫn xanh.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo log thời gian từng bước đồng bộ (đo được trên fake; nêu rõ phần chưa đo trên máy thật). Không gây tải nhân tạo trên máy, không để lại tiến trình/file tạm.
