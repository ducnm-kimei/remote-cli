---
id: "011"
title: Lane tự tóm tắt context rồi chuyển sang lane mới — theo ngưỡng context/chi phí và giới hạn riêng của từng provider
phase: 5
depends: ["007", "010"]
---
## Mục tiêu
Mỗi lượt gọi model gửi lại **toàn bộ context** của lane, nên lane càng dài càng tốn token (đo thật: lượt cuối của một session dài gửi ~224K token/lượt). Ngoài ra vài provider (vd. relay xingchi) còn giới hạn ~100 lượt/hội thoại. App phải **tự đánh giá theo từng model/provider** khi nào nên tóm tắt, rồi **tự động** tóm tắt lane thành bản bàn giao, mở lane mới (context ~15–20K) và tiếp tục — để tiết kiệm chi phí và không bị cắt ngang. Người dùng không phải làm gì. (Quyết định của người dùng, 2026-12-04.)

## Tham chiếu: cơ chế đã chạy thật trong workflow
Xem `scripts/oc-handoff.py` (đã kiểm chứng trên session 101 lượt: 3,4 MB export → 20 KB nhật ký rút gọn → bàn giao 6 KB, ~90s). Port đúng logic này sang Dart:
1. Lấy tin nhắn của lane (`GET /session/{id}/message`).
2. Rút gọn: giữ text user (≤ 4000 ký tự/tin), text assistant (≤ 1200), mỗi tool call một dòng `[tool <tên> <status>] <filePath|command|pattern|description>` (+ lỗi ≤ 300 ký tự); nếu > 60 000 ký tự → giữ 15 000 đầu + phần cuối.
3. Tạo session tạm (title `handoff (tạm)`), gửi **đồng bộ** `POST /session/{tmp}/message` với `system` = hướng dẫn viết bàn giao, `tools` = mọi id từ `GET /experimental/tool/ids` đặt `false`, `model` = model của lane, nội dung = prompt bàn giao 7 mục (Mục tiêu · Đã hoàn thành · Quyết định · File đã tạo/sửa · Vấn đề đang gặp · Việc còn lại · Lệnh kiểm tra) + nhật ký rút gọn. **Xoá session tạm** trong mọi trường hợp. (Không dùng agent ẩn `summary`/`compaction` — đã thử: `summary` bỏ qua định dạng, `compaction` lỗi khi gọi trực tiếp.)
4. Lỗi khi tóm tắt → dùng phần cuối nhật ký rút gọn (≤ 20 000 ký tự) làm bàn giao.
5. **Model dùng để tóm tắt = model của chính lane** (hoặc `small_model` trong cấu hình opencode nếu có, để rẻ hơn) — **không bao giờ** tự chuyển sang model miễn phí: lúc này người dùng đã cấu hình provider riêng. Lưu ý kỹ thuật: nếu lane đang dùng model miễn phí của Zen thì Zen từ chối request có bộ tool bị cắt (`free_tier_limit`), nên tạo session tạm bằng `TemporaryPromptRunner` của task 010 (quyền `ask` + tự `reject`) thay cho map `tools` — cách này chạy được với mọi provider.

## Phạm vi
- `app/` (toàn bộ). Không thêm dependency.

## Yêu cầu chi tiết

### 1. Khi nào chuyển lane — `HandoffPolicy` (logic thuần, unit test kỹ)
Đầu vào sau mỗi lượt assistant hoàn tất (và trước khi gửi tin mới): `tokens` của `AssistantMessage` cuối (`input`, `cache.read`, `cache.write`, `output`), số lượt model của lane (= số part `step-finish`), thông tin model từ `GET /provider` (`limit.context`, `cost`, `cost.tiers[].tier.size`), cấu hình người dùng.

`contextTokens = input + cache.read + cache.write` của lượt gần nhất.

| Điều kiện | Mặc định | Ghi chú |
|---|---|---|
| **A. Tỉ lệ context** `contextTokens ≥ ratio × limit.context` | ratio 0.6 | Chỉ khi `limit.context > 0` |
| **B. Bậc giá** `contextTokens ≥ 0.9 × tier.size` | bật | Khi model có `cost.tiers` kiểu `context` (vd. 272K) — tránh rơi vào bậc giá gấp đôi |
| **C. Ngân sách context tuyệt đối** `contextTokens ≥ budget` | 150 000 | Dùng cho model không rõ `limit.context` (= 0, vd. provider custom) và làm trần chung để tiết kiệm; 0 = tắt |
| **D. Giới hạn lượt của provider** `turns ≥ maxTurns − 10` | không đặt | Chỉ khi biết `maxTurns`: (1) người dùng khai trong hồ sơ provider (task 008 — thêm trường `maxTurns` tuỳ chọn), hoặc (2) **tự học** từ lỗi lần đầu: thông điệp chứa số (`reached 100 model turns`) → lưu `maxTurns = 100` cho provider đó (secure store `provider_limits.v1`) |
| **E. Phản ứng khi lỗi** | luôn bật | `session.error`/`AssistantMessage.error` khớp regex giới hạn lượt (`(\d+)\s*model turns|达到上限|turn limit|too many turns`) hoặc tràn context (`context length|context window|maximum context|too many tokens|prompt is too long`) → chuyển lane ngay |

- A–D là **chủ động**: chỉ thực hiện khi lane **idle** — đánh dấu "cần tóm tắt", và chuyển ngay lúc người dùng gửi tin kế tiếp (tin đó đi vào lane mới). Không bao giờ ngắt agent đang chạy (giữa lượt, opencode tự compaction khi tràn context).
- Kết quả trả về kèm **lý do** (vd. "Context 182K ≥ 60% của 272K"), hiển thị trong snackbar và log.
- Model miễn phí (cost 0 và provider `opencode`): bỏ qua điều kiện C (không tốn tiền), vẫn áp dụng A, D, E.
- Không áp dụng cho session con (`parentID`).
- **Cài đặt** (màn hình Cài đặt task 006, mục "Tự tóm tắt lane"): bật/tắt (mặc định bật), ratio, budget, bậc giá, và bảng `maxTurns` đã biết theo provider (sửa/xoá được).
- **Đồng hồ context** trên thanh tiêu đề chat: `224K / 1M · 21%` (hoặc `224K / ngân sách 150K` khi không rõ limit), màu vàng khi ≥ 80% ngưỡng gần nhất, đỏ khi đã đánh dấu cần tóm tắt; chạm → giải thích + nút "Tóm tắt & chuyển lane ngay" (thủ công).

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

### 2b. Thông báo khi chuyển lane — không báo trùng / báo rác
- **Session tạm** (tóm tắt, trợ lý cấu hình provider của task 010, kiểm tra model): đăng ký id vào một `EphemeralSessionRegistry` dùng chung **ngay khi** `POST /session` trả về (trước khi SSE `session.created` kịp tới — nếu sự kiện tới trước, giữ chờ tối đa 2s theo tiêu đề tạm/prefix đã biết rồi mới quyết định). `NotificationPolicy` bỏ qua mọi sự kiện của session tạm; danh sách lane ẩn chúng.
- **Lane mới do tóm tắt tạo ra**: không phát 🆕 `created`; chỉ phát **một** thông báo kiểu mới `handoff` ("🔁 <tiêu đề cũ>: đã tóm tắt và tiếp tục ở lane mới", mở lane mới; bật/tắt được trong Cài đặt cùng nhóm "Agent xong việc"). `idle`/`permission`/`question`/`error` của lane mới vẫn báo bình thường.
- Lane cũ: tin `noReply` không được làm phát `idle`.
- Test: chuỗi sự kiện thật của một lần chuyển lane → đúng 1 thông báo `handoff`, 0 thông báo cho session tạm, kể cả khi `session.created` tới trước khi `POST /session` trả về.

### 3. Danh sách lane
- Lane đã được chuyển đi: hiển thị mờ + nhãn "Đã chuyển ›", xếp xuống dưới; có thể ẩn bằng tuỳ chọn "Ẩn lane đã chuyển" (mặc định bật).

### 4. Test
- Unit: `HandoffPolicy` cho từng điều kiện A–E (có/không `limit.context`, có/không `tiers`, model miễn phí, `maxTurns` khai báo/tự học, lane đang busy không chuyển), parse số lượt từ thông điệp lỗi, rút gọn nhật ký (giới hạn ký tự, cắt đầu/cuối, tool lỗi), nhận diện lỗi (tiếng Anh/Trung, không nhận nhầm lỗi khác), chống lặp, tiêu đề `(tiếp N)`.
- Widget: đồng hồ context (màu theo ngưỡng), banner lane cũ/lane mới, thẻ "Ngữ cảnh từ lane trước" thu gọn, tiến trình đang tóm tắt, mục Cài đặt "Tự tóm tắt lane".
- **Smoke thật** `tool/handoff_smoke.dart`: tạo lane `smoke-handoff-<ts>` → gửi 3 lượt hội thoại ngắn (vd. đặt tên biến, chọn ngôn ngữ, viết 1 hàm nhỏ — **không** cho model sửa file) → in `contextTokens` thật của lượt cuối và kết quả `HandoffPolicy` với cấu hình mặc định → đặt `budget = 1` để buộc kích hoạt (điều kiện C) → chuyển lane → in bản bàn giao (phải có đủ 7 mục) → lane mới nhận tin bàn giao và trả lời được câu hỏi kiểm tra "Hàm vừa viết tên gì?" đúng → kiểm tra session tạm đã bị xoá → xoá cả hai lane smoke.

## Môi trường test
Như các task trước (`RC_SSH_*`, key test, opencode 4096 — không dừng). Không động vào session khác.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `handoff_smoke.dart` OK (ghi output, kèm bản bàn giao).
3. `flutter build ios --simulator --debug` thành công.

## Ngoài phạm vi
- Thay đổi cơ chế compaction tự động của opencode (khi tràn context window) — opencode đã tự xử lý.
