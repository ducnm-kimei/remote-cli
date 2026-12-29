---
id: "091"
title: Sửa lỗi tải tài khoản và chuẩn bị bridge sau cập nhật trên Mac và HP
phase: 6
depends: []
---

## Mục tiêu

Người dùng báo sau bản cập nhật 1.0.0 (90) lỗi trên cả server Mac và HP. Sửa hồi quy khiến bridge/tài khoản không tải được, dựa trên ca tái hiện có kiểm chứng; giữ nguyên xác thực, danh tính tài khoản, SSH và các phiên đang chạy.

## Bằng chứng ban đầu

- Mã bản phát hành: `ee0bd71482ef7b79a2a1dc50ee90f07da677977a`, gồm 074/086/090. So sánh với `86c2feb` khi tìm hồi quy.
- OCR ảnh Connect của HP: OpenCode bootstrap/tunnel/health đều “Xong”; Claude Code “Đã đăng nhập” nhưng phần tài khoản báo “Không tải được tài khoản từ bridge. Hãy kiểm tra kết nối rồi thử lại.” Antigravity “Chưa xác định trạng thái đăng nhập”. Ảnh khác là danh sách session HP/worktree và không có exception cụ thể.
- Điều phối đã xác minh server OpenCode 4096 healthy; bridge Mac 4097 đang nghe và trả 401 ngay khi không có auth (đây là kiểm tra không credential, không phải bằng chứng lỗi mật khẩu). Log an toàn chỉ thấy `bridge.started version=1.3.0` lúc 00:37:29; không có `http.internal_error` mới. Chưa có exception thực tế ở HP; không kết luận từ nhãn UI.
- Luồng cần kiểm tra: `claudeAccountInfoProvider` → `bridgeTransportProvider` → `RcBridgeBootstrap.connect` (`/info` có auth probe) → `accounts(includeHidden:true,refresh:true)` → `Bridge.list_accounts` → refresh snapshot/`info`. Thông báo UI hiện che cả lỗi bootstrap trước GET /accounts.
- Điểm nghi vấn cần tái hiện, không coi là kết luận: client timeout 10s; auth Claude cho phép 20s, version CLI 8s, Antigravity discovery/auth cũng đồng bộ; `Bridge.info` giữ `Bridge.lock` trong lúc chờ subprocess/thread pool. `/accounts?refresh=1` còn quét cây phiên, invalidate info cache và phụ thuộc backend khác. PR70 thêm quét native child có ghi SQLite, có thể làm refresh chậm/lỗi.

## Phạm vi (file/thư mục được phép sửa)

- `bridge/rc_bridge.py` chỉ vùng info/account discovery/auth/cache/refresh và ranh giới lỗi liên quan trực tiếp đến ca tái hiện; test hồi quy tương ứng trong `bridge/tests/`.
- `app/lib/core/bridge/bootstrap.dart`, `rc_bridge_client.dart`, `models.dart` nếu cần hợp đồng tải/trạng thái và thời gian chờ.
- `app/lib/features/lanes/bridge_connection_provider.dart`, `claude_accounts.dart`, `claude_account_picker.dart`, `session_cli_picker.dart`; `app/lib/features/servers/cli_login_steps.dart` chỉ phần tài khoản/lỗi/thử lại liên quan.
- Test Dart tương ứng; fake riêng nếu cần. `docs/multi-cli/` chỉ tài liệu chẩn đoán ca lỗi này nếu hữu ích.
- Theo yêu cầu gộp bản sửa tài khoản đang có phiên hoạt động vào 091: thêm `app/lib/features/handoff/account_handoff_models.dart`, `account_handoff_service.dart` và `app/test/features/lanes/claude_account_creation_test.dart`, chỉ bỏ việc dùng `account.busy` để chặn tạo phiên/bàn giao theo commit `4b6a3ef`. Giữ kiểm tra hidden, auth unknown/logged-out, limit và khóa đăng xuất/ẩn ở thẻ tài khoản.
- Không sửa controller/SSH/outbox/markdown/handoff/auto archive/cây phiên ngoài điểm tương thích tối thiểu đã được chứng minh cần cho lỗi này. Nếu phát hiện lỗi ngoài phạm vi, báo bằng chứng và đề xuất; không triển khai task tồn đọng khác.

## Yêu cầu chi tiết

1. Tái hiện bằng test/fixture trước khi sửa. Xác định giai đoạn nào thất bại: bootstrap `/info?auth=false`, tunneled `/info`, `/accounts`, hay UI retry/provider. Dùng subprocess/HTTP loopback giả lập auth chậm/không trả lời, nhiều tài khoản, Antigravity unknown/lỗi, quét phiên chậm. Không gọi model thật, đọc credential/database/hội thoại thực tế, hoặc sửa server thật.
2. Bridge vẫn chuẩn bị được và trả metadata/capability trong ngân sách health/client khi CLI khác hoặc auth probe chậm. Tải tài khoản Claude phải độc lập với auth/discovery Antigravity và quét toàn bộ cây phiên nếu các việc đó không cần để trả tài khoản. Không chỉ tăng timeout toàn cục để che vấn đề.
3. Không giữ khóa dùng chung của SQLite/session trong lúc chờ CLI/subprocess/auth. Giữ đầy đủ kỷ luật lock/check_open/lifecycle của PR70; không dùng connection sau close, không tạo background thread không được dọn, không để timeout tạo vô hạn probe/trùng subprocess. Cache cần phân biệt kết quả chưa kiểm tra với loggedOut; invalidate đúng sau thay đổi tài khoản/login/logout và coalesce refresh đồng thời.
4. Khi auth chưa xác minh được, biểu diễn unknown có lý do/thử lại, không giả đăng nhập hay đăng xuất. Account ID/label/hidden/limit/selected account phải đúng và không tự fallback account khác để tạo/gửi. `/accounts?auth=false` giữ đúng ý nghĩa không probe auth.
5. Lỗi thực sự phải có thông báo tiếng Việt phù hợp giai đoạn và nút thử lại hoạt động từ Connect và bộ chọn tài khoản. Nếu `bridgeTransportProvider` đã lỗi, thử lại cần khởi tạo lại đúng tầng lỗi; không chỉ gọi lại provider con đang dùng transport lỗi. Không đóng SSH khỏe hay mất phiên vì lỗi backend.
6. Nếu sửa ranh giới quét/SQLite, giữ bảo vệ cha/con ở trạng thái chưa xác minh; không biến lỗi discovery thành snapshot rỗng rồi archive. Không giảm assertion/test/timeout để che lỗi.
7. Giữ API tương thích và không thêm dependency. Log chỉ mã lỗi/giai đoạn an toàn, không log exception text/raw stdout/auth header/password/key/đường dẫn nhạy cảm hoặc hội thoại.

## Tiêu chí nghiệm thu

- Có test hồi quy đỏ trước sửa và xanh sau sửa cho nguyên nhân đã chứng minh. Báo cáo nêu chính xác trigger, code path, kết quả trước/sau và phần chưa kiểm chứng trên máy thật.
- Test bootstrap qua HTTP/client + Connect/account provider thực tế với fake transport: auth chậm và backend khác lỗi vẫn không làm metadata/tải account thất bại; lỗi transport thật → thử lại thành công; không ngầm đổi account.
- Test bridge cold/warm/multiple accounts/refresh đồng thời, auth unknown → kiểm tra lại, close khi probe còn chạy; endpoint session/permission vẫn đáp ứng trong lúc auth bị giữ bằng event. Dùng sự kiện có điều khiển thay vì sleep dài hoặc nới timeout.
- `scripts/verify.sh` xanh; log và exit code thật. Từ review 1, worker chạy test liên quan và analyze; wrapper `oc-fix.sh` chạy full verify cuối và commit theo workflow. Không lặp full verify đã xanh trên cùng cây mã; worker không tự commit.
- Sau verify xanh, điều phối chạy `flutter build ios --simulator --debug` một lần trên cây mã cuối; báo log/exit. Tác vụ dài chạy nền trong worktree, theo dõi tới kết thúc, không để timeout công cụ hủy giữa chừng. Release/cài thiết bị thật xử lý sau review, gộp bản sửa tài khoản đang có phiên hoạt động để chỉ build Release một lần.
- Báo cáo rõ chưa kiểm chứng kết nối end-to-end trên HP/tài khoản thật nếu không có quyền/công cụ; không dùng test giả làm bằng chứng máy thật.

## Ngoài phạm vi

Không chạy lại 074/086/090, không triển khai 058/083/072/087/088; không logout account, không thay cấu hình provider/server, không đọc secret hoặc toàn hội thoại, không kill/restart bridge hay CLI thật, không xóa cache/database/session. Không build/cài thiết bị thật trong worker; điều phối xử lý sau review.
