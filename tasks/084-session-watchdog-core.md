---
id: "084"
title: Logic thuần theo dõi session con và phát hiện phiên treo cho task 083
phase: 6
depends: []
---

## Mục tiêu

Tách phần logic của task 083 thành một bộ theo dõi nhỏ, kiểm thử được bằng đồng hồ giả. Task này chạy độc lập trong lúc 077 đang sửa SSH/lịch sử chat. Task 083 sẽ tích hợp kết quả vào giao diện sau khi 077 và 084 hoàn tất.

Đầu ra phải giải đáp được: session cha đang chờ quyền/câu hỏi của session nào; cả cây session có còn tiến triển; vì sao có vẻ bị treo; lần cảnh báo nào đã được người dùng hoãn; session nào cần dừng khi người dùng chọn dừng cả cây.

## Phạm vi (file được phép sửa)

- `app/lib/core/opencode/session_watchdog.dart` (mới).
- `app/test/core/opencode/session_watchdog_test.dart` (mới).
- `docs/session-watchdog.md` (mới, mô tả API và điểm tích hợp cho 083).

Được đọc model/reducer/event hiện có để thiết kế phù hợp. Không sửa file dùng chung, dependency, controller, widget, bridge, SSH hoặc script. Nếu cần thay model hiện có, dùng adapter/đầu vào trong file mới và ghi điểm cần tích hợp cho 083.

## Yêu cầu chi tiết

### 1. API nhỏ, không có thao tác ngoài

- Dùng Dart thuần, tận dụng `OpencodeSession`, `OpencodeSessionStatus`, `PendingRequest` khi phù hợp; không tạo một framework event mới.
- Mỗi bộ theo dõi thuộc một server; không trộn session giữa server/backend. Giữ đúng danh tính session và `directory` để caller có thể trả lời yêu cầu/dừng đúng đích. Không suy ra directory của con từ cha.
- Nhận snapshot/cập nhật đã chuẩn hoá từ caller. Không tự gọi HTTP/SSH, nạp lịch sử, tạo timer nền, gửi thông báo, trả lời quyền hoặc abort.
- Mọi phép tính thời gian nhận `now` hoặc clock được truyền vào. Không dùng chờ thật trong test. Ngưỡng không tiến triển mặc định 10 phút, caller chỉnh được.

### 2. Cây session và yêu cầu đang chờ

- Truy được cha → con → cháu, kể cả con ở directory khác. Chịu được parent chưa tải, dữ liệu đến lệch thứ tự, session bị xoá và vòng lặp parent; không lặp vô hạn hoặc nhân đôi session.
- Tổng hợp quyền và câu hỏi của cha cùng mọi session con/cháu đã biết. Mỗi kết quả giữ nguyên loại yêu cầu, request ID, session ID, backend/directory và thông tin xác định session sở hữu; không đổi request thành yêu cầu của cha.
- Session chưa có metadata không đồng nghĩa đã bị xoá. Không gán yêu cầu chưa rõ chủ cho một chat khác; khi caller bổ sung metadata thì yêu cầu hợp lệ phải xuất hiện. Bỏ qua yêu cầu của session được caller xác nhận đã xoá/404, dọn thông tin theo dõi tương ứng.
- Quyền/câu hỏi cần xử lý được phản ánh ngay, không phải chờ hết ngưỡng treo. Không tự quyết định Auto access; caller của 083 áp dụng chính sách hiện có cho đúng session.

### 3. Tiến triển và lý do chờ

- Ghi nhận tiến triển có thật của session: tin/part mới, delta nội dung, thay đổi trạng thái hoặc kết quả tool. Caller có thể đưa tín hiệu đã chuẩn hoá thay vì buộc bộ theo dõi parse toàn bộ SSE.
- Heartbeat, trạng thái `busy` lặp lại và snapshot không đổi không được đẩy mốc tiến triển về hiện tại. Replay cùng dữ liệu không tạo tiến triển giả; tài liệu nêu rõ hợp đồng tín hiệu/định danh caller phải cung cấp.
- Tiến triển của con/cháu tính cho cha. Nếu chưa có bằng chứng tiến triển khi mới quan sát một session đang bận, bắt đầu từ lúc quan sát; không lập tức kết luận treo chỉ từ timestamp cũ của transcript.
- Chỉ đánh dấu không tiến triển khi session/cây còn công việc đang chạy. Khi đã idle/kết thúc hoặc có tiến triển mới, trạng thái treo tự hết.
- Trả lý do bằng kiểu/metadata có cấu trúc: chờ quyền, chờ câu hỏi, tool đang chạy và thời gian, agent con im lặng, hoặc chưa đủ dữ liệu. Không bịa trạng thái/tool hoặc coi mọi tool chạy lâu là lỗi chắc chắn.
- Tính duration an toàn khi đồng hồ lùi hoặc dữ liệu timestamp đến lệch thứ tự.

### 4. Hoãn cảnh báo và kế hoạch dừng

- Có thao tác "tiếp tục chờ": hoãn cảnh báo không tiến triển thêm một ngưỡng, sau đó có thể cảnh báo lại nếu vẫn im. Không ẩn quyền/câu hỏi mới trong khoảng hoãn.
- Có định danh/trạng thái đợt cần chú ý ổn định để caller chỉ gửi một thông báo cho mỗi đợt, không gửi lại khi render/poll/evaluate nhiều lần. Tiến triển mới hoặc đợt chờ mới cho phép phát sinh đợt mới.
- Trả danh sách đích khi caller muốn dừng cả cây: cha và các con/cháu còn chạy, có directory/backend chính xác, không trùng, không gồm session không liên quan/đã xoá. Đây chỉ là dữ liệu kế hoạch; không được tự abort ở bất kỳ nhánh nào.

### 5. Chi phí và tích hợp

- Giữ metadata nhỏ trên tập session đã biết; không giữ toàn bộ transcript/delta hoặc yêu cầu nạp cả lịch sử. Dọn state khi session bị xoá/reset server.
- Dùng duyệt cây có giới hạn theo session đã biết; tránh quét đệ quy không chặn chu kỳ hoặc quét toàn bộ cây lặp lại cho từng node.
- `docs/session-watchdog.md` mô tả API thực tế, ví dụ cha chờ quyền của cháu khác directory, cách cấp tín hiệu tiến triển, snooze/đợt thông báo và kế hoạch dừng. Nêu rõ phần 083 cần nối vào controller/UI/notify, không tuyên bố tính năng đã xuất hiện trong app.

## Kiểm thử

- Cha/con/cháu và quyền/câu hỏi giữ đúng request ID, session ID, backend/directory; không lẫn server hoặc cây không liên quan.
- Parent chưa có/đến muộn, request chưa có metadata, session bị xoá/404, vòng lặp và danh sách lặp không làm treo hoặc nhân đôi kết quả.
- Đồng hồ giả: trước/đúng/sau ngưỡng; ngưỡng chỉnh được; lần quan sát đầu không báo treo sớm; con tiến triển làm hết trạng thái treo của cha; heartbeat/status lặp/snapshot replay không che một phiên im lặng.
- Tool dài có metadata đúng; idle/kết thúc hết cảnh báo; đồng hồ lùi không cho duration âm.
- Snooze không nhắc lại trong khoảng hoãn, hết ngưỡng có đợt mới; quyền/câu hỏi mới vẫn hiện; evaluate nhiều lần trong cùng đợt không tạo thông báo mới.
- Kế hoạch dừng chỉ có đúng cha và con/cháu còn chạy; chỉ gọi evaluate/snooze/cập nhật không phát sinh thao tác mạng hay abort.

## Tiêu chí nghiệm thu

1. Chạy test liên quan và `flutter analyze`; `scripts/verify.sh` một lần ở cuối, chỉ chạy lại khi đỏ và đã sửa. Ghi đúng bằng chứng và nguyên nhân nếu không xanh.
2. Diff chỉ nằm trong ba file ở phạm vi, không thêm dependency. Không cần build iOS riêng cho task logic này; task 083 chịu trách nhiệm build sau khi tích hợp.
3. Báo cáo tiếng Việt nêu API đã làm, test đã chạy và điểm tích hợp 083 còn chờ. Không commit/push/merge; script điều phối xử lý thay đổi của task.

## Ngoài phạm vi

- Thêm thẻ phiên treo vào chat, badge lanes, nút duyệt/dừng, cài đặt ngưỡng và thông báo hệ thống: thuộc 083.
- Sửa SSH, retry SSE, timeout/polling lịch sử, loading/scroll: thuộc 077.
- Tự abort, tự duyệt quyền, tự gửi "tiếp tục", truy cập server thật, tạo tải nhân tạo hoặc thay đổi cấu hình provider.
