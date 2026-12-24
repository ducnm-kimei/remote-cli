# Dừng lượt và gửi tiếp trong cùng phiên

Abort/Dừng chỉ kết thúc lượt hiện tại. Sau đó, gửi một tin nhắn mới trong chính
chat đó để tiếp tục. Không cần chọn “Tiếp tục phiên”, đổi tài khoản hoặc tạo lane.
Dừng, mở lại chat và reconnect không tự gửi prompt.

- Tin gửi khi interrupt còn chờ được lưu vào outbox trước, rồi chờ xác nhận dừng.
  Bấm đôi và retry dùng chung delivery; reservation tồn tại tới khi request gốc
  thật sự kết thúc, kể cả khi người gọi đã timeout.
- Client OpenCode v1/v2 đối soát status, permission và question sau interrupt.
  Nếu còn busy hoặc còn yêu cầu sống, client giữ tin và báo chưa xác nhận dừng.
  Fallback khi bridge chưa sẵn sàng dùng cùng hàng đợi delivery của task 063.
- Sự kiện Abort của OpenCode được chuẩn hoá thành idle với state `stopped`.
  Lỗi auth, usage limit và lỗi model vẫn giữ đường báo lỗi tương ứng.
- Bridge chờ runtime do mình sở hữu thoát và kết thúc worker/reader trước khi
  nhận lượt tiếp. Một stop thất bại không cho phép bỏ reservation của runtime.
  Quyền bị huỷ được từ chối; quyền của phiên khác và chủ terminal/workflow được giữ.
- Antigravity giữ conversation ID. Mốc `stoppedAt` lưu bền giúp đối soát snapshot
  active cũ; hoạt động native mới hơn hoặc chủ tiến trình bên ngoài vẫn có ưu tiên.
- Claude giữ logical session/account/model/directory và lịch sử. Chỉ khi transcript
  thực sự còn tool chưa có result mới dùng recovery của 063 để đổi native conversation;
  context chỉ mang văn bản tham chiếu, không phát lại tool hay tự duyệt quyền cũ.
- Auto access tạm chờ trong lúc stop và chỉ hoạt động lại sau snapshot quyền mới.
  ID đã xác nhận bị huỷ được chặn khi SSE lặp. Snapshot bắt đầu trước xác nhận stop
  không được dùng để kết luận một yêu cầu đã bị huỷ.

Kiểm thử không gọi model thật:

- `app/test/features/chat/abort_resume_test.dart`: HTTP loopback v1/v2/Claude/Antigravity,
  direct/MultiAgentClient, timeout, retry, request cũ còn chờ, restart và widget ChatScreen.
- `bridge/tests/test_abort_resume.py`: HTTP và subprocess fake Claude/Antigravity,
  dừng/gửi lặp, stop pending/lỗi, quyền sống, snapshot cũ, restart, archive/restore,
  recovery transcript dở và bảo vệ terminal/workflow.

Điểm nối tích hợp: thay đổi nằm ở delivery/interrupt của client chung, chuẩn hoá
sự kiện kết thúc lượt, chat composer/controller/permission automation và bridge runtime.
Picker/account handoff 074 và quan hệ/lưu trữ cây phiên 086 cần được coordinator kiểm
tra trên cây kết hợp. Cài bản ký lên **Iporn 14 Pro (iPhone15,2)** chỉ sau bước đó.
