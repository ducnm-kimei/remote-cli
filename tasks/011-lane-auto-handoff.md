---
id: "011"
title: Lane tự tóm tắt context rồi chuyển sang lane mới khi sắp/đã chạm giới hạn lượt của provider
phase: 5
depends: ["007", "010"]
---
## Mục tiêu
Một số provider (vd. relay xingchi) giới hạn mỗi cuộc hội thoại ~100 lượt gọi model; vượt quá thì trả lỗi 400 `This conversation has reached 100 model turns…`. App phải **tự động**: tóm tắt lane hiện tại thành bản bàn giao, mở lane mới tiếp tục công việc, và gửi lại tin nhắn đang dở — người dùng không phải làm gì. (Quyết định của người dùng, 2026-12-04.)

## Tham chiếu: cơ chế đã chạy thật trong workflow
Xem `scripts/oc-handoff.py` (đã kiểm chứng trên session 101 lượt: 3,4 MB export → 20 KB nhật ký rút gọn → bàn giao 6 KB, ~90s). Port đúng logic này sang Dart:
1. Lấy tin nhắn của lane (`GET /session/{id}/message`).
2. Rút gọn: giữ text user (≤ 4000 ký tự/tin), text assistant (≤ 1200), mỗi tool call một dòng `[tool <tên> <status>] <filePath|command|pattern|description>` (+ lỗi ≤ 300 ký tự); nếu > 60 000 ký tự → giữ 15 000 đầu + phần cuối.
3. Tạo session tạm (title `handoff (tạm)`), gửi **đồng bộ** `POST /session/{tmp}/message` với `system` = hướng dẫn viết bàn giao, `tools` = mọi id từ `GET /experimental/tool/ids` đặt `false`, `model` = model của lane, nội dung = prompt bàn giao 7 mục (Mục tiêu · Đã hoàn thành · Quyết định · File đã tạo/sửa · Vấn đề đang gặp · Việc còn lại · Lệnh kiểm tra) + nhật ký rút gọn. **Xoá session tạm** trong mọi trường hợp. (Không dùng agent ẩn `summary`/`compaction` — đã thử: `summary` bỏ qua định dạng, `compaction` lỗi khi gọi trực tiếp.)
4. Lỗi khi tóm tắt → dùng phần cuối nhật ký rút gọn (≤ 20 000 ký tự) làm bàn giao.

## Phạm vi
- `app/` (toàn bộ). Không thêm dependency.

## Yêu cầu chi tiết

### 1. Khi nào chuyển lane
- **Phản ứng**: nhận `session.error` (hoặc lỗi trong `AssistantMessage.error`) có thông điệp khớp regex không phân biệt hoa thường `(\d+)\s*model turns|达到上限|turn limit|too many turns` → chuyển lane ngay.
- **Chủ động**: đếm số lượt model của lane = số part `step-finish` trong lịch sử (+ cập nhật qua SSE). Khi lane **idle** và số lượt ≥ ngưỡng (mặc định 90; chỉnh trong Cài đặt, 0 = tắt), lúc người dùng gửi tin tiếp theo → chuyển lane trước rồi gửi tin vào lane mới.
- Không áp dụng cho session con (`parentID`).

### 2. Chuyển lane
- Tạo lane mới cùng `directory`, tiêu đề `<tiêu đề cũ> (tiếp N)` (N tăng dần nếu đã có).
- Tin đầu tiên của lane mới (gửi bằng `prompt_async`, cùng model/agent của lane cũ):
  `Bạn đang tiếp tục công việc từ lane trước (<id cũ>) đã bị cắt do giới hạn lượt của provider. Không làm lại từ đầu.` + `### Bản bàn giao` + bàn giao + (nếu có) `### Yêu cầu đang dở` + tin nhắn người dùng chưa được xử lý.
- Lane cũ: thêm một tin `noReply: true` (`POST /session/{old}/prompt_async` body `{noReply: true, parts:[{type:"text", text:"➡️ Đã chuyển sang lane mới: <tiêu đề mới> (<id mới>)"}]}`) — xác minh `noReply` hoạt động trên opencode 1.19.6 (không gọi model, không tốn lượt); nếu không, chỉ lưu liên kết phía app.
- Lưu liên kết `oldId → newId` (secure store `lane_links.v1`) để: lane cũ hiện banner "Lane này đã chuyển sang ›" (chạm để mở lane mới); lane mới hiện "← Tiếp nối từ <tiêu đề cũ>".
- Nếu người dùng đang mở lane cũ → tự chuyển màn hình sang lane mới, kèm snackbar "Đã tóm tắt và chuyển sang lane mới".
- Trong UI chat của lane mới: tin bàn giao đầu tiên hiển thị **thu gọn** dạng thẻ "📋 Ngữ cảnh từ lane trước" (chạm để xem đầy đủ), không hiện như tin nhắn thường.
- Thông báo (task 006): khi chuyển lane lúc app ở nền → một thông báo "🔁 <tiêu đề>: đã tóm tắt và tiếp tục ở lane mới" (mở lane mới); intent `idle`/`permission`… của lane mới hoạt động bình thường.
- Chống lặp: mỗi lane chỉ chuyển một lần (khoá theo id); đang chuyển → hiện tiến trình "Đang tóm tắt context…" trên lane, chặn gửi trùng.

### 3. Danh sách lane
- Lane đã được chuyển đi: hiển thị mờ + nhãn "Đã chuyển ›", xếp xuống dưới; có thể ẩn bằng tuỳ chọn "Ẩn lane đã chuyển" (mặc định bật).

### 4. Test
- Unit: rút gọn nhật ký (giới hạn ký tự, cắt đầu/cuối, tool lỗi), nhận diện lỗi giới hạn (tiếng Anh/Trung, không nhận nhầm lỗi khác), đếm lượt, quyết định chủ động/phản ứng, chống lặp, tiêu đề `(tiếp N)`.
- Widget: banner lane cũ/lane mới, thẻ "Ngữ cảnh từ lane trước" thu gọn, tiến trình đang tóm tắt.
- **Smoke thật** `tool/handoff_smoke.dart`: tạo lane `smoke-handoff-<ts>` → gửi 3 lượt hội thoại ngắn (vd. đặt tên biến, chọn ngôn ngữ, viết 1 hàm nhỏ — **không** cho model sửa file) → gọi chuyển lane thủ công (ngưỡng = 1) → in bản bàn giao (phải có đủ 7 mục) → lane mới nhận tin bàn giao và trả lời được câu hỏi kiểm tra "Hàm vừa viết tên gì?" đúng → kiểm tra session tạm đã bị xoá → xoá cả hai lane smoke.

## Môi trường test
Như các task trước (`RC_SSH_*`, key test, opencode 4096 — không dừng). Không động vào session khác.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `handoff_smoke.dart` OK (ghi output, kèm bản bàn giao).
3. `flutter build ios --simulator --debug` thành công.

## Ngoài phạm vi
- Thay đổi cơ chế compaction tự động của opencode (khi tràn context window) — opencode đã tự xử lý.
