---
id: "162"
title: Tự khôi phục kết nối Codex khi giao thức trên server thay đổi
phase: 5
depends: ["119"]
---

## Mục tiêu

Khi điện thoại kết nối SSH và phát hiện Codex trên server có giao thức chưa được bridge hỗ trợ, app tự triển khai bản bridge tương thích đi kèm app nếu có. Khi bản bridge đó vẫn chưa hỗ trợ Codex hệ thống, app có thể tự cài một bản Codex đã xác minh dành riêng cho bridge, rồi kiểm tra lại và bật điều khiển Codex. App tiếp tục dùng các backend khác trong quá trình xử lý.

## Hiện trạng

- Trên Mac, `codex-cli 0.177.3` sinh schema v2 thành công với SHA-256 `07815987d36dbce253fcbc4d09a1cc1e375c724be0ebd4a7eb42df714cd2d890`. Bridge hiện nhận hai schema đã khảo sát cho `0.161.0` và `0.174.0`. Hash mới bị từ chối trước `initialize`.
- `BridgeBootstrap.ensureServer()` đã có đường triển khai bridge từ asset qua SSH và kiểm tra hash của tiến trình đang chạy. `CodexBackend.install()` hiện dừng khi phát hiện Codex đã cài, nên luồng này chưa sửa được lỗi tương thích.

## Phạm vi (file/thư mục được phép sửa)

- `bridge/rc_bridge.py`, `bridge/tests/`, `docs/multi-cli/CODEX.md`.
- `app/lib/core/agents/`, `app/lib/core/bridge/`, `app/lib/core/connection/`, `app/lib/features/servers/`, `app/lib/features/lanes/bridge_connection_provider.dart` và test tương ứng trong `app/test/`.

## Yêu cầu chi tiết

1. Bridge phân biệt schema chưa được xác minh với các lỗi sinh schema, khởi tạo RPC, xác thực và phản hồi RPC. Trả thông tin chẩn đoán tối thiểu cho app qua giao diện bridge đã xác thực, gồm phiên bản Codex, mã lý do và hash nếu có. Giữ mã lỗi cũ cho app cũ. Chỉ lỗi schema chưa được xác minh kích hoạt luồng tự khôi phục của task này. Nếu bridge cũ chỉ trả lỗi chung, app có thể triển khai asset mới hơn đã xác minh để lấy chẩn đoán cụ thể trước khi quyết định cài Codex.
2. Ưu tiên cập nhật bridge bằng asset đi kèm app qua luồng SSH hiện có. Chỉ thực hiện khi có bản phát hành mới hơn hoặc bản thay thế đã được chỉ định rõ, xác minh được nội dung, và có thể khởi động lại mà không cắt lượt đang chạy. Dùng hash để xác minh nội dung triển khai. Nếu phải đợi, hiển thị trạng thái chờ và tự thử lại khi an toàn. Sau khi triển khai, kiểm tra tiến trình mới và khả năng điều khiển Codex. Khôi phục bản bridge cũ nếu bản mới không khởi động khỏe.
3. Nếu bridge hiện hành vẫn chưa hỗ trợ schema của Codex hệ thống, cài bản Codex đã xác minh cho OS và kiến trúc của server vào thư mục riêng của Remote CLI qua SSH. Xác minh gói cài trước khi chạy, rồi kiểm tra schema, `initialize` và `model/list` bằng đúng binary sẽ phục vụ app. Chỉ chuyển lựa chọn binary của bridge sau khi kiểm tra đạt. Giữ nguyên Codex hệ thống, `PATH`, dữ liệu phiên và thông tin đăng nhập. Nếu phiên cũ hoặc tài khoản hiện tại không tương thích với bản fallback, giữ dữ liệu và báo rõ giới hạn trong app. Bản fallback đã xác minh có thể được tái dùng qua các lần kết nối và app tự ưu tiên lại Codex hệ thống khi bridge hỗ trợ nó.
4. Khảo sát `0.177.3` như ca cần xử lý. Chỉ thêm schema vào danh sách tích hợp sau khi đối chiếu các request, response và event bridge dùng, gồm resume, interrupt, nén context, sandbox và phê duyệt quyền. Cơ chế tự động chọn trong các bản đã xác minh. Schema lạ tiếp tục bị chặn kể cả khi `initialize` thành công.
5. Gộp xử lý đồng thời theo server, kể cả khi nhiều thiết bị cùng kết nối. Giới hạn số lần thử cho cùng trạng thái tương thích. Khi thành công, cập nhật lại capability và bỏ trạng thái lỗi Codex đã lưu trên app. Khi thất bại, báo nguyên nhân và cho phép thử lại. Giữ phiên SSH và các backend khác. Không gửi lại prompt trong luồng khôi phục.

## Tiêu chí nghiệm thu (kiểm tra được)

- Khi bridge trên server cũ hơn và asset mới hỗ trợ CLI đang cài, app tự triển khai bridge đúng một lần nếu bridge đang chạy có giao diện giữ chỗ cập nhật. Khi có lượt đang chạy, cập nhật được hoãn đến lúc an toàn. Với bridge cũ thiếu giao diện này, mục Quản lý CLI cho phép người dùng chủ động xác nhận cập nhật sau khi các lượt kết thúc.
- Sau khi cập nhật, app cũ vẫn kết nối được khi tải asset cũ. Asset cũ không ghi đè tiến trình bridge đang phục vụ. Một lượt cài Codex hoàn tất sau 35 giây vẫn tự làm mới màn chọn CLI trên kết nối hiện hành.
- Khi CLI hệ thống có hash ngoài danh sách và asset hiện tại chưa hỗ trợ, app tự cài bản Codex ghim riêng cho bridge. Codex hệ thống, phiên đang chạy ngoài app và cấu hình mặc định giữ nguyên. Hai thiết bị kết nối cùng lúc chỉ tạo một lần cài.
- Khi schema lạ trả `initialize` hợp lệ nhưng chưa được kiểm chứng, bridge vẫn chặn điều khiển bằng binary đó. Có kết quả kiểm tra và quyết định hỗ trợ rõ ràng cho `0.177.3`.
- Mất mạng khi tải, checksum sai, bridge mới không khởi động, binary fallback không qua probe và lỗi RPC tạm thời đều có test. Không để lại bản cài dở được chọn, không lặp cài sau mỗi lần reconnect và không làm mất quyền điều khiển backend khác.
- Khi khôi phục thành công, app hiển thị lại Codex và điều khiển được qua SSH. Khi không tìm thấy bản phù hợp, app hiện phiên bản phát hiện được và lý do chưa thể phục hồi.

## Ngoài phạm vi

Máy chủ phân phối bridge riêng, chỉnh sửa mã nguồn hoặc danh sách schema tự động trên server, và cài đè Codex hệ thống.
