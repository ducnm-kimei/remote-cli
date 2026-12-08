# 091 — Tải tài khoản và metadata bridge

## Bằng chứng và giới hạn

Kiểm tra trong worktree task 091, xuất phát từ `ee0bd71`, đối chiếu
`86c2feb`. Chỉ dùng HOME/state/CLI tổng hợp và HTTP loopback. Không kết nối
HP/Mac từ xa, gọi model, đọc tài khoản/hội thoại thật hoặc thay đổi daemon thật.
401 của lần kiểm tra không credential không chứng minh lỗi mật khẩu.

Ca tái hiện đỏ trước sửa:

- `python3 -m unittest discover -s bridge/tests -p test_account_loading.py`:
  3 test, exit 1. Giữ `claude --version` bằng event khiến
  `/info?auth=false` không trả trong 0,5 giây. Giữ auth khiến health chờ khóa
  chung. Giả lập lỗi quét session khiến `/accounts?refresh=1` trả 500.
- `flutter test --no-pub test/features/servers/account_loading_retry_test.dart`:
  2 test, exit 1. Bootstrap lỗi lần đầu; bấm retry ở Connect và bộ chọn
  tài khoản vẫn chỉ có 1 lần mở transport thay vì 2.

Đường gọi gây lỗi: `Bridge.info` chạy version/auth/profile đồng bộ trong
`Bridge.lock`; `Bridge.list_accounts(refresh=True)` gọi
`refresh_snapshot` rồi `info`, kéo theo Antigravity và native-child discovery.
Thay đổi `86c2feb..ee0bd71` thêm native-child discovery vào `_process_signals`,
làm đường refresh này phụ thuộc thêm quét cây/ghi ledger SQLite. Chưa có dữ liệu
máy thật để kết luận nhánh nào đã gây lỗi trên HP hoặc thời gian cụ thể của nó.

`RcBridgeClient.info()` trong bản xuất phát đã mặc định `auth=false`.
Vì vậy không quy lỗi bootstrap cho auth query của `connect()`; chính version/
capability discovery và khóa chung vẫn có thể chặn query này. `probeHealth()`
được sửa để cũng gửi rõ `auth=false`.

## Hành vi sau sửa

- Health trả metadata/capability hiện có ngay; discovery phiên bản/Antigravity
  chạy trong pool có giới hạn. Không giữ khóa SQLite/session khi chờ probe.
- Metadata có `discoveryPending` để phân biệt capability chưa xác minh. App
  dùng adapter Claude ngay và tải lại capability Antigravity bằng timer được
  dọn khi provider dispose, trên cùng transport. Với Antigravity chưa có adapter,
  chỉ bật sau khi discovery hoàn tất. Adapter đã hoạt động giữ capability được
  xác minh trong lúc refresh; kết quả mới đã xác minh thay thế capability cũ.
- `/accounts` chỉ lấy metadata và auth Claude, dùng tổng ngân sách chờ probe
  1 giây cho cả danh sách. Không quét session, archive hoặc gọi Antigravity.
  Không đổi timeout HTTP 10 giây hay timeout CLI đang có.
- Probe còn chạy trả `loggedIn: null`, `authState: unknown`,
  `authReason: checking`. Kết quả lỗi/không xác minh được có lý do riêng;
  không chuyển thành logged-out. `/accounts?auth=false` chỉ đọc cache,
  không khởi chạy auth kể cả khi kèm `refresh=1`.
- Cache riêng theo tài khoản/signature; refresh đồng thời dùng chung future.
  Có tối đa 4 worker Claude (kể cả discovery phiên bản) và 1 worker backend
  khác. Refresh kết quả xác minh vừa hoàn tất được gộp trong 250 ms;
  kết quả auth hợp lệ hoàn tất sau HTTP deadline được giữ để client nhận ở lần
  refresh tiếp theo trước khi chạy probe mới, trong thời hạn cache 30 giây.
  Health không auth không tiêu thụ kết quả đó. Kết quả unknown được phép kiểm
  tra lại ngay. Thay đổi tài khoản vô hiệu hóa kết quả đang chạy; đổi signature
  loại kết quả của credential cũ.
- Đóng bridge hủy probe còn xếp hàng, đợi worker đang chạy theo deadline CLI
  trước khi đóng SQLite. HTTP timeout không sinh thêm worker cho cùng probe.
- Connect/bộ chọn phân biệt lỗi chuẩn bị bridge với GET accounts. Retry của
  provider con khởi tạo lại transport đã lỗi; lỗi GET accounts giữ transport
  khỏe. Unknown hiện lý do và nút kiểm tra lại; lựa chọn B không chuyển sang A.

## Kiểm tra

Test hồi quy mở rộng gồm cold/warm, 6 tài khoản, hidden/limit/selected ID,
refresh đồng thời, unknown rồi kiểm tra lại, vô hiệu hóa khi probe chưa xong,
close trong lúc probe chạy, health/session/permission khi auth bị giữ, quét
session chậm và bảo vệ cây chưa xác minh. Một CLI subprocess thật trong fixture
chờ handshake TCP có điều khiển để chứng minh HTTP trả trước khi auth kết thúc
và refresh không sinh CLI trùng. Không dùng sleep dài.

Test Dart dùng bootstrap HTTP loopback qua client/provider thật, lỗi transport
rồi retry từ hai UI, lỗi GET accounts giữ tunnel, unknown rồi xác minh lại,
và giữ nguyên ID đã chọn. Các assertion Antigravity cũ về kết quả auth/capability
hoàn tất chờ trạng thái discovery hoàn tất; không bỏ assertion hoặc nới timeout.

Full verify lần đầu: Flutter 1.544 pass, 2 skip; Python 346 test, 4 skip,
2 lỗi capability ảnh Antigravity, `VERIFY: FAIL`, exit 1. Hai test đọc health
trước khi discovery hoàn tất. Đã bổ sung hợp đồng pending và test provider đỏ
chứng minh adapter dùng capability tạm thời, rồi sửa việc tự cập nhật capability
trên cùng tunnel. Test ảnh vẫn giữ nguyên toàn bộ assertion ảnh/quyền, chờ
đúng giai đoạn discovery xong. Kiểm tra liên quan sau sửa: 14 Python test và
12 Dart test xanh; analyze không có issue.

## Kết quả trước review 1 (lịch sử)

Các kết quả dưới đây thuộc lượt triển khai trước review 1, không xác nhận gate
cho thay đổi review 1 hiện tại.

- Full verify lần hai, sau khi sửa lỗi lần đầu: `VERIFY: OK`, exit **0**.
  Format 355 file không đổi; analyze không có issue. Flutter **1.545 pass,
  2 skip**. Python **346 test, 4 skip**, không lỗi, chạy trong 487,278 giây.
- `flutter build ios --simulator --debug`: chạy đúng một lần sau verify xanh,
  exit **0**; Xcode hoàn tất sau **84,1 giây**, tạo
  `app/build/ios/iphonesimulator/Runner.app`.
- `git diff --check` xanh; không có thay đổi file ngoài phạm vi; không commit.

Log và exit code cục bộ trong worktree, không đưa vào commit:

- `app/.dart_tool/task-091-verify.log`, `task-091-verify.exit`: lần đầu exit 1.
- `app/.dart_tool/task-091-verify-2.log`, `task-091-verify-2.exit`: lần cuối exit 0.
- `app/.dart_tool/task-091-ios-simulator.log`, `task-091-ios-simulator.exit`: build exit 0.

Chưa kiểm chứng kết nối end-to-end trên HP/Mac hoặc tài khoản thật. Kết quả
fixture không được coi là bằng chứng đã sửa thành công trên máy thật.

## Review 1 — tiếp tục từ checkpoint `c8a3c2d`

Bàn giao ghi wrapper review 1 exit 0 nhưng `verify.status=fail`; lỗi Dart là
`unchecked_use_of_nullable_value` khi closure truy cập `confirmationLiveKind`
trên biến `BridgeSessionClient?` có thể gán lại. Closure hiện giữ một biến final
đã kiểm tra khác null. Analyze và test Dart sau sửa đều exit 0.

Đã hoàn tất các ca còn thiếu của cùng review 1:

- `bridge_discovery_budget_test.dart`: dùng clock điều khiển để chứng minh
  ngân sách 60 ms trong fixture được giữ qua timer, invalidate giữa lượt và
  invalidate sau deadline. Bao phủ metadata pending, HTTP lỗi và request bị
  giữ; request đang chạy được dùng chung và polling tự dừng. Retry chủ động mở
  ngân sách mới trên cùng tunnel. Ngân sách production vẫn là 35 giây.
- Backend disabled không xuất hiện trong clients/pending và không gây polling.
  Adapter Claude giữ nguyên instance trong lúc backend khác chưa xong. Một
  adapter Antigravity đã hỗ trợ ảnh tiếp tục giữ ảnh qua warm discovery pending;
  kết quả discovery xác minh không hỗ trợ ảnh mới thay adapter. Tắt Antigravity
  sau đó loại adapter khỏi kết quả mà không thay tunnel.
- `test_images.py`: chạy warm discovery qua `/info?auth=false`, giữ riêng
  version/help/ACP bằng event và kiểm tra payload HTTP vẫn giữ capability ảnh.
  Một initialize live mới hơn báo không hỗ trợ ảnh phải có hiệu lực ngay cả
  khi probe cũ chưa trả; kết quả probe cũ không được ghi đè initialize mới.
- `claude_account_creation_test.dart`: cả sheet tạo phiên và dialog tạo lane
  chọn B khi A sẵn sàng, chuyển B sang auth unknown, chặn tạo và giữ lựa chọn B.
  Bấm retry sau khi B xác minh thành công phải tạo đúng một phiên bằng
  `POST /sessions` với account B, không tạo trên server khác và lưu đúng ID B.
- Các ca trên đặt `busy=true` để chứng minh tài khoản có session đang chạy vẫn
  tạo thêm phiên khi hợp lệ, đồng thời vẫn chặn unknown, hidden, logged-out,
  limit và ID đã mất. Test quản lý tài khoản vẫn giữ chặn login/logout/hide khi
  busy.
- `test_account_loading.py` giữ ca probe auth hoàn tất giữa hai HTTP request:
  request đầu trả unknown; `/accounts?refresh=1` tiếp theo nhận kết quả đăng
  nhập từ đúng một probe, không khởi động lại thành checking vô hạn. Các ca
  credential thay đổi, close và bảo vệ cây chưa xác minh vẫn được giữ.

Kiểm tra worker dùng helper khóa chung từ root worktree cho mọi lệnh Flutter.
Test tạm chỉ dùng dữ liệu tổng hợp trong worktree. Kết quả Dart cuối: **48 test
xanh**, exit **0**; `analyze --no-pub` không có issue, exit **0**. Formatter đã
chạy trên các file Dart liên quan. Python chạy `test_account_loading.AccountLoadingTest`
và `test_images.AntigravityImageTest`: **19 test xanh** trong 28,329 giây, exit
**0**. `git diff c8a3c2d --check` xanh. Log và exit code hiện tại:

- `.runs/model-switch-20261208-0210/review1-dart-final.log` và `.exit`.
- `.runs/model-switch-20261208-0210/review1-analyze-final.log` và `.exit`.
- `.runs/model-switch-20261208-0210/review1-python-final-2.log` và `.exit`.

Worker lượt này chỉ chạy test liên quan và analyze theo phân công. Full
`scripts/verify.sh` cho diff hiện tại còn chờ wrapper; simulator còn chờ điều
phối sau gate xanh. Không dùng các log verify/build lịch sử phía trên làm gate
cho review 1. Kết nối end-to-end HP/Mac và tài khoản thật vẫn chưa kiểm chứng.

Trong lúc tiếp tục, HEAD được tiến trình khác cập nhật thành `e9ac92d`
(`task 091: continue`), chứa các thay đổi worker đang hoàn thiện. Worker không
chạy commit, reset hay đổi nhánh; checkpoint `c8a3c2d` vẫn là tổ tiên của HEAD.

## File thay đổi

- `bridge/rc_bridge.py`.
- `bridge/tests/test_account_loading.py`, `test_antigravity.py`, `test_images.py`.
- `app/lib/core/bridge/models.dart`, `rc_bridge_client.dart`.
- `app/lib/features/lanes/bridge_connection_provider.dart`, `claude_accounts.dart`,
  `claude_account_picker.dart`, `session_cli_picker.dart`.
- `app/lib/features/servers/cli_login_steps.dart`.
- `app/test/core/bridge/account_bootstrap_test.dart`.
- `app/test/features/lanes/bridge_connection_provider_test.dart`,
  `bridge_discovery_budget_test.dart`, `claude_account_creation_test.dart`.
- `app/test/features/servers/account_loading_retry_test.dart`,
  `claude_account_management_test.dart`.
- `docs/multi-cli/091-account-loading-regression.md`.
