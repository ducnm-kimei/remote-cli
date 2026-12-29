---
id: "153"
title: Tách đường SSH gấp và đường tải, mạng chậm không bị coi là đứt
phase: 5
depends: []
---
Làm trên nhánh `integrate/147-150` (đã có 147–150 và 152, chưa vào `main`). Giữ nguyên hành vi của các task đó. Giữ thay đổi trong các file dùng chung (`bridge/rc_bridge.py`, `chat_screen.dart`) gọn.

## Mục tiêu
Đang mở app thì duyệt quyền không phải xếp hàng sau lần tải lớn, và mạng chậm không làm app tự cắt kết nối rồi đồng bộ lại.

## Đã đo (10–11/12/2026, Mac → HP qua relay Tailscale)
- Yêu cầu nhỏ khi đang tải lớn: chung một kết nối SSH mất 0,7–3 giây; kết nối riêng 0,11–0,14 giây (rảnh: 0,11).
- App kiểm tra sức khoẻ với hạn 3 giây (`_probeHealth`), keepalive 10 giây × 2 (`SshKeepalive`), nên đường nghẽn có thể bị cắt oan (suy luận từ code).
- Log bridge có yêu cầu 10–18 giây mà phép đo trên không giải thích được; log hiện gộp thời gian chờ mạng và xử lý.

## Phạm vi (file/thư mục được phép sửa)
`app/lib/core/connection/`, `app/lib/core/ssh/`, `app/lib/core/bridge/`, `app/lib/features/chat/`, `app/lib/features/lanes/`, `app/lib/features/servers/`, `app/test/`, `bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`.

## Yêu cầu chi tiết
1. Mỗi server có hai kết nối SSH:
   - **Gấp:** giữ kết nối, luồng sự kiện, xem/duyệt quyền, câu hỏi, gửi tin, dừng lượt.
   - **Tải:** lịch sử chat, danh sách phiên, tệp đính kèm, dung lượng đĩa, và mọi thứ còn lại.
2. Đường gấp nối trước, app dùng được ngay. Đường tải nối sau; không nối được thì dùng tạm đường gấp, không báo lỗi kết nối. Xác thực và kiểm tra host key như đường hiện nay; không hỏi người dùng thêm lần nữa.
3. Luật đứt do người dùng chốt, áp cho từng đường:
   - Không trả lời và không nhận byte nào trong **30 giây** → mở kết nối mới, **vẫn giữ** kết nối cũ.
   - Đường cũ sống lại trước → giữ đường cũ, bỏ đường mới. Đường mới nối xong trước → chuyển sang, bỏ đường cũ.
   - Thêm **30 giây** nữa vẫn không được → lúc này mới coi là đứt và báo "mất kết nối".
   - Còn nhận được dữ liệu thì không bao giờ bị coi là đứt. Một yêu cầu HTTP quá hạn riêng lẻ không đủ để cắt kết nối.
4. Quá 10 giây im lặng: hiện dòng nhỏ "mạng chậm"; vẫn bấm được, không che màn hình, không bỏ dữ liệu đang có.
5. Thiết bị đổi mạng (WiFi ↔ di động) hoặc socket báo đóng → nối mới ngay, không đợi 30 giây.
6. Chuyển đường không được gửi trùng tin nhắn. Quyết định quyền được gửi lại qua đường mới; bridge trả "đã kết thúc" thì coi là xong.
7. Một đường nối lại không làm đường kia nối lại hay đồng bộ lại toàn bộ.
   - Bridge **không phát lại** sự kiện đã lỡ (`EventBus`). Khi chuyển đường gấp: mở luồng sự kiện trên đường mới trước, rồi chỉ tải bù trạng thái đang cần (yêu cầu quyền/câu hỏi đang chờ, trạng thái phiên, các tin gần nhất của phiên đang mở), gộp theo id để không lặp. Màn hình, vị trí cuộn và chữ đang gõ giữ nguyên.
   - Tin phát sinh trong lúc im lặng phải hiện đủ sau khi chuyển; thẻ quyền đã được xử lý phải biến mất.
   - Yêu cầu đọc đang dở trên đường bị bỏ được gửi lại trên đường mới.
8. App ghi lý do và thời điểm mỗi lần nối lại, xem được trong màn cài đặt server; không chứa mật khẩu, khoá, lệnh hay nội dung chat.
9. Bridge log yêu cầu chậm tách riêng thời gian chờ nhận, xử lý, ghi trả và số byte; không log đường dẫn có id hay nội dung.

## Tiêu chí nghiệm thu (kiểm tra được)
Dùng đồng hồ và kết nối giả, không phụ thuộc mạng thật:
- Im 29 giây → không mở kết nối mới; 30 giây → mở mới, cũ còn; thêm 30 giây không được → đứt.
- Cũ sống lại ở giây 45 → giữ cũ, đóng mới. Mới xong trước → đóng cũ.
- Dữ liệu về nhỏ giọt hơn 60 giây → không nối lại.
- Đường tải bị treo → duyệt quyền qua đường gấp vẫn xong; đường tải không nối được → app vẫn dùng được.
- Gửi tin lúc chuyển đường → server nhận đúng một lần.
- Bridge: log có đủ bốn số đo.
- Test cũ chỉ được sửa ở chỗ trái với luật thời gian mới; liệt kê trong báo cáo.

## Ngoài phạm vi
Giữ kết nối khi app ở nền, push notification, nén dữ liệu, cấu hình mạng/Tailscale.

## Việc thêm (người dùng chốt 11/12/2026): phiên con không lưu transcript chặn lưu trữ phiên cha

### Đã thấy trên HP (bridge = `main` a6f1936)
- Mỗi phiên phase của S15-14 mở một phiên Claude con một-lượt không ghi transcript. Trong ledger: có cạnh cha → con, lease với PID đã chết, `nodes` chưa từng `seen`, không có transcript, không có dòng trong `sessions` (một số có `session_provenance = oneshot`).
- `relation_closed` → `session()` trả 404, `seen` false → `None` → `child_unknown`. Phiên cha đã xong bị giữ mãi (log `child_unknown` tăng 7 → 22, mỗi phase thêm một).

### Yêu cầu
10. Phiên Claude con được coi là **đã đóng** khi đủ tất cả: không có transcript ở bất kỳ tài khoản nào; bridge không lưu nó và không có runtime/yêu cầu quyền/tin chờ; không còn lease/launch nào sống, không bị giữ (pin/protection còn hạn); và đã im ít nhất 5 phút (tính từ lúc tiến trình bắt đầu hoặc lần đầu bridge thấy nó không có dấu vết). Con cháu của nó vẫn được xét như thường.
11. Không chắc thì giữ như cũ (fail closed): chưa quét xong, thư mục project không đọc được, không đọc được danh sách tiến trình, PID còn sống mà không đọc được thời điểm bắt đầu.
12. Cả lưu trữ tự động lẫn lưu trữ thủ công của phiên cha đi qua được con loại này.

### Nghiệm thu thêm (đỏ trước khi sửa, xanh sau)
- Cha đã xong + con không transcript, PID chết, quá 5 phút → cha được tự lưu trữ.
- Con còn tiến trình sống, hoặc chưa đủ 5 phút, hoặc không đọc được tiến trình → cha vẫn bị giữ.
- Con không transcript nhưng có cháu đang chạy → cha vẫn bị giữ.
