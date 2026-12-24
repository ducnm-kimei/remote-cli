---
id: "116"
title: Gỡ điểm nghẽn dò quan hệ phiên và thêm số đo cho rc-bridge
phase: 1
depends: []
---
## Vấn đề (đo trên server thật, ~7.800 quan hệ cha–con)
- `poll_completed_sessions` (vòng ~2 giây) và `inspect_session` (mở chat, gửi tin) đều đi qua `_process_signals`, mà `_process_signals` luôn gọi `discover_native_children`.
- `_discover_native_children` gọi `SessionLinks.add` cho **mọi** subagent, mỗi cái mở kết nối + `BEGIN IMMEDIATE` riêng, cộng một `INSERT OR REPLACE INTO native_children` riêng. Một lượt mất ~114 giây; bridge ghi đĩa 4 MB/giây liên tục.
- `native_degraded = True` suốt lượt dò, khiến `SessionLinks.check` trả `blocked` cho **mọi** phiên. Hậu quả: tự lưu trữ ra 0 hơn 13 giờ.

## Yêu cầu
1. **Chỉ ghi cái mới.** Đọc một lần các cặp đã biết (`edges`, `native_children`); chỉ ghi quan hệ mới hoặc đổi đường dẫn, gộp trong một giao dịch. Lượt dò không có gì mới không được ghi dòng nào vào `relations.sqlite3`. Giữ nguyên kiểm tra của `add` (không đổi opener, không tạo chu trình).
2. **Không dò toàn bộ ở đường nhanh.** `poll_completed_sessions` không dò quan hệ. `inspect_session` chỉ dò thư mục `subagents` của đúng phiên đó. Dò toàn bộ chỉ còn ở `refresh_snapshot`.
3. **An toàn khi lưu trữ.** Trước khi lưu trữ, hoàn tất hoặc kiểm tra quan hệ của một phiên Claude, dò lại thư mục `subagents` của chính phiên đó, để subagent mới không bị bỏ sót.
4. **Không khoá toàn cục khi dò lại.** Trong lúc dò lại, giữ kết quả của lượt thành công trước. Chỉ khoá toàn bộ khi chưa có lượt dò nào hoàn tất. Project đọc lỗi chỉ khoá các phiên của project đó (và phiên không xác định được project), không khoá phiên của project khác. Nếu lượt dò ném lỗi giữa chừng, trạng thái không được kẹt ở "khoá tất cả" khi đã có lượt thành công trước, và lỗi phải được ghi log.
5. **Số đo trong `bridge.log`** (không ghi nội dung tin nhắn, đường dẫn dự án, tiêu đề, ID phiên đầy đủ, header hay secret):
   - mỗi yêu cầu HTTP có mã >= 400 hoặc mất >= 1 giây: phương thức, route đã thay ID bằng `:id`, mã trả về, mã lỗi, thời gian ms. Không tính luồng `/events`.
   - `http.internal_error` kèm tên lớp ngoại lệ và tên hàm + số dòng trong `rc_bridge.py` (không kèm message của ngoại lệ).
   - mỗi lượt `refresh_snapshot`: thời gian ms, số quan hệ mới; chỉ ghi khi >= 1 giây hoặc có quan hệ mới.
   - mỗi lượt `auto_archive` áp dụng: số đã lưu trữ và số bị giữ theo từng lý do (`recent`, `viewed`, `restore_hold`, `running`, `relation`, `held`, `process_probe`, `error`).
   - Log phải có giới hạn kích thước (xoay vòng) nếu hiện chưa có; file vẫn quyền 0600.
6. **Test chập chờn.** `test_abort_resume` (`test_send_and_duplicate_interrupt_wait_for_actual_process_exit` trả 409 thay vì 202) và `test_images.AntigravityImageTest.test_live_initialize_must_also_advertise_images` thỉnh thoảng đỏ khi máy bận. Tìm nguyên nhân đua thật và sửa ở test (hoặc ở code nếu là lỗi code, ghi rõ trong báo cáo). Không bỏ qua test, không tăng sleep mù.

## Ngoài phạm vi
App Flutter, Codex, lỗi 409 trong app, thay đổi cấu trúc cơ sở dữ liệu, quy tắc giữ phiên cha khi phiên con còn chạy (**giữ nguyên hành vi này**).

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/`.

## Nghiệm thu
Có test cho từng mục:
- Fixture >= 2.000 subagent: lượt dò thứ hai không ghi dòng nào (kiểm bằng `total_changes` hoặc theo dõi câu lệnh ghi) và nhanh hơn rõ rệt.
- `poll_completed_sessions` không gọi dò toàn bộ; `inspect_session` chỉ đọc thư mục của phiên đó.
- Trong lúc một lượt dò khác đang chạy, phiên không có con vẫn được `auto_archive` lưu trữ.
- Subagent đang chạy xuất hiện sau lượt dò toàn bộ vẫn giữ được phiên cha khỏi bị lưu trữ.
- Project lỗi chỉ khoá phiên của nó.
- Log có số đo và không chứa nội dung tin nhắn hay đường dẫn dự án.
- `scripts/verify.sh` xanh.
Không để sót tiến trình con sau test.
