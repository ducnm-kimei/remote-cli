---
id: "174"
title: App — bong bóng tin chờ (Gửi ngay / Huỷ), bỏ "Gắn điều khiển" và chọn chế độ gửi
phase: 6
depends: ["173"]
---

## Mục tiêu
Bấm Gửi trên mọi phiên đang hoạt động, mọi CLI: tin vào hàng đợi mặc định, hiện ngay trong khung chat dạng bong bóng "đang chờ" với hai nút **Gửi ngay** và **Huỷ** (giống Claude khi có phiên nền). Bỏ hẳn "Gắn điều khiển" và lựa chọn "Gửi khi rảnh / Gửi ngay".

## Lỗi hiện có cần tái hiện trước (opencode)
Người dùng báo: gửi từ app vào phiên opencode đang có terminal hoạt động thì tin vào hàng đợi (outbox) rồi báo "gửi lỗi, không gửi được". Khảo sát 2026-12-14: opencode serve 1.19.6 (v1) nhận `prompt_async` khi phiên đang bận, kể cả có `messageID`/`agent`, nên lỗi không nằm ở việc "bận" thuần tuý. Nghi vấn cần tái hiện bằng server cô lập, ưu tiên theo thứ tự:
1. Giao thức v2: `promptWithAttachments` gọi tuần tự `POST /agent`, `POST /model`, `PUT instructions`, rồi `POST /prompt`; `/prompt` có 409 `ConflictError`. Một bước trả 4xx khi phiên đang chạy sẽ thành `failed` (chỉ 5xx/timeout/socket mới `retryable`, xem `request_failure.dart`).
2. Tin xếp nhiều cái khi bận: opencode chỉ trả lời tin user cuối (thử thật: tin thứ hai nhận 204 nhưng không có assistant trả lời riêng) — có thể làm app tưởng tin mất, kích `uncertain`/đối soát lịch sử.
3. Outbox tự đánh `failed` ở nhánh `catch` khi có lỗi 4xx từ `/session/{id}/...`; xác minh mã lỗi thật bằng `lastError` ("<endpoint>: HTTP <mã> (n lần)").
Bước đầu của task: tái hiện, ghi nguyên nhân gốc vào báo cáo; hàng đợi cục bộ phải giữ tin ở `queued` khi phiên bận và chỉ gọi API khi rảnh, nên không còn lỗi này theo cách gửi cũ.

## Yêu cầu chi tiết
1. Một giao diện hàng đợi cho UI; hai nguồn bên dưới:
   - claude, codex, antigravity: dùng endpoint queue của bridge (task 173), kiểm bằng capability `messageQueue` (bridge cũ chỉ có `terminalQueue` → giữ hành vi cũ, không vỡ).
   - **opencode**: hàng đợi cục bộ trong app (mở rộng `TerminalQueueStore`), giao bằng `prompt_async` khi phiên rảnh; "Gửi ngay" = abort rồi gửi; Huỷ xoá mục cục bộ. Lý do: server opencode tự xếp hàng native nhưng không có API huỷ tin đã xếp, nên không đẩy sớm. Hạn chế cần ghi trong UI/doc: tin opencode chỉ được giao khi app còn kết nối.
2. Xoá khỏi giao diện và code chết: `BgAttachControl`, mục "Gắn điều khiển" trong `_more`, `_sendNow` và nhóm chọn chế độ gửi (`chat_screen.dart` ~1879, ~2148), `shouldOfferBgAttach`/`canAttach`/`inlineAttach` nếu không còn dùng.
3. Thay `TerminalQueuePanel` bằng bong bóng trong danh sách tin: nhãn "Đang chờ", lý do ngắn (đang chạy lượt / chờ quyền / terminal bận hoặc đang gõ dở / đang giao), nút `queue-send-now-<id>`, `queue-cancel-<id>` (vùng bấm ≥ 44pt). Khi giao xong, bong bóng được thay bằng tin thật, không nháy, không trùng.
4. Gửi ngay: hộp xác nhận chỉ khi lượt đang chạy có thể bị dừng giữa lệnh (không hứa dừng ngay, theo 088); phiên rảnh thì không hỏi.
5. Ô nhập luôn mở khi phiên đang hoạt động (kể cả claude nền chưa gắn). Phiên agy terminal: bong bóng `failed` với lý do từ bridge, có Huỷ.
6. `unknown`/`failed` hiện trên bong bóng; Huỷ `unknown` vẫn hỏi xác nhận; `failed` có Gửi lại thủ công. Không tự gửi lại.
7. Ảnh: backend hỗ trợ ảnh thì cho đi qua hàng đợi; claude terminal giữ thông báo hiện có. Giữ qua restart app. Chữ tiếng Việt, code/comment tiếng Anh.

## Bổ sung (2026-12-23, người dùng): trả lời thẻ câu hỏi/xin quyền cũng không được lỗi
Khi leader hỏi owner (thẻ câu hỏi có danh sách lựa chọn, hoặc thẻ xin quyền) mà phiên đang có tiến trình nền/subagent chạy, bấm Gửi trả lời hiện không gửi được. Yêu cầu thêm:
8. Tái hiện bằng server/bridge cô lập (OpenCode `/question/{id}/reply`, `/permission`; Claude/Codex qua `/permissions` của bridge) trước khi sửa; ghi nguyên nhân gốc vào báo cáo (nghi: app chặn nút Gửi khi `busy`/có tiến trình nền, hoặc lỗi 4xx/409 từ server khi phiên đang chạy bị coi là `failed`).
9. Trả lời thẻ câu hỏi/quyền **không bị chặn bởi trạng thái bận hay tiến trình nền**: nút Gửi luôn bấm được; nếu gửi ngay không được (lỗi tạm thời, socket, 409/5xx) thì trả lời vào hàng đợi cục bộ bền (qua restart app), hiện trạng thái "đang chờ gửi" trên chính thẻ, tự thử lại có giới hạn, chỉ báo lỗi khi server từ chối rõ (404 thẻ đã đóng/hết hạn) và khi đó nói rõ lý do. Trả lời trùng (gửi hai lần) phải idempotent: thẻ đã trả lời rồi thì không gửi lại.
10. Test: thẻ câu hỏi khi phiên bận + có tiến trình nền → bấm Gửi vẫn đi; server lỗi tạm thời → vào hàng đợi rồi giao; thẻ đã đóng (404) → báo "thẻ đã đóng"; restart app giữ trả lời chờ.

## Phạm vi file
`app/` (code + test), `docs/multi-cli/DESIGN.md` mục giao diện. Không sửa `bridge/`, `pubspec.yaml` dependencies, `scripts/`.

## Tiêu chí nghiệm thu
1. Widget test: bấm Gửi khi phiên bận → bong bóng chờ + hai nút; Gửi ngay gọi `mode: now`; Huỷ xoá mục; giao xong thay bằng tin thật không trùng; không còn chuỗi/widget "Gắn điều khiển", "Gửi khi rảnh", picker chế độ.
2. Test opencode cục bộ: bận → giữ; rảnh → `prompt_async` đúng thứ tự; abort+gửi khi Gửi ngay; restart app khôi phục; Huỷ không bao giờ gửi.
3. Test bridge cũ (chỉ `terminalQueue`) vẫn dùng được; test `unknown` hỏi xác nhận khi huỷ.
4. `scripts/verify.sh` xanh (tải máy < 10), `flutter build ios --simulator --debug` thành công.
5. Báo phần chưa thử trên máy thật (claude nền thật, terminal thật, iPhone).

## Ngoài phạm vi
Bridge (173), sửa/sắp xếp lại tin đang chờ, hàng đợi cho phiên chưa tạo hoặc đã kết thúc.
