---
id: "076"
title: Sửa test bridge chập chờn khi máy tải cao (antigravity đọc file quá sớm, ngưỡng thời gian cứng)
phase: 6
depends: ["069"]
---
## Bối cảnh
`scripts/verify.sh` là cổng merge duy nhất, nhưng 4 lần verify liên tiếp của task 073 và 075 (2026-12-07) đỏ vì **test có sẵn trên `main`**, mỗi lần một test khác, chỉ khi máy tải ≥ 11 (chạy 2 task song song); chạy riêng từng test đều xanh 3/3:

1. `test_antigravity.AntigravityTest.test_acp_cancel_resolves_pending_permission_and_marks_tool_interrupted` — `FileNotFoundError: …/agy-permission-decisions.jsonl`. Test gọi `self.rows("agy-permission-decisions.jsonl")` (đọc file do **fake agy** ghi bất đồng bộ) ngay sau `POST /interrupt`, không chờ file xuất hiện.
2. `test_antigravity.AntigravityTest.test_acp_errors_exit_and_reasoning_are_normalized` — `AssertionError: Condition did not become true` từ `wait_for` (timeout cố định 5s trong `bridge/tests/test_bridge.py`).
3. `test_cleanup.CleanupTest.test_disk_pagination_10k_keeps_metadata_bounded` — `assertLess(max(timings[1:]), 1)` thất bại ở 1,31s (chạy riêng ~0,05s).

Nguyên nhân chung: test dựa vào thời điểm tiến trình con/đồng hồ treo tường thay vì điều kiện. Đây là lỗi **test**, không phải lỗi sản phẩm — trừ khi điều tra cho thấy ngược lại (xem yêu cầu 5).

## Phạm vi
Chỉ `bridge/tests/**` (kể cả fake CLI trong `bridge/tests/`). **Không sửa `bridge/rc_bridge.py`** và không giảm độ phủ/ý nghĩa của test.

## Yêu cầu
1. **Đọc file do tiến trình con ghi → chờ điều kiện.** Thêm helper dùng chung (vd `wait_rows(name, predicate, timeout)` / `wait_file`) trong `test_bridge.py` hoặc `helpers`, dựa trên `wait_for`. Thay mọi chỗ đọc ngay `self.rows(...)`, `(self.work / "agy-…").read_text()` và các file tương tự do fake `claude`/`agy`/`opencode` ghi (antigravity ~17 chỗ `self.rows(`; rà cả `test_bridge.py`, `test_headless.py`, `test_auto_archive.py`, `test_session_completion.py`, `test_official_state.py`, `test_cleanup.py`) bằng chờ đến khi file tồn tại **và** có đúng số dòng/giá trị mong đợi. Không dùng `time.sleep` cố định.
2. **`wait_for`:** nâng timeout mặc định lên 20s (vẫn thoát ngay khi điều kiện đúng, nên test xanh không chậm hơn). Thông báo lỗi nêu tên điều kiện (nhận `description=` tuỳ chọn) để lần sau đỏ thì biết chờ gì.
3. **Ngưỡng thời gian cứng:** rà mọi `assertLess(…timing…, N)` và tương tự (`grep -n "assertLess\|time.monotonic" bridge/tests/*.py`). Giữ **ý nghĩa** (metadata bị chặn, lần ấm nhanh hơn lần lạnh) bằng khẳng định cấu trúc không phụ thuộc đồng hồ khi có thể (đếm số file mở/số dòng đọc/số truy vấn, `warm < cold`, số hàng `claude_metadata` ≤ giới hạn), và đặt trần thời gian rộng (≥ 5× giá trị đo thường, ví dụ ≥ 5s cho cái đang 1s) chỉ như lưới an toàn chống treo. Vẫn in số đo như hiện tại để theo dõi.
4. **Rà toàn bộ** các mẫu "thao tác bất đồng bộ rồi đọc kết quả ngay" khác trong `bridge/tests/` (SSE/`frames(channel)` sau `idle`, file cờ như `agy-cancelled`, log của fake CLI). Liệt kê trong báo cáo những chỗ đã sửa và những chỗ xem xét rồi giữ nguyên kèm lý do.
5. Nếu khi sửa phát hiện đây thực sự là điều kiện đua trong **sản phẩm** (ví dụ `POST /interrupt` trả 200 trước khi quyết định "cancelled" được gửi tới agy theo hợp đồng) thì **không sửa sản phẩm trong task này**: ghi rõ bằng chứng trong báo cáo để Claude mở task riêng; test vẫn phải chờ điều kiện đúng.

## Kiểm thử và tiêu chí nghiệm thu
- Chạy lại ba test nêu trên và toàn bộ `bridge/tests` **20 lần liên tiếp mỗi test đã sửa** dưới tải nhân tạo (ví dụ chạy song song 3 bản `python3 -m unittest discover bridge/tests` hoặc `yes >/dev/null` × số lõi CPU) — **0 lần đỏ**. Ghi lệnh tải và kết quả vào báo cáo; nhớ dọn tiến trình tải sau khi xong (kiểm tra không sót).
- `scripts/verify.sh` xanh; thời gian chạy bộ test bridge không tăng đáng kể khi máy rảnh.
- Không đổi hành vi test khi máy rảnh (cùng khẳng định nội dung).
