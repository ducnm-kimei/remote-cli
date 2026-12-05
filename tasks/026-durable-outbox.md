---
id: "026"
title: Hàng đợi gửi bền vững — tin đang gửi không mất khi rời màn chat, ngắt kết nối hay tắt app
phase: 5
depends: ["023"]
---
## Bối cảnh (test máy thật 2026-12-05)
"tin nhắn đã chat nhưng trong trạng thái đang gửi, người dùng bấm back ra ngoài thì mất luôn tin đang gửi."

Nguyên nhân Claude đã xác định (`app/lib/features/chat/chat_controller.dart`):
- `chatControllerProvider` là `NotifierProvider.autoDispose.family` → rời màn chat là controller bị huỷ.
- `send()` tạo message lạc quan (`delivery: sending`) **chỉ trong state của controller**, và **xoá draft ngay** (`draft('')`) trước khi gửi.
- Trước khi HTTP đi còn các bước await (`handoffController.beforeSend`, `progressPromptProvider`); sau dispose các bước này lỗi/`_current(generation)` sai → `return false` → **request không bao giờ được gửi**, message lạc quan biến mất cùng state, nội dung người dùng gõ mất hẳn.
- Tương tự khi mất kết nối lúc đang gửi (`state.connected == false` → return false).

## Yêu cầu
1. **Outbox sống lâu theo server** (không autoDispose; vd `core/outbox/` hoặc `features/chat/outbox_controller.dart`): mỗi mục = `{serverId, sessionId, messageId, text, model, agent, createdAt, state: queued|sending|accepted|failed|uncertain, attempts, lastError}`. Việc gửi (handoff check, system prompt, `promptAsync`) chạy trong outbox, **không phụ thuộc màn chat còn mở**.
2. **Lưu bền**: outbox ghi xuống storage cục bộ (shared_preferences hoặc file trong app support dir — như các store hiện có) ngay khi người dùng bấm gửi, trước mọi await. Mở lại app → mục chưa `accepted`/`confirmed` hiện lại.
3. **Gửi lại an toàn**: luôn dùng cùng `messageId` (v1 `messageID` của prompt_async, v2 `id` idempotent) nên gửi lại không tạo tin trùng. Khi kết nối server trở lại `ready`: tự gửi mục `queued`; mục `uncertain` → kiểm tra lịch sử (message id đã có trên server chưa) rồi mới gửi lại; mục `failed` do lỗi HTTP 4xx/model → không tự gửi, chờ người dùng.
4. **Xoá khỏi outbox** khi SSE/lịch sử xác nhận message đó (confirmed); mục `accepted` quá 10 phút không thấy xác nhận → chuyển `uncertain`.
5. **Hiển thị**: `ChatController` gộp các mục outbox của session vào danh sách message (giữ trạng thái "Đang gửi…/Chưa rõ đã gửi chưa/Gửi lại" như hiện có), không trùng khi tin thật về. Danh sách lane/session hiện chấm/nhãn nhỏ "Đang gửi" hoặc "Gửi lỗi" cho session có mục outbox chưa xong.
6. **Không mất chữ**: mục `failed` có hành động "Sửa" → đưa text về ô nhập (draft) và xoá mục; "Xoá" → bỏ hẳn (có xác nhận).
7. Tin đầu tiên của sheet "Session mới" (tạo session rồi gửi) cũng đi qua outbox sau khi session được tạo.
8. Ghi log `rc.chat` cho chuyển trạng thái outbox (không ghi nội dung tin, chỉ id/độ dài).

## Phạm vi file
`app/lib/features/chat/**` (trừ `model_picker.dart` — task 025 đang sửa), `app/lib/features/lanes/lanes_controller.dart`, `app/lib/features/lanes/lanes_screen.dart`, `app/lib/core/storage/**`, thư mục outbox mới, test tương ứng. Không sửa `global_lanes_screen.dart` ngoài đúng chỗ gọi gửi tin đầu tiên (task 025 đang sửa sheet đó — giữ thay đổi tối thiểu).

## Kiểm thử
- Gửi rồi dispose `ChatController` ngay (trước khi `beforeSend`/`promptAsync` hoàn tất) → `promptAsync` vẫn được gọi đúng 1 lần với đúng `messageId`; mở lại chat thấy tin ở trạng thái đúng.
- Gửi khi đang mất kết nối → mục `queued`, không mất; kết nối `ready` → tự gửi 1 lần.
- Timeout (uncertain) → reconnect → lịch sử đã có message id → không gửi lại; chưa có → gửi lại cùng id.
- Lưu bền: tạo lại container provider (giả lập mở lại app) → outbox khôi phục.
- SSE xác nhận → mục bị xoá, không hiện trùng. "Sửa" đưa text về draft.
- Test cũ của chat (delivery, không trùng tin) vẫn xanh.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo mô tả luồng outbox và kết quả các test trên.
