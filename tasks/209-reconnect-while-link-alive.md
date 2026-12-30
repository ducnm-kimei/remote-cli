---
id: "209"
title: "Luồng OpenCode tự sống lại, không nối lại và hiện loading khi kết nối vẫn còn"
phase: 6
depends: ["207"]
---
## Bối cảnh (đo trên máy thật, bản app có task 207)
- Sau khi iPhone đổi mạng, SSH nối lại và ổn định nhiều phút; luồng sự kiện rc-bridge sống, app vẫn gọi bridge đều đặn.
- Cùng lúc đó server OpenCode khoẻ (cổng 4096) nhưng **không có kết nối nào từ app** trong gần 1 phút; danh sách hiện "OpenCode · Đang nối lại…" kèm vòng xoay. Đây là lỗi còn lại sau task 207.
- Người dùng cũng thấy "Đang nối lại" / loading lặp đi lặp lại dù kết nối vẫn còn.
- Bridge ghi nhận app gửi `PATCH /sessions/:id` lặp lại mỗi 5–10 giây, lần nào cũng bị `409 session_children_open`.

## Phạm vi
`app/lib/`, `app/test/`.

## Yêu cầu
### A. Luồng sự kiện OpenCode phải luôn tự sống lại
1. Tái hiện bằng test trước khi sửa. Rà cả vòng `BackendRecovery` → `LanesController._openSse` / `_setClient` → `SseClient` → `ConnectionManager.checkHealth` → `DualSshConnection` (đổi đường gấp huỷ kênh SSE). Nghi vấn chưa được chứng minh: một `await` không bao giờ xong làm `_running` kẹt; đổi generation / `keepNative` để lại lỗi mà không còn ai mở lại luồng.
2. Bất kể nguyên nhân: khi server còn `ready` và app ở tiền cảnh, luồng OpenCode đang hỏng phải được thử mở lại trong thời gian có giới hạn (tối đa khoảng 30 giây giữa hai lần). Mọi bước `await` trong một lượt thử có timeout.

### B. Không phá kết nối đang sống
3. Thăm dò `/info` quá hạn không được đóng/dựng lại kết nối bridge khi luồng sự kiện bridge vừa nhận dữ liệu (bridge gửi heartbeat mỗi 5 giây) trong khoảng 15 giây gần nhất, cũng không được vì thế mà thay đường SSH. Hạn chờ thăm dò tăng lên khoảng 8 giây. Kết nối thật sự chết vẫn phải được phát hiện.
4. Khi iOS báo đổi mạng, chỉ thay đường SSH sau 2 lần ping liên tiếp thất bại, mỗi lần chờ khoảng 8 giây. Đường cũ trả lời thì giữ. `socket_closed` vẫn thay ngay. Đường đã chết thật vẫn phải được thay.

### C. Giao diện
5. Đứt ngắn rồi tự nối lại (dưới khoảng 5 giây) không hiện dòng "Đang nối lại" hay vòng xoay. Đã có dữ liệu trong danh sách thì không thay bằng loading. Lỗi xác thực/cấu hình vẫn hiện ngay như cũ.

### D. Chẩn đoán và vòng lặp 409
6. "Lịch sử kết nối lại" ghi thêm sự kiện luồng OpenCode và rc-bridge đứt / sống lại, kèm loại lỗi ngắn gọn (không URL, header, mật khẩu, nội dung phiên). Giữ giới hạn 100 dòng, đọc được lịch sử cũ. Một chuỗi lỗi liên tiếp chỉ ghi một lần đứt, không làm đầy lịch sử.
7. Việc lưu trữ phiên cũ sau bàn giao bị `session_children_open` không thử lại mỗi 5 giây: giãn dần 5, 10, 20… tối đa 5 phút; sự kiện từ phiên đó thì thử ngay. (Chặn cứng 10 phút làm hỏng lượt lưu trữ lẽ ra thành công nên bỏ.)

## Nghiệm thu
- Có test cho từng yêu cầu 1–7; test của yêu cầu 1–2 đỏ trên code cũ, hoặc báo cáo nói rõ không tái hiện được và vì sao.
- `flutter analyze` sạch; toàn bộ test đạt.
- Báo cáo nêu nguyên nhân tìm được của yêu cầu 1, phân biệt điều đã chứng minh với suy đoán.

## Ngoài phạm vi
`bridge/`, `app/assets/`, cấu hình Tailscale/router, giữ kết nối khi app ở nền lâu.
