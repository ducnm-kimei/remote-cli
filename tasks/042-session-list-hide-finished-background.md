---
id: "042"
title: Danh sách session của Claude/Antigravity đang liệt kê cả phiên nền đã xong hoặc đã dừng — chỉ hiện phiên đáng quan tâm
phase: 6
depends: ["031", "037"]
---
## Bối cảnh (người dùng 2026-12-06)
"ở các cli khác đang liệt kê toàn bộ những phiên nền xong hoặc đã dừng, kiểm tra lại."

Đã kiểm tra:
- `ClaudeFiles.sessions()` (`bridge/rc_bridge.py` ~445) trả **mọi** `*/*.jsonl` trên đĩa; `Bridge.sessions()` đặt `status:"idle"` cho tất cả và chỉ ghi đè `busy` khi bridge đang giữ runtime. Không có khái niệm "đã xong/đã dừng/phiên nền". `AgySessions.sessions()` cũng trả toàn bộ.
- Trên Mac của người dùng (~63 transcript, 20 thư mục project) transcript đến từ nhiều nguồn: dòng JSONL có `entrypoint` = `cli` (terminal), `claude-desktop` (app Claude Desktop, gồm các thư mục scratch), `sdk-cli` (chạy headless/`claude -p`/Agent SDK — chính là loại "phiên nền", kể cả do bridge hoặc script điều phối tạo).
- App: `global_lanes_screen.dart` (~187) chỉ tách "Lưu trữ" theo `lane.archivedAt`/cờ lưu trữ cục bộ. opencode có `time.archived` phía server nên phiên đã xong được lưu trữ; Claude/Antigravity thì không có gì tương đương nên **tất cả** nằm trong danh sách chính, lẫn với phiên đang chạy/cần bạn trả lời.
- 037 làm quy mô (phân trang, cache) và trạng thái `active` (mtime < 2 phút / có process); **không** phân loại đã xong/đã dừng/phiên nền — task này làm phần đó, dựa trên 037.

## Yêu cầu
0. **Cảnh báo đã kiểm chứng trên Mac này (63 transcript): `entrypoint` KHÔNG đủ để gọi là "phiên nền".** Phân bố: `cli` 45, `claude-desktop` 10, `sdk-cli` 7, không có 1. Phiên **do chính app tạo qua bridge** (có trong bảng `sessions` của bridge) cũng mang `entrypoint=sdk-cli`, vì bridge chạy `claude -p --input-format stream-json`. Nếu phân loại chỉ theo `entrypoint`, phiên người dùng tạo từ app sẽ bị coi là "chạy nền" và bị gom ẩn — sai. Quy tắc bắt buộc: phiên có trong bảng `sessions`/`prompts` của bridge (app đã tạo hoặc đã gửi tin) **luôn** là `origin=app`, không bao giờ `background`; chỉ transcript `sdk-cli` **không** do app tạo và **không** có tương tác từ app mới là ứng viên `background`. Trong báo cáo nêu 6 phiên `sdk-cli` còn lại thực chất là gì (chỉ metadata: thư mục, thời điểm; không nêu nội dung).
1. **Phân loại ở bridge** (rẻ, từ metadata đã đọc, không đọc thêm cả file): mỗi session trả thêm `origin` (`app` | `terminal` | `desktop` | `background`; suy từ bảng `sessions` của bridge rồi `entrypoint`: `cli`→terminal, `claude-desktop`→desktop, `sdk-cli` không do app→background, thiếu/khác→terminal; Antigravity: theo nguồn nếu xác định được, không thì `terminal`) và `state`:
   - `running`: bridge đang `busy` hoặc 037 báo `active`;
   - `waiting`: đang chờ quyền/câu hỏi của người dùng;
   - `stopped`: lượt cuối bị ngắt/lỗi (dòng cuối là `tool_use` không có kết quả, `isApiErrorMessage`, interrupt, hoặc bridge `error`);
   - `finished`: lượt cuối là câu trả lời assistant hoàn chỉnh (không lỗi);
   - `idle`: còn lại/không xác định (không đoán bừa).
   Giữ tương thích: trường mới tuỳ chọn, client cũ bỏ qua.
2. **Danh sách Chat mặc định chỉ hiện phiên đáng quan tâm**: `running`, `waiting`, phiên người dùng mở/gửi tin gần đây, và phiên `origin=terminal|desktop` còn mới. Phiên `background` đã `finished`/`stopped` và phiên cũ (mặc định quá 7 ngày không hoạt động) **gom vào nhóm thu gọn** "Đã xong · N" (mở ra xem được, tìm kiếm vẫn tìm thấy chúng, mở được như bình thường). Phiên `background` đang `running`/`waiting` vẫn hiện ở danh sách chính. opencode giữ hành vi hiện tại (đã có lưu trữ riêng) — không đổi.
3. **Hiển thị**: nhãn nhỏ cho `background`/`stopped` ("Chạy nền", "Đã dừng") trên dòng session; bộ lọc hiện có (Mọi CLI/CLI cụ thể) áp dụng cho cả nhóm "Đã xong". Đếm ở đầu màn ("N đang chạy · M chờ bạn") không đếm phiên đã xong.
4. **Hành động**: người dùng có thể ghim một phiên đã xong để đưa lại danh sách chính, hoặc "Lưu trữ" theo cờ cục bộ hiện có; không xoá file transcript trên server. Không tự xoá/ẩn vĩnh viễn gì.
5. Không phá 037: phân trang "Tải thêm", một request danh sách mỗi backend mỗi lần refresh, cache bền; việc phân loại không làm chậm quá ngưỡng đã đo ở 037 (ghi lại số đo 10.000 transcript trước/sau).
6. Không log nội dung hội thoại; chỉ dùng metadata.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/core/bridge/**`, `app/lib/core/agents/**` (chuyển `origin`/`state` vào model), `app/lib/features/lanes/**`, test tương ứng, `docs/multi-cli/DESIGN.md` (ghi quy tắc phân loại). Làm sau 037 (đã merge); tránh đụng composer/ảnh (038) và phần quyền (019, 040).

## Kiểm thử
- Python: transcript giả với `entrypoint` `cli`/`claude-desktop`/`sdk-cli` → `origin` đúng; lượt cuối hoàn chỉnh → `finished`; `tool_use` mồ côi/`isApiErrorMessage` → `stopped`; bridge `busy` → `running`; không xác định → `idle`; trường thiếu không làm lỗi. 10.000 transcript: thời gian `/sessions` không vượt ngưỡng 037.
- Dart: danh sách mặc định ẩn phiên nền đã xong/đã dừng và phiên cũ vào nhóm "Đã xong · N"; phiên nền đang chạy vẫn ở danh sách chính; tìm kiếm tìm được phiên trong nhóm; ghim đưa ra ngoài; opencode không đổi; đếm đầu màn đúng; server cũ không có trường mới → hành vi như cũ.
- Thật (Mac này, chỉ đọc): chạy phân loại trên `~/.claude/projects` và liệt kê số phiên mỗi `origin`/`state` trong báo cáo (không nêu nội dung).

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo nêu số phiên theo `origin`/`state` trên máy thật và số đo hiệu năng.

## Ngoài phạm vi
- Xoá/dọn transcript trên server; tự động lưu trữ phía server.
- Thay đổi cách opencode phân loại phiên.
