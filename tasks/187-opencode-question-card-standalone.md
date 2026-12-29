---
id: "187"
title: Thẻ câu hỏi OpenCode trả lời được cho phiên `opencode run --standalone`; bridge bỏ qua dòng hỏng của /session-links/tree
phase: 5
depends: ["186"]
---

## Mục tiêu
Thẻ câu hỏi (công cụ `question`) của leader chạy `opencode run --standalone` (spamkt) bấm chọn trả lời được, không bao giờ khoá vì phiên bận. Đồng thời `POST /session-links/tree` không từ chối cả gói vì một dòng hỏng.

## Đã đo (opencode 2.5.1, Mac)
- `--standalone` = tiến trình con `opencode serve --stdio --port 0` với `OPENCODE_PASSWORD` ngẫu nhiên (env của tiến trình con), URL báo qua stdout cho tiến trình cha, log bị nuốt trừ khi `OPENCODE_PRINT_LOGS=1`. Không có địa chỉ cố định; server chung (4096) không thấy form của nó.
- Client `opencode run` không tương tác tự huỷ form: chuỗi nhúng "This non-interactive run cannot ask the user questions, so the question was cancelled…". Bằng chứng DB: S32 gọi `question` 17:50:35, tool kế tiếp bắt đầu sau ~1 s, part kẹt `running` đến khi `error/aborted` 17:54:28.
- Kết luận: KHÔNG có kênh trả lời trực tiếp (kể cả khi bridge lấy được cổng/mật khẩu, form đã bị huỷ). Chọn hướng (b).

## Phạm vi
- `app/lib/core/opencode/` (file mới `orphan_question.dart`), `app/lib/features/chat/{chat_state,chat_controller,chat_screen,request_cards,session_automation}.dart`, test tương ứng.
- `bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`; VERSION 1.5.9 → "1.5.10".

## Yêu cầu chi tiết
1. App: dựng "thẻ mồ côi" `OrphanQuestionRequest` (id `orphan:<partId>`, extends `QuestionRequest`) từ part `tool` tên `question` của các message sau tin user cuối, khi status `pending/running` hoặc `error` có chữ abort/interrupt/cancel; bỏ nếu có thẻ thật cùng nội dung câu hỏi hoặc đã trả lời. `ChatState` giữ hàm đồng bộ (idempotent, giữ nguyên instance cũ để `_withAutomation` không đổi liên tục); `_applyRequests<QuestionRequest>` và `SessionAutomationState.explain` không được xoá/bọc thẻ này.
2. Thẻ hiện đủ lựa chọn và hai trạng thái: "đang chờ" (còn tiến trình/lượt chạy giữ câu hỏi: `state.busy` hoặc `liveKind=='headless'`) / "hết hạn, sẽ gửi vào phiên". Nút không bao giờ bị khoá vì phiên bận.
3. Trả lời: `ChatScreen` gửi tin (đi đường `_send`/hàng đợi bền sẵn có, tự xếp hàng khi bận) có trích câu hỏi gốc + đáp án (`orphanAnswerMessage`); thẻ ẩn ngay (tập `answeredOrphans` trong `ChatState`), bong bóng tin hiện "đã gửi". Nút "Bỏ qua" chỉ ẩn thẻ cục bộ. Không báo lỗi khi phiên bận. Không gọi `/question/...` cho id `orphan:`.
4. Bridge: `POST /session-links/tree` bỏ qua từng dòng không hợp lệ, ghi log `sessions.tree_row_skipped` (có lý do, không ghi nội dung) thay vì trả 400 `invalid_relationship`; chỉ trả 400 khi body không phải JSON/không có danh sách. Tái hiện bằng payload dạng thật lấy từ code app; thêm test (dòng hỏng + dòng tốt → dòng tốt được ghi).
5. Tăng `VERSION` bridge lên "1.5.10"; kiểm tra so sánh phiên bản của app là số (1.5.9 < 1.5.10), thêm test nếu chưa có.

## Tiêu chí nghiệm thu
- Test unit cho `orphanQuestionsFrom/syncOrphanQuestions` (running, aborted, đã có tin user sau, trùng thẻ thật, instance ổn định), widget test thẻ (đang chờ/hết hạn, bấm chọn gửi tin có trích câu hỏi khi phiên busy, không khoá).
- Bridge: `cd bridge/tests && env -u CLAUDE_CODE_SESSION_ID -u RC_OPENER python3 -m unittest <module>` xanh cho module liên quan; test dòng hỏng.
- `dart format`, `flutter analyze` sạch trên file đổi. Không commit `app/pubspec.lock`.

## Ngoài phạm vi
Sửa spamkt/runner; lấy mật khẩu server chung; đọc nội dung hội thoại.
