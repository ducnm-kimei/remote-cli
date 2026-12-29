---
id: "043"
title: Bấm vào session đang xin quyền không thấy nút duyệt và session coi như hỏng — kiểm chứng đầu cuối và tự chẩn đoán trong app
phase: 6
depends: ["040"]
---
## Bối cảnh (người dùng 2026-12-06)
"tôi không hiểu tại sao session xin quyền nhưng tôi bấm vào thì không thấy phần accept, cũng như session đó coi như hỏng luôn."

040 đã sửa các nguyên nhân tìm được bằng fake: mất SSE/heartbeat, trạng thái busy và thẻ quyền cũ không được đối chiếu, parse quyền lỗi, `tool_use` mồ côi. Nhưng 040 **chưa kiểm chứng trên thiết bị/mạng thật** và chưa có transcript của phiên gặp sự cố thật, nên chưa chắc đã bao hết nguyên nhân của đúng tình huống "bấm vào thấy không có nút duyệt". Task này không làm lại 040; nó:
(1) chứng minh đầu cuối, bằng **bridge thật + Claude giả + controller thật của app**, đường đi "session đang xin quyền ở danh sách → bấm vào → thấy thẻ → duyệt → lượt chạy tiếp";
(2) tìm các điểm lệch còn lại giữa nơi danh sách tính "chờ bạn" và nơi màn chat dựng thẻ;
(3) thêm công cụ chẩn đoán ngay trong app để lần sau không phải đoán.

Điểm nghi vấn cần xác nhận (chưa kết luận):
- **Danh sách vs. màn chat dùng hai đường dữ liệu khác nhau** cho cùng yêu cầu quyền: danh sách (`pendingPermissions`, `needsAttention`) và chat (`permissionRequests`, `state.requests` + `requestAnchors`). Một bên thấy, bên kia không → "chờ bạn" mà bấm vào không có thẻ.
- **ID sau 037/042**: session id có dạng `account:uuid` (`scoped_session`); `ClaudeProcess.sid` mang tiền tố tài khoản, `native_id` dùng cho `claude --session-id/--resume`, còn quyền phát ra `sessionId` = sid có tiền tố. Kiểm tra mọi nơi so khớp `sessionID` của quyền với key session của chat (cả `scoped()` ở app) cho **tài khoản mặc định và tài khoản khác**, và sau khi `legacy_projects` đổi.
- **Quyền phát khi chat chưa mở/đang kết nối**: sự kiện `permission.requested` đến lúc màn chat chưa tồn tại, mở chat sau đó chỉ dựa vào `GET /permissions` — xác nhận luôn dựng thẻ.
- **Runtime `busy` không còn app nghe** (app thoát giữa lúc chờ): bridge giữ `pending` tới 30 phút, mọi prompt mới nhận `409 session_busy` → session "hỏng". Quyết định rõ hành vi: hiện thẻ + cho "Dừng lượt này" (interrupt) ngay cả khi không có thẻ.

## Yêu cầu
1. **Kiểm thử đầu cuối** (không cần mạng ngoài): khởi bridge thật trong thư mục tạm với Claude giả xin quyền (Bash/Edit), dựng `BridgeSessionClient` + `ChatController` + `LanesController` thật của app (qua HTTP/SSE localhost) và chứng minh, cho **tài khoản mặc định và một tài khoản phụ**: (a) danh sách hiện "chờ bạn"; (b) mở chat sau khi sự kiện đã phát → thẻ có đủ nút Cho phép/Từ chối; (c) duyệt → lượt chạy tiếp và thẻ biến mất; (d) mở chat **khi chưa từng nhận SSE**; (e) app thoát/kết nối lại giữa lúc chờ → thẻ vẫn hiện và duyệt được; (f) quyền của session A không hiện ở session B. Test đỏ nào chỉ ra nguyên nhân thật thì ghi lại và sửa.
2. **Một nguồn sự thật cho quyền đang chờ**: danh sách và chat cùng đọc từ một kho/đường (không hai đường lệch nhau); số "chờ bạn" ở danh sách luôn khớp số thẻ trong chat.
3. **Nút thoát khi kẹt**: nếu session `busy`/đang chờ quyền mà không có thẻ nào hiển thị được (hoặc thẻ lỗi), màn chat hiện hành động "Dừng lượt này" và "Làm mới" (interrupt + đồng bộ lại), kèm giải thích ngắn; không bao giờ để người dùng bị kẹt không có nút nào.
4. **Chẩn đoán trong app** (Cài đặt server hoặc menu "…" của chat): hiện, không lộ nội dung/secret, các dữ kiện: trạng thái kết nối (SSH/bridge/SSE, lần heartbeat cuối), phiên bản bridge, số quyền đang chờ phía server cho session này (id rút gọn, tên công cụ), số thẻ app đang giữ, trạng thái session phía server vs. app, lỗi gần nhất. Có nút "Sao chép chẩn đoán" (đã che token/đường dẫn nhạy cảm). Bridge thêm endpoint đọc cho mục đích này nếu thiếu (chỉ metadata).
5. Không log `input` công cụ hay nội dung hội thoại. Không đổi dependency.

## Phạm vi file
`app/lib/features/chat/**`, `app/lib/features/lanes/**` (chỉ chỗ tính "chờ bạn"), `app/lib/core/bridge/**`, `app/lib/core/notify/**` (chỉ nếu đếm khác nhau), `app/lib/features/servers/**` (màn chẩn đoán), `bridge/rc_bridge.py`, `bridge/tests/**`, test tương ứng. Làm sau 040; tránh làm lại phần đã có của 040.

## Kiểm thử và nghiệm thu
1. Các kịch bản (a)–(f) mục 1 chạy xanh cho cả tài khoản mặc định và phụ; không có test chờ vô hạn.
2. `scripts/verify.sh` xanh; `flutter build ios --simulator --debug` thành công.
3. Báo cáo nêu: nguyên nhân (nếu có) mà kiểm thử đầu cuối tìm ra ngoài những gì 040 đã sửa; hoặc xác nhận không tái hiện được, kèm công cụ chẩn đoán để bắt lần sau.

## Ngoài phạm vi
- Đổi chế độ quyền của Claude (bypass); thực thi chính sách phía server khi app đóng.
