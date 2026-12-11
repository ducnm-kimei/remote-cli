---
id: "157"
title: Tiến trình viết code của một phiên hiện thành thẻ (logo CLI + trạng thái + %) trong tin nhắn của phiên cha, không còn là phiên riêng
phase: 5
depends: ["147"]
---
## Mục tiêu
Phiên con chỉ để viết code (do phiên cha — ví dụ S15-03 — mở ra) không còn là một dòng phiên riêng trong danh sách/cây phiên. Nó hiện thành **thẻ tiến trình nằm trong khung tin nhắn của phiên cha**: logo CLI đang viết code (Claude / Codex), trạng thái, và % theo số bước đã xong / tổng. Chạm vào thẻ vẫn mở được phiên con để xem chi tiết.

## Đã thấy (11/12/2026, HP, dự án CRM `wcrm-cook2-S15-03`)
- S15-03 có 3 phiên Claude cùng tên, đều đã nằm dưới phiên leader (đúng ý người dùng, không đổi).
- Người dùng thấy tiến trình viết code là **một phiên riêng nằm trong cây của S15**. Muốn: không phải phiên riêng; chỉ là thẻ trong tin nhắn của S15-03 với logo CLI + trạng thái + %.
- Phiên con thường không có transcript riêng (`transcriptless`, id dạng `agent-*`) hoặc là phiên Claude/Codex chạy bởi script phase; nên % phải lấy từ dữ liệu do chính CLI báo, không đoán.

## Quyết định sản phẩm (người dùng chốt 11/12/2026)
- % = **số bước đã xong / tổng số bước** mà CLI viết code tự báo (todo/plan của CLI), không phải thời gian, không phải đoán.
- Chưa có danh sách bước (CLI chưa báo) → thẻ chỉ hiện logo + trạng thái, **không hiện %** (không hiện 0%).

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`, `app/lib/features/chat/`, `app/lib/features/lanes/`, `app/lib/ui/`, `app/assets/` (logo), `app/test/`.

## Yêu cầu chi tiết
1. **Nhận diện phiên "viết code" (worker).** Một phiên con là worker khi đủ tất cả: có quan hệ cha→con đã biết (ledger `edges`/`native_children`) do phiên cha mở ra (không phải người dùng tạo từ app: `origin` khác `app`, chưa được người dùng mở/ghim/đổi tên), backend là Claude hoặc Codex, và (không có transcript riêng, hoặc `provenance`/`oneshot`/headless/background). Không chắc → **không** coi là worker (phiên vẫn hiện như cũ; fail-open cho người dùng). Phiên người dùng tự tạo, ghim, hoặc đã được người dùng mở nhiều hơn một lần: không bao giờ bị ẩn.
2. **Ẩn khỏi danh sách và cây.** Worker không xuất hiện như dòng phiên trong danh sách/cây (kể cả dưới phiên cha) và không đếm vào số phiên. Phát `session.updated` để app gỡ dòng cũ ngay. Con của worker xét như thường (nếu worker ẩn thì con của nó gắn vào phiên hiển thị gần nhất phía trên).
3. **Thẻ trong tin nhắn của phiên cha.** Bridge đưa vào danh sách tin nhắn của phiên cha (`GET /sessions/:id/messages` và luồng sự kiện) một mục kiểu `workerTask` cho mỗi worker: `{id, backend ("claude"|"codex"), status, progress: {done, total} | null, title (ngắn, không nội dung chat), startedAt, updatedAt}`. Mục được cập nhật tại chỗ (cùng id), không sinh tin nhắn mới mỗi lần đổi. Thứ tự theo `startedAt`, chen đúng vị trí thời gian trong lịch sử của phiên cha.
4. **Trạng thái** (duy nhất một trong): `running`, `waiting` (chờ quyền/câu hỏi), `finished`, `failed`, `stopped`. Lấy từ trạng thái phiên con đã có trong bridge; không suy đoán thêm.
5. **% từ bước của CLI.**
   - Claude: danh sách todo mới nhất của phiên con (khối công cụ todo trong transcript/luồng, `status` ∈ pending/in_progress/completed).
   - Codex: kế hoạch (`update_plan`) mới nhất của phiên con (`pending/in_progress/completed`).
   - `progress = {done: số bước completed, total: tổng}`, chỉ khi `total ≥ 1`; chưa có danh sách → `null`. Danh sách bị thay thế thì lấy bản mới nhất; không cộng dồn.
   - Đọc từ dữ liệu bridge đã có (không quét nặng transcript; giữ giới hạn thời gian mỗi lần quét).
6. **App.** Trong khung tin nhắn của phiên cha, thẻ gồm: logo CLI (Claude/Codex, bộ icon có sẵn hoặc thêm vào `app/assets/`), tên ngắn, nhãn trạng thái, và thanh % + chữ `done/total` khi có `progress`; không có `progress` thì không vẽ thanh. Cập nhật realtime, giữ vị trí cuộn. Chạm thẻ → mở phiên con (nếu bridge còn giữ được lịch sử của nó); không mở được thì hiện thông báo ngắn, không lỗi.
7. **Truy cập vẫn đủ:** người dùng vẫn mở được worker qua thẻ; thao tác dừng/ngắt trên thẻ chỉ nếu đã có sẵn cơ chế dừng phiên con (không thêm tính năng mới).
8. Không log nội dung chat hay nội dung todo (chỉ đếm); không lộ đường dẫn đầy đủ.
9. App cũ (không biết kiểu `workerTask`) vẫn hiển thị được: mục mới bị bỏ qua, không lỗi.

## Tiêu chí nghiệm thu (kiểm tra được)
Mỗi test mới đỏ trước khi sửa, xanh sau khi sửa:
- Phiên cha S15-03 + 2 con transcriptless do nó mở (backend claude, một codex) → `/sessions` không có 2 con; `/sessions/<cha>/messages` có 2 mục `workerTask` đúng backend/trạng thái.
- Con có todo 3/8 hoàn thành → `progress = {3, 8}` (app hiện 37%); chưa có todo → `progress = null`, app không vẽ thanh.
- Danh sách todo được thay → % theo bản mới nhất. Todo chuyển sang xong hết → `finished` và 100% khi `done == total`.
- Phiên con do người dùng tạo từ app, hoặc đã ghim, hoặc người dùng đã mở nhiều lần → vẫn hiện như phiên.
- Không chắc (thiếu quan hệ cha→con hoặc thiếu bằng chứng) → phiên vẫn hiện, không ẩn.
- Con của worker bị ẩn gắn vào phiên hiển thị gần nhất; số phiên đếm đúng.
- Cập nhật tại chỗ: đổi trạng thái/% không tạo thêm mục; app giữ vị trí cuộn (test widget).
- Chạm thẻ mở phiên con; không mở được → thông báo, không crash (test widget).
- Log không có nội dung todo/chat.
- Các test hiện có vẫn đạt; chỉ sửa test trái với luật mới (ví dụ test mong đợi phiên con hiện như dòng riêng) và liệt kê trong báo cáo.
- Kiểm trên fixture thật từ HP: S15-03 (be776023 / fe5a4338 / 0b283d10 và các con) — không còn dòng worker riêng trong danh sách.

## Ngoài phạm vi
Thay đổi cách phase/script mở phiên, tạo nguồn % mới ngoài todo/plan của CLI, task 154 (gộp dòng của cùng chuỗi resume), task 155 và 156.
