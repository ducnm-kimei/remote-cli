---
id: "180"
title: Ổn định kết nối app–bridge qua relay: bỏ upload cây phiên 660 KB, gộp /permissions, bỏ chờ lock 2s (gộp task 178 + 179, một PR)
phase: 5
depends: ["165"]
---

> Trạng thái: **người dùng yêu cầu gộp hai việc vào một PR ngày 22/12/2026.** Làm cả Phần A (app + route cây phiên) và Phần B (bridge lock `/permissions`) trên cùng một nhánh. Hai phần chạm các vùng khác nhau của `rc_bridge.py`: Phần A chỉ sửa route `/session-links/tree`, Phần B chỉ sửa `permissions()`/lock/tick nền. Mỗi phần có tiêu chí nghiệm thu riêng; PR chỉ đạt khi đủ cả hai.

# PHẦN A — poll cây phiên và gộp /permissions ở app

## Mục tiêu

Mỗi lần làm mới danh sách phiên, app không upload hàng trăm KB nữa; poll cây phiên không làm request timeout/bị cắt; không còn lỗi `400 invalid_json` do body bị đứt.

## Bằng chứng (log bridge 22/12/2026)

- `POST /session-links/tree`: Mac `request_bytes=662067`, `receive_ms` 1,2–2,1s (tăng dần), `process_ms` chỉ 18–47ms. HP `request_bytes=83244`, `receive_ms` 1,1–3,2s. Server xử lý nhanh, thời gian mất ở **upload**.
- Mac 18:42:14: `POST /session-links/tree status=400 code=invalid_json request_bytes=319 receive_ms=23436` (hai lần) — client đã bỏ giữa chừng, body bị cắt.
- `lanes_controller.dart:1736` gửi tối đa 1024 phiên, mỗi phiên kèm `directory`, `title`, `explicitParent`; client `RcBridgeClient` có `timeout` mặc định 10s cho mọi request (`rc_bridge_client.dart:18`).
- Lỗi chuyển mạng bị nuốt (`catch (_) {}` ở `lanes_controller.dart` quanh `sessionDisplayParents`) nên app giữ cạnh cũ và không báo gì → cây phiên "nhảy" khi lúc được lúc không.

## Phạm vi được phép sửa

`app/lib/core/bridge/rc_bridge_client.dart`, `app/lib/features/lanes/lanes_controller.dart`, `bridge/rc_bridge.py` (route `/session-links/tree`), test tương ứng, `bridge/README.md`. Giữ tương thích bridge cũ (không có capability mới thì dùng đường cũ).

## Yêu cầu

1. Bridge đã biết phiên của chính nó. Thêm chế độ không cần upload danh sách: app chỉ gửi **id đã thay đổi** hoặc không gửi gì và bridge trả cạnh từ dữ liệu lưu sẵn (kèm `etag`/`since` để trả 304 hoặc rỗng khi không đổi). Công bố bằng capability trong `/info`.
2. Nếu vẫn phải gửi danh sách: chỉ gửi trường tối thiểu, bỏ `title` và `directory` khi bridge đã có, giới hạn kích thước (< 32 KB) và chia lô.
3. Không poll lại khi danh sách phiên không đổi so với lần trước (so khóa+updatedAt).
4. Đặt timeout riêng ≥ 30s cho route này, không dùng 10s chung; khi hủy, đóng kết nối thay vì để bridge chờ body dở.
5. Lỗi transport không bị nuốt im lặng: ghi `diagnostics` và đánh dấu "cây phiên có thể cũ" thay vì xóa/giữ ngầm.

6. **Gộp `GET /permissions` ở app** (`bridge_session_client.dart`, `multi_agent_client.dart`): nhiều nơi gọi cùng lúc dùng chung một request đang bay (single-flight), không gọi chồng; khi đã nối SSE thì cập nhật theo sự kiện `permission.*` thay vì poll lại. Chỉ sửa app; phần lock phía bridge thuộc task 179, **không sửa route `/permissions` trong `rc_bridge.py`**.

## Nghiệm thu

- Mac với ~1000 phiên: `request_bytes` trung bình < 32 KB hoặc 0; không còn `400 invalid_json` trong log 24 giờ.
- Test bridge cho route mới và đường tương thích cũ; test app cho timeout, không-poll-khi-không-đổi, lỗi transport hiện rõ.
- `scripts/verify.sh` xanh.

# PHẦN B — bridge: /permissions không chờ Bridge.lock

## Mục tiêu

`GET /permissions` trả lời trong < 50ms ngay cả khi bridge đang `reap`, `auto_archive`, `refresh_snapshot` hoặc `live_watch`. Không có request đọc nhẹ nào phải chờ tick nền giữ lock quá 200ms.

## Bằng chứng (server vctech, 4 lõi, load 7, log 22/12/2026)

- 2650 request `GET /permissions`: **2316 (87%) có `process_ms` ≈ 1.95s**, chỉ 27 cái < 100ms; `response_bytes=2` (danh sách rỗng). Cao điểm tới 1078 request/giờ.
- Handler `permissions()` (`bridge/rc_bridge.py`, quanh dòng 17364) chỉ `with self.lock:` rồi dựng danh sách → 2s là **thời gian chờ lock**, không phải xử lý.
- `bridge.reap duration_ms≈1000` (`completion_ms` ≈ 970–990ms) xuất hiện cùng khoảng; Mac có `refresh_snapshot` 1.1s và `live_watch` lâu hơn (xem task 169).
- Mac/HP: `/sessions` `process_ms` 735ms cùng kiểu.

## Phạm vi được phép sửa

`bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`.

## Yêu cầu

1. **Đo trước** (ghi số vào báo cáo): chạy bridge test với tick nền giả lập giữ lock 1–2s, đo `GET /permissions`. Xác định đúng thread/hàm giữ lock lâu bằng log thời gian giữ (thêm đo `lock_held_ms` trong `reap`, `completion`, `refresh_snapshot` nếu thiếu) — không đoán.
2. **`permissions()` không lấy `Bridge.lock` rộng**: giữ `pending` dưới lock riêng nhỏ (hoặc snapshot bất biến được thay thế nguyên khối khi `pending` đổi), `explain_permission` chạy ngoài lock. `reply`/`_resolve`/`reject_permissions` dùng cùng lock nhỏ đó, giữ nguyên ngữ nghĩa (không để hai bên cùng giải quyết một yêu cầu).
3. **Đưa việc chậm ra ngoài lock** ở các tick đã đo thấy giữ lock lâu (`poll_completed_sessions`/`completion`, đọc file phiên, `ps`/`lsof`, `signals`): đọc/tính trước, chỉ lấy lock để áp kết quả. Không đổi thứ tự sự kiện SSE.
4. Các route đọc nhẹ khác (`/info`, `/accounts`, `/permissions`) không lấy lock của tick nền; nếu bắt buộc thì có giới hạn thời gian và trả dữ liệu cache kèm cờ cũ.
5. Giữ an toàn luồng: không đua dữ liệu, không deadlock (thứ tự lấy lock nhất quán, ghi chú trong code).

## Nghiệm thu

- Test: khi một thread khác giữ `Bridge.lock` 2s, `GET /permissions` vẫn trả < 200ms; `reply` đồng thời với hai yêu cầu cùng id chỉ một bên thành công.
- Test hồi quy cho các route quyền hiện có (Claude, Codex, opencode, agy) vẫn xanh.
- Số đo trước/sau trong báo cáo; `scripts/verify.sh` xanh (chạy lại khi load < 10 nếu test timing flake).
