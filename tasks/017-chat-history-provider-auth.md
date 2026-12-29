---
id: "017"
title: Ổn định lịch sử chat, khôi phục tin nhắn và điều tra custom provider unauthorized
phase: 5
depends: ["015"]
---
## Mục tiêu

Điều tra và khắc phục ba lỗi được báo khi dùng app:

1. Tải lịch sử hội thoại thất bại thường xuyên; chưa rõ do đường truyền hay do luồng gọi API.
2. Một số tin nhắn đã chat/gửi thành công không còn xuất hiện trong lịch sử của chat hiện tại. Ví dụ người dùng nhớ đã hỏi về tạo PR/review task 017 và 018, và khả năng chạy trên server khác, nhưng không thấy các tin này trong chat.
3. Tạo session mới trực tiếp từ app trên server HP rồi dùng custom provider thì nhận `unauthorized`, trong khi trên cùng server vẫn có session đang sử dụng provider đó.

Lưu ý đã được người dùng xác nhận: API key **không thuộc session**. Runner truyền key vào môi trường của tiến trình OpenCode lúc khởi chạy. Không sửa theo hướng gắn key vào session hoặc gửi key trong payload của app.

## Phạm vi file

- `app/lib/core/opencode/**`
- `app/lib/core/connection/**` và `app/lib/features/servers/**` chỉ khi cần lần theo hoặc sửa cách khởi chạy/runner của OpenCode.
- `app/lib/features/chat/**` và `app/lib/features/lanes/**`
- Test tương ứng trong `app/test/core/opencode/**`, `app/test/features/chat/**`, `app/test/features/lanes/**` và các thư mục test liên quan trực tiếp tới phần thực sự sửa.

Không đổi dependency. Không sửa cấu hình hay secret provider thật của người dùng.

## Yêu cầu chi tiết

### 1. Tải lịch sử chat

- Phân biệt lỗi `GET /session/{id}/message` với lỗi các endpoint phụ trợ và với lỗi transport (timeout/socket/HTTP). Không để lỗi của một endpoint phụ trợ khiến lịch sử hợp lệ bị bỏ đi.
- Hiện tại `ChatController.refresh` chờ đồng thời messages, permissions, questions, session status và todos trong một `Future.wait`; kiểm tra và sửa hành vi all-or-nothing này. Nếu tải messages lỗi, giữ lịch sử đã có trên UI và báo lỗi có thể hành động; không xoá nội dung đang hiển thị.
- Có retry hữu hạn cho lỗi transport/lỗi server tạm thời; không lặp vô hạn, không retry vô ích lỗi request không thể tự hết như HTTP 4xx. Cho phép người dùng tải lại để phục hồi.
- Giữ nguyên việc replay SSE trong lúc refresh, thứ tự tin nhắn và vị trí cuộn của chat.
- Kiểm tra giới hạn `limit=100` và semantics phân trang của endpoint. Chỉ thêm/sửa phân trang nếu chứng minh nó liên quan đến lỗi hoặc lịch sử bị thiếu; nếu có, giữ vị trí cuộn ổn định khi nạp trang cũ.
- Chẩn đoán hiển thị/log phải đủ phân biệt endpoint và loại lỗi nhưng tuyệt đối không ghi API key, header nhạy cảm hay response body có thể chứa secret.

### 2. Tin nhắn đã gửi biến mất

- Phân biệt các trường hợp: tin chưa được server xác nhận/lưu; server lưu nhưng trang history không bao gồm; UI gắn nhầm server/session/directory; hoặc snapshot/reconnect thay thế nhầm tin đang có.
- Lần theo tin nhắn từ prompt thành công và SSE confirmation tới `GET /session/{id}/message`, gồm `serverId`, `sessionId`, directory, thứ tự API và semantics cursor. Không ghi nội dung hội thoại vào log.
- Kiểm tra tương tác giữa `limit=100`, việc state giới hạn số message, phân trang, SSE đến trong lúc refresh và reconciliation hiện chỉ giữ lại local message chưa `confirmed` khi ID không có trong snapshot. Không loại một tin đã xác nhận chỉ vì nó không nằm trong một trang lịch sử chưa đầy đủ.
- Sửa nạp/nối các trang lịch sử nếu cần; loại trùng theo message ID, không bỏ sót message ở ranh giới trang và giữ thứ tự thời gian. Sau reload, reconnect hoặc mở lại session, tin user và câu trả lời tương ứng phải còn nếu server vẫn trả chúng trong lịch sử.
- Nếu có thể truy cập session/server tái hiện, đối chiếu message ID trong response server với state/UI. Nếu không, bổ sung test/mock tái hiện và ghi rõ bằng chứng còn thiếu để xác minh trên máy thật.

### 3. Custom provider trả unauthorized trong session mới

- Tái hiện và lần theo đủ chuỗi: lấy model/provider mặc định hoặc người dùng chọn → `POST /session` → prompt đầu tiên `/prompt_async` → runner/tiến trình OpenCode thực hiện model request.
- So sánh model/provider được gửi trong prompt đầu tiên của session mới với model/provider chạy được trong session hiện có trên cùng server. Xác định `unauthorized` phát sinh ở bước nào; không mặc định rằng `POST /session` tự gọi provider.
- Bảo toàn cách runner cung cấp API key qua môi trường lúc khởi chạy tiến trình OpenCode. Nếu phát hiện đường khởi chạy từ app bỏ qua runner hoặc không giữ được môi trường cần thiết, sửa ở đúng điểm khởi chạy; không chuyển key sang session, HTTP request của app, log hoặc bộ nhớ không phù hợp.
- Bổ sung test kiểm tra model/provider đã chọn được gắn vào prompt đầu tiên của session mới và không có key trong payload. Dùng mock/local test harness; không cần secret thật.
- Nếu môi trường HP không truy cập được trong lúc thực thi, ghi rõ bước tái hiện còn cần chạy trên HP và chỉ kết luận nguyên nhân đã được xác nhận bởi test có bằng chứng.

## Tiêu chí nghiệm thu

1. Test hồi quy chứng minh lỗi ở endpoint phụ trợ không làm mất lịch sử; lỗi tải messages giữ lại snapshot cũ, được báo rõ và phục hồi được qua retry hữu hạn hoặc tải lại.
2. Test với lịch sử dài hơn 100 message và các trang chồng lấn chứng minh message đã xác nhận không biến mất/nhân đôi khi refresh, reconnect, nạp trang cũ và mở lại chat; giữ đúng thứ tự.
3. Test chứng minh lựa chọn provider/model cho prompt đầu tiên của session mới chính xác; không có API key trong session/prompt payload, log hoặc state phía app.
4. Có kết luận có căn cứ về nguyên nhân `unauthorized`; nếu chưa thể xác minh trên HP, báo cáo rõ cách tái hiện và phần còn cần người dùng xác nhận.
5. `flutter analyze`, test liên quan và `bash scripts/verify.sh` xanh; `flutter build ios --simulator --debug` thành công.
6. Không test nào chờ vô hạn; không thêm dependency.

## Ngoài phạm vi

- Thay đổi runner/key của các phiên đang chạy trên server nếu không chứng minh liên quan tới luồng tạo session từ app.
- Thay đổi API key, provider custom thật hoặc cấu hình mặc định trên HP.
- Đưa secret vào session, payload, test fixture, log hay báo cáo.
