---
id: "158"
title: Bridge không còn đứng cứng; danh sách phiên nhanh; một dòng cho tiến trình viết code
phase: 5
depends: []
---
Nhánh tổng sau PR #108 (task 154–157). Mọi mục dưới đây đã có nguyên nhân **được đo**, không phải phỏng đoán.

## Nguyên nhân đã chứng minh (11/12/2026, HP)
1. **Bridge đứng cứng (4 lần).** Tái hiện cô lập trên HP (cổng 4098, bản sao dữ liệu, `gdb`): kẹt sau 22–27 giây dưới tải. Stack native: một luồng trong `sqlite3_step` giữ mutex của kết nối và chờ GIL để chạy hàm Python gọi ngược; luồng khác giữ GIL và chờ đúng mutex đó. Hàm gọi ngược là `set_trace_callback` trên kết nối dùng chung `Bridge.db`. Chương trình tối thiểu (chỉ sqlite + trace callback + nhiều luồng) cũng đứng cứng; bỏ callback thì chạy 3,8 triệu truy vấn không kẹt. Task 157 đưa vào đường truy cập `self.db` không giữ khóa (`native_session`) từ nhiều luồng.
2. **Bão `/sessions`.** Bộ đo thời gian giữ khóa: `_session_page` giữ `Bridge.lock` 50–60% thời gian. Hồ sơ cProfile: ~70% thời gian của một lần dựng trang là `_claude_key_for_native` quét toàn bộ chỉ mục transcript bằng `pathlib` cho từng phiên (task 154, `sync_derived_links`): hơn 270.000 lần/3 lần gọi.
3. **Thẻ tiến trình của 157** chạy trong mọi luồng request (`publish_workers` ngay trong `prompt`, `session()`, `_reap`): 127.906 mẫu CPU ở `_worker_card` dưới tải.

## Đã sửa (bridge/rc_bridge.py)
1. `BridgeConnection` (lớp con `sqlite3.Connection`): ghi nhận lệnh ghi bảng `sessions` **sau khi chạy**, không còn `set_trace_callback`. `native_session` giữ `self.lock` khi đọc.
2. `_indexed_names(files)`: bảng `stem → đường dẫn` dựng một lần cho mỗi chỉ mục, thay 5 chỗ quét tuyến tính. Một lần dựng trang trên HP: 0,57–0,75 s → 0,21–0,23 s.
3. `session_page_coalesced` cho `GET /sessions`: các yêu cầu giống hệt đang chạy dùng chung một lần tính; trang đã xong dùng lại tối đa 1 s trừ khi có sự kiện `session.*`/`worker.*` (EventBus.generation). `refresh=1` không bao giờ dùng lại trang đã xong; lỗi không được lưu.
4. Luồng nền `_worker_publisher` là nơi duy nhất tính thẻ; request chỉ đánh thức (`request_worker_publish`). Mỗi lượt có ngân sách 0,5 s và tiếp tục từ phiên cha dừng lại.
5. **Một dòng cho mọi tiến trình viết code:** `worker_summary` gộp mọi tiến trình của một phiên cha thành một thẻ `workers:<khoá phiên>`: trạng thái chung, % cộng dồn số bước (không có bước nào thì theo số tiến trình xong), `workers {total, finished, running, failed}`, `sessionId` của tiến trình mới nhất mở được.

## Đã sửa (app)
`WorkerTask`/`WorkerTaskCard`: đọc `workers`, hiện dòng "N tiến trình · M hoàn tất" khi N > 1.

## Tiêu chí nghiệm thu
- `test_db_reentry` (4), `test_page_coalesce` (7), `test_worker_cards` (17, gồm thẻ gộp, mã thẻ ổn định, ngân sách lượt, request không tự tính thẻ), `worker_task_card_test` (app) xanh; mọi test bridge và Flutter hiện có xanh.
- Cô lập trên HP, cùng dữ liệu: bản main kẹt trong 22–27 s; bản sửa không kẹt trong 420 s (24 client) và 120–150 s (4 client).

## Chưa làm (tách task riêng)
- Lưu trữ tự động phiên cook đã xong (`COOK_RESULT: done|stopped`), hội tụ nhanh phiên cũ bị thay thế.
- PATCH/DELETE phiên nền trả 404 thay vì 200 idempotent.
- App tự đăng ký lại mật khẩu khi gặp 401 giữa chừng; giới hạn số `/sessions` song song; nút "Bridge không phản hồi".

## Phạm vi
`bridge/rc_bridge.py`, `bridge/tests/`, `app/lib/features/chat/worker_task_card.dart`, `app/test/features/chat/`.
