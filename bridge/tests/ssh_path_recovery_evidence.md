# Task 153 — bằng chứng kiểm tra

Worktree `153` xuất phát từ các commit tích hợp 147–150 và 152; giữ nhánh
`task/153` do bộ điều phối tạo, không chuyển checkout hoặc commit thủ công.

## Kiểm tra bằng đồng hồ và kết nối giả

- `app/test/core/connection/ssh_path_test.dart`: im 29/30/60 giây, giữ đường
  cũ trong cuộc đua, cũ nhận byte ở giây 45 thắng và đóng kết quả mới đến muộn,
  mới xong trước đóng cũ, byte nhỏ giọt 90 giây không reconnect, đổi mạng/socket
  đóng bắt đầu ngay, bulk ban đầu không nối được vẫn chỉ thử lại độc lập.
- `dual_ssh_connection_test.dart`: phân loại endpoint bridge/v1/v2, tải treo không
  chặn quyền, tải chưa sẵn sàng dùng urgent, đọc HTTP dở được bỏ phần trả dở và
  đọc lại trên bulk mới, chuyển bulk không đóng urgent, prompt nhận đúng một lần,
  quyết định quyền được gửi lại khi thay urgent.
- `connection_manager_test.dart`: TOFU chỉ xác nhận một lần và lưu pin trước khi
  mở bulk; bulk lỗi xác thực không làm urgent mất ready hoặc báo lỗi kết nối.
- `slow_network_notice_test.dart`: nhãn mạng chậm/mất riêng đường tải không chặn
  nút duyệt và giữ nguyên nội dung nhập.
- `reconnect_history_test.dart`: lưu và đọc lại tối đa 100 bản ghi, chỉ có đường,
  mã lý do cho phép và timestamp; bỏ dữ liệu ngoài hợp đồng.
- `event_gap_recovery_test.dart`: bù khoảng trống qua nhiều trang (66 tin), sửa
  phần stream thiếu ở giữa, delta tiếp theo vẫn đúng, không lặp ID, bỏ quyền đã
  xử lý, giữ client/controller và bản nháp, không tải lại danh sách phiên.
- Các kiểm tra chat, cuộn, bridge permission 404 và automation bridge hiện có
  tiếp tục kiểm tra lịch sử, vị trí cuộn và phê duyệt sau khi đồng bộ xong.
- `test_bridge_metrics.py`: mọi bản ghi HTTP chậm/lỗi có `receive_ms`,
  `process_ms`, `write_ms`, `request_bytes`, `response_bytes`; giữ kiểm tra
  không lộ nội dung, ID, query, Authorization hay đường dẫn riêng.

## Các kỳ vọng test cũ được điều chỉnh

Các giả định cũ về một socket và tải lại toàn bộ đi liền với cơ chế cắt/reconnect
cũ, nên được điều chỉnh cùng luật thời gian mới để kiểm tra hai đường độc lập:

- `app/test/core/ssh/ssh_keepalive_test.dart`: bỏ mốc hai timeout 10 giây; 30 giây
  im mới yêu cầu cuộc đua, keepalive không tự đóng transport.
- `app/test/core/connection/connection_manager_test.dart`: đếm hai SSH; socket
  đóng bắt đầu thay đường ngay và giữ tunnel/client thay vì báo đứt ngay.
- `app/test/core/connection/reconnect_state_test.dart`: probe lỗi không đủ kết
  luận mất mạng; giữ URL/client, thay từng đường, đổi mạng nối ngay, đóng muộn
  kết quả đã huỷ; số socket được cập nhật tương ứng hai đường.
- `app/test/core/connection/health_recovery_test.dart`: SSH nối lại không được
  khởi động lại backend hay chạy lại bootstrap vì một HTTP timeout; giữ nguyên
  các kiểm tra restart khi bootstrap ban đầu thật sự thất bại.
- `app/test/core/bridge/rc_bridge_client_test.dart`: hai REST deadline không
  đóng SSE hoặc được dùng làm chứng cứ cắt SSH.
- `app/test/features/chat/backend_sse_recovery_test.dart`: hai SSH ban đầu,
  đổi mạng thay ngay cả hai; tiếp tục kiểm tra không mất lịch sử/scroll.
- `app/test/features/chat/slow_history_recovery_test.dart` và
  `app/test/features/lanes/backend_isolation_test.dart`: chỉ đổi số SSH ban đầu
  từ một sang hai; mọi kiểm tra chống cắt oan/giữ backend khác được giữ.
- `app/test/features/lanes/lanes_controller_test.dart`: sau gap SSE chỉ sửa trạng
  thái/quyền hiện có; không đòi tải lại danh sách phiên đầy đủ.
- `app/test/features/chat/chat_history_test.dart`: khoảng trống nhiều trang được
  bù tự động tới tin đã biết thay vì bắt người dùng bấm tải thêm bốn lần.

## Lựa chọn triển khai

Thông báo mất kết nối áp dụng riêng từng đường; server/client giữ nguyên để màn
hình và dữ liệu không bị tháo rồi tạo lại. Quyết định quyền chờ tối đa 90 giây để
đi qua cửa sổ phục hồi; lịch sử vẫn có hạn đọc riêng. Các phản hồi đọc/quyền được
giữ đến EOF trong proxy để có thể bỏ một HTTP response chưa đủ và đọc lại an toàn.
Prompt không được proxy tự gửi lại; outbox hiện có tiếp tục sở hữu ID và xác nhận.

Log bridge đo phía server: ghi xong vào socket không chứng minh điện thoại đã nhận
xong. Mạng relay thật, giữ app nền và build/cài iOS không thuộc bằng chứng giả này.
