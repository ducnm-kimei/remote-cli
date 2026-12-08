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
  dọn khi provider dispose, trên cùng transport. Chỉ bật adapter Antigravity
  sau khi discovery hoàn tất; không giữ capability tạm thời suốt kết nối.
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
  kết quả unknown được phép kiểm tra lại ngay. Thay đổi tài khoản vô hiệu hóa
  kết quả đang chạy; đổi signature loại kết quả của credential cũ.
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

## Kết quả cuối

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

## File thay đổi

- `bridge/rc_bridge.py`.
- `bridge/tests/test_account_loading.py`, `test_antigravity.py`, `test_images.py`.
- `app/lib/core/bridge/models.dart`, `rc_bridge_client.dart`.
- `app/lib/features/lanes/bridge_connection_provider.dart`, `claude_accounts.dart`,
  `claude_account_picker.dart`.
- `app/lib/features/servers/cli_login_steps.dart`.
- `app/test/core/bridge/account_bootstrap_test.dart`.
- `app/test/features/lanes/bridge_connection_provider_test.dart`.
- `app/test/features/servers/account_loading_retry_test.dart`,
  `claude_account_management_test.dart`.
- `docs/multi-cli/091-account-loading-regression.md`.
