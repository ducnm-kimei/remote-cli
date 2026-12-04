---
id: "005"
title: Màn hình chat — lịch sử, gửi prompt, stream, tool, duyệt quyền, câu hỏi, dừng
phase: 3
depends: ["004"]
---
## Mục tiêu
Chạm một lane → màn hình chat đầy đủ: xem lịch sử, gửi tin nhắn, thấy câu trả lời chạy dần realtime, xem tool call, **duyệt quyền**, **trả lời câu hỏi** của agent, dừng agent, chọn model/agent. Sau task này dùng app thay được terminal cho một tác vụ code thật. (PLAN.md mục 4.3, giai đoạn 3.)

## Phạm vi
- `app/` (toàn bộ).
- Dependency được phép thêm: `flutter_markdown` (hoặc gói kế nhiệm chính thức nếu `flutter_markdown` đã ngừng hỗ trợ — ghi rõ trong báo cáo). Không thêm gì khác.

## Tham chiếu API (opencode 1.19.6 — xác minh lại bằng `GET /doc` trên máy này trước khi code)
- Lịch sử: `GET /session/{id}/message` → mảng `{info: Message, parts: Part[]}`. `Message` = `UserMessage | AssistantMessage` (`role`, `time.created`, `time.completed?`, `error?`, `modelID`, `providerID`, `agent`, `tokens`, `cost`).
- `Part.type`: `text`, `reasoning`, `tool`, `file`, `step-start`, `step-finish`, `patch`, `agent`, `subtask`, `retry`, `compaction`, `snapshot`. `ToolPart`: `tool`, `callID`, `state.status` = `pending|running|completed|error`, `state.input`, `state.output`, `state.title`, `state.metadata`.
- Gửi: `POST /session/{id}/prompt_async` body `{parts: [{type:"text", text}], model?: {providerID, modelID}, agent?}` (trả về ngay; nội dung về qua SSE).
- Dừng: `POST /session/{id}/abort`.
- Quyền: `PermissionRequest {id, sessionID, permission, patterns[], metadata, always[], tool?}`; trả lời `POST /permission/{requestID}/reply` body `{reply: "once"|"always"|"reject", message?}`.
- Câu hỏi: `QuestionRequest {id, sessionID, questions[], tool?}`; trả lời `POST /question/{requestID}/reply` body `{answers: [[label,...], ...]}` (mỗi câu một mảng nhãn đã chọn); từ chối `POST /question/{requestID}/reject`.
- Model/agent: `GET /config/providers` hoặc `GET /provider` (model khả dụng), `GET /agent` (agent; chỉ hiện agent mode `primary`/`all`, ẩn `subagent`).
- SSE: `message.updated` (info), `message.part.updated` (part đầy đủ), `message.part.delta` (`{sessionID, messageID, partID, field, delta}` — nối `delta` vào field, thường là `text`), `message.removed`, `message.part.removed`, `permission.asked|replied`, `question.asked|replied|rejected`, `session.status`, `session.error`, `todo.updated`.
- Dùng chung kết nối SSE của task 004 (một kết nối/server), lọc theo `sessionID`.

## Yêu cầu chi tiết

### 1. State
- `ChatController` (Riverpod, theo serverId + sessionId): tải lịch sử (giới hạn 100 tin gần nhất), áp sự kiện SSE bằng **reducer thuần** (`ChatState apply(ChatState, OpencodeEvent)`), gộp delta theo `partID`. Sau khi SSE reconnect → tải lại lịch sử của lane đang mở.
- Gửi tin: hiển thị ngay tin "đang gửi" (optimistic), lỗi → cho gửi lại.

### 2. UI chat
- AppBar: tiêu đề lane, trạng thái (⏳ / ✅ / ❌), menu chọn **model** và **agent** cho lượt gửi tiếp theo (mặc định: theo tin assistant gần nhất hoặc config).
- Tin user: bong bóng phải. Tin assistant: toàn chiều rộng, markdown + code block (font monospace, cuộn ngang, nút copy).
- `reasoning`: thu gọn mặc định ("Đang suy nghĩ…" khi đang chạy).
- `tool`: thẻ một dòng `icon + tool + title/đường dẫn` với trạng thái (spinner/✓/✗); chạm để mở rộng xem input/output (giới hạn hiển thị ~200 dòng, có "xem thêm"). Tool `edit`/`write`/`patch`: hiện diff nếu có trong metadata (dòng +/- tô màu).
- `step-finish`: ẩn; tổng token/cost của tin assistant hiển thị nhỏ dưới tin.
- Lỗi của assistant (`error`): khung đỏ với thông điệp.
- **Quyền & câu hỏi = lựa chọn, chạm là trả lời luôn** (yêu cầu của người dùng). Thẻ ghim ngay trên ô nhập, nổi bật (viền màu cảnh báo), luôn nhìn thấy:
  - **Thẻ quyền**: dòng mô tả ngắn (`permission` + `patterns`; lệnh bash nếu có trong metadata, font mono, tối đa 3 dòng, chạm để xem đủ) + **3 nút lựa chọn to, cùng hàng**: `Từ chối` / `Cho phép lần này` / `Luôn cho phép`. **Một chạm = gửi ngay** `POST /permission/{id}/reply`, không có bước xác nhận thứ hai. Trong lúc gửi: nút đã chọn hiện spinner, các nút khác disable; lỗi → snackbar + cho chọn lại. Thẻ biến mất khi nhận `permission.replied`.
  - **Thẻ câu hỏi** (`QuestionInfo {question, header, options[{label, description}], multiple?, custom?}`):
    - Mỗi option là một nút/chip lớn hiện `label` (dòng 1) và `description` (dòng 2, chữ nhỏ).
    - **Câu hỏi chọn một (`multiple` false) và request chỉ có 1 câu → chạm option = gửi ngay** `{answers: [[label]]}`.
    - `multiple` true hoặc request có nhiều câu → chạm để chọn/bỏ chọn, nút **Gửi** chỉ bật khi mỗi câu đã có ít nhất một lựa chọn.
    - `custom` true → thêm lựa chọn cuối "Khác…" mở ô nhập ngắn; gửi nội dung đó như một nhãn.
    - Nút phụ nhỏ "Bỏ qua" → `POST /question/{id}/reject`.
    - Thẻ biến mất khi nhận `question.replied` / `question.rejected`.
  - Nhiều yêu cầu cùng lúc: xếp chồng theo thứ tự đến, yêu cầu cũ nhất ở dưới cùng (gần ngón tay nhất).
  - Khi có thẻ chờ, ô nhập vẫn dùng được (người dùng có thể nhắn thêm).
- Ô nhập: nhiều dòng, nút Gửi; khi lane busy → nút chuyển thành ⏹ **Dừng** (abort). Giữ bản nháp theo lane khi rời màn hình.
- Tự cuộn xuống cuối khi có nội dung mới **chỉ khi** người dùng đang ở cuối; ngược lại hiện nút "↓ Tin mới".
- iPad 2 cột (task 004): chat hiện ở cột phải.

### 3. Test
- Unit: reducer với chuỗi sự kiện thật (user msg → assistant msg → part text + nhiều delta → tool pending→running→completed → step-finish → permission.asked → replied → idle); gộp delta đúng thứ tự; model fromJson chịu field lạ; mapping body cho permission/question reply.
- Widget: render text/markdown, thẻ tool mở rộng; **một chạm** vào nút quyền gọi đúng API với đúng `reply`; câu hỏi chọn một gửi ngay khi chạm; câu hỏi nhiều lựa chọn chỉ gửi khi bấm Gửi; "Khác…" gửi nhãn tự nhập; nút Gửi ↔ Dừng theo trạng thái; nút "Tin mới".
- **Smoke thật** `tool/chat_smoke.dart`: SSH → tunnel → tạo session `smoke-chat-<ts>` → gửi prompt `Chỉ trả lời đúng một từ: pong` → chờ (≤ 90s) qua SSE đến khi session idle → in nội dung text cuối của assistant (phải chứa `pong`) → xoá session. (Model mặc định của server là `xingchi/gpt-6.1-sol`.)

## Môi trường test
Như task 003/004 (`RC_SSH_*`, key `~/.ssh/remote_cli_test_ed25519`, opencode ở 4096 — không dừng nó; chỉ xoá session do smoke tạo).

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `chat_smoke.dart` in câu trả lời chứa `pong` (ghi output vào báo cáo).
3. `flutter build ios --simulator --debug` thành công.

## Ngoài phạm vi
- Thông báo, chạy nền, deep link (task sau).
- Gửi ảnh/file, lệnh slash, revert/fork.
