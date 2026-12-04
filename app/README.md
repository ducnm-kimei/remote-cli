# Remote CLI

App Flutter quản lý server SSH trên iPhone, iPad và Android. Chạm vào server
để kết nối; mở menu ⋯ để sửa và vuốt sang trái để xoá. Kết nối SSH được giữ
khi quay về danh sách, chỉ đóng khi bấm “Ngắt kết nối”, sửa hoặc xoá server.

## Chạy và kiểm tra

Yêu cầu Flutter 3.47.5 / Dart 3.13.4. iOS dùng Swift Package Manager,
deployment target 17.0; Android yêu cầu API 26 trở lên.

```sh
flutter pub get
flutter run
dart format --output=none --set-exit-if-changed lib test
flutter analyze --no-pub
flutter test --no-pub
flutter build ios --simulator --debug
```

Từ thư mục gốc repo, chạy `scripts/verify.sh` để kiểm tra toàn bộ task.
`pubspec.lock` được lưu trong repo để cố định các phiên bản dependency.

## Lưu trữ

- `SecureStore` bọc `flutter_secure_storage`: Keychain trên iOS và kho mã hoá
  dùng Android Keystore trên Android. Android tắt Auto Backup. Dữ liệu iOS
  không đồng bộ iCloud và chỉ dùng trên thiết bị đã lưu.
- `servers.v1` là JSON array các `ServerProfile`, không chứa secret.
- `server.<id>.secret` chứa JSON riêng với `password` hoặc
  `privateKey` và `passphrase` tuỳ chọn.
- Sửa với secret trống giữ nguyên secret cũ. Đổi kiểu xác thực cần secret mới.
  Muốn đổi cụm mật khẩu của private key thì dán lại key cùng cụm mật khẩu mới.
- Repository là `AsyncNotifier`, tuần tự hoá các lần ghi và khôi phục secret
  khi ghi danh sách thất bại. UI chỉ cập nhật sau khi lưu thành công.

Test dùng `FakeSecureStore` trong bộ nhớ và các giá trị giả như
`test-password`; private key trong fixture không phải key hợp lệ để kết nối.

## SSH và bootstrap opencode

- Lần đầu hiện dialog xác nhận fingerprint `SHA256:<base64>` của host key.
  Fingerprint được lưu vào profile sau khi đồng ý; key thay đổi sẽ chặn kết nối.
  Nút “Quên host key” trong form sửa xoá pin và yêu cầu xác nhận lại lần tới.
- Tìm binary qua login shell, shell tương tác (chỉ đọc giữa các marker), rồi
  các đường dẫn phổ biến. Chưa có opencode sẽ báo lỗi.
- Kiểm tra `/global/health`; nếu cần, chạy `opencode serve` bằng `nohup` ở
  `127.0.0.1:4096` và đợi tối đa 15 giây. Log ở
  `~/.local/state/remote-cli/opencode.log` trên server.
- Tunnel chỉ bind `127.0.0.1` với cổng local ngẫu nhiên. `OpencodeClient`
  dùng `dart:io` để đọc health và version qua tunnel, timeout 5 giây.
- `ConnectionManager` giữ SSH/tunnel độc lập cho từng server. Các lớp SSH,
  bootstrap và HTTP không phụ thuộc Flutter UI; `ServerSecret` là model Dart
  thuần (được export lại từ repository để tương thích code hiện có).

### Smoke test với SSH thật

Chạy riêng trong `app/`, không thuộc `flutter test`:

```sh
RC_SSH_HOST=localhost RC_SSH_PORT=22 RC_SSH_USER="$USER" \
  RC_SSH_KEY="$HOME/.ssh/remote_cli_test_ed25519" \
  dart run tool/ssh_smoke.dart
```

`RC_SSH_KEY` là đường dẫn private key không có passphrase. Smoke test in các
bước, fingerprint và version, chấp nhận host key chỉ cho lần chạy này rồi
đóng tunnel/SSH. Script dùng cùng `lib/core/` với app và giữ nguyên tiến trình
opencode đang chạy trên server.

## Chat trong lane

- Chạm lane để mở chat; iPad từ 900 pt giữ danh sách bên trái và chat bên phải.
- Chat tải tối đa 100 tin gần nhất, dùng chung một SSE `/global/event` với danh
  sách lane trên mỗi server, lọc theo session. Reconnect và khi agent về idle sẽ
  tải lại lịch sử, trạng thái và các yêu cầu chờ để bù sự kiện bị lỡ.
- Tin gửi xuất hiện ngay; nếu HTTP thất bại, bấm **Gửi lại** dưới tin. Bản nháp,
  model và agent được giữ riêng theo server/lane trong bộ nhớ khi chuyển màn hình.
- Menu model/agent áp dụng cho lượt tiếp theo; mặc định theo assistant gần nhất,
  sau đó theo cấu hình server. Agent `subagent` và agent ẩn không có trong menu.
- Markdown/code có cuộn ngang và sao chép. Tool mở rộng input/output, tối đa
  200 dòng (hoặc 40.000 ký tự) trước khi bấm **Xem thêm**; metadata diff của
  edit/write/patch hiển thị dòng thêm/xoá. Suy nghĩ thu gọn, step-finish ẩn.
- Thẻ quyền/câu hỏi ghim trên ô nhập; yêu cầu đến trước ở dưới cùng. Một chạm
  quyền hoặc đáp án đơn gửi ngay. Câu hỏi nhiều lựa chọn/nhiều câu chỉ gửi khi
  mỗi câu có đáp án và bấm **Gửi**. **Khác…** gửi văn bản như một nhãn; **Bỏ qua**
  từ chối câu hỏi. Thẻ giữ trạng thái đang gửi đến khi SSE xác nhận; lỗi cho thử lại.
- Khi agent chạy, **Dừng** gọi abort. Nhập thêm văn bản sẽ hiện nút gửi bên cạnh
  Dừng để vẫn có thể nhắn trong lúc chờ duyệt. Tin mới tự cuộn khi đang ở cuối;
  nếu đang đọc phía trên, bấm **↓ Tin mới** để về cuối.
- Markdown dùng `flutter_markdown_plus`, gói thay thế được pub.dev chỉ định cho
  `flutter_markdown` đã ngừng hỗ trợ; không thêm dependency trực tiếp nào khác.

### Smoke chat thật

```sh
RC_SSH_HOST=localhost RC_SSH_PORT=22 RC_SSH_USER="$USER" \
  RC_SSH_KEY="$HOME/.ssh/remote_cli_test_ed25519" \
  RC_SMOKE_DIRECTORY="/Users/nguyenduc/Workspace/remote-cli/.worktrees/005" \
  dart run tool/chat_smoke.dart
```

`RC_SMOKE_DIRECTORY` tuỳ chọn: SSH localhost mặc định dùng worktree chứa script;
server khác ưu tiên project chứa thư mục hiện tại, hoặc project có sẵn. Script tạo riêng `smoke-chat-<timestamp>`, gửi
`Chỉ trả lời đúng một từ: pong`, chờ idle qua SSE tối đa 90 giây, kiểm tra cả nội
dung stream và lịch sử chứa `pong`, rồi xoá đúng session đó. Nếu lỗi, script dừng
và dọn session của nó trước khi đóng SSH/tunnel. Không dừng server ở cổng 4096.
Đặt `RC_CHAT_SMOKE_TRACE=1` để in loại sự kiện và tên field, không in payload.

## Thông báo và giữ kết nối nền (task 006)

- Nút ⚙ ở danh sách server mở **Cài đặt**: bật/tắt lane mới, hoàn tất, xin quyền,
  câu hỏi và lỗi. Có mặc định chung và tuỳ chỉnh từng server. Công tắc giữ kết
  nối nền mặc định tắt; chỉ chạy khi bật và có ít nhất một server ready.
- `settings.v1` lưu các lựa chọn và việc đã xin quyền thông báo trong secure store.
  App chỉ xin quyền thông báo khi server đầu tiên ready. Khi foreground, chỉ hiện
  banner 4 giây; đang xem đúng lane thì không hiện. `created` và `idle` dùng chung
  giới hạn một thông báo mỗi lane/server trong 10 giây. Quyền, câu hỏi và lỗi bỏ qua
  giới hạn này. Mọi server ready đều có SSE, kể cả chưa mở danh sách lane của nó.
- Payload hệ thống chỉ gồm `{serverId, sessionId}`. Chạm mở lane qua màn hình kết
  nối nếu cần; khi mở app từ thông báo cũng khôi phục đúng đường dẫn.
- Ba action quyền gửi `reject`, `once`, `always`. Câu hỏi một câu, chọn đơn và tối
  đa ba lựa chọn có action theo nhãn. Các câu hỏi còn lại mở lane khi chạm thông báo.
  iOS dùng action không foreground; isolate nền chuyển sang port
  `rc.notification.actions`. Không có port thì lưu `pending_actions.v1` vào Keychain,
  kết nối lại khi app mở và gửi hàng đợi. HTTP 404 bỏ yêu cầu đã hết hạn; lỗi khác
  giữ để thử lại và báo “Không gửi được — mở app để trả lời”. Thành công gỡ thông báo.
- iOS xin When In Use qua geolocator, sau đó xin Always qua cầu nối Core Location.
  Stream dùng reduced accuracy, distance filter 1 km, không tự pause và bật chỉ báo
  nền. Mọi giá trị vị trí đều được bỏ qua, không lưu/gửi/hiển thị. Chỉ khai báo
  background mode `location`. Android dùng foreground service `dataSync`, wake/Wi-Fi
  lock và thông báo cố định với số server ready; tắt khi không còn kết nối.
- iOS dùng cầu nối để đăng ký category theo từng request/nhãn, giữ category của các
  thông báo còn hiện khi app khởi động lại. Android cấu hình compile SDK 37 và Java
  desugaring theo yêu cầu của plugin. Máy thực thi task không có Android SDK nên
  phần Android chưa build hoặc chạy trên thiết bị.

### Smoke thông báo thật

```sh
RC_SSH_HOST=localhost RC_SSH_PORT=22 RC_SSH_USER="$USER" \
  RC_SSH_KEY="$HOME/.ssh/remote_cli_test_ed25519" \
  dart run tool/notify_smoke.dart
```

Script Dart thuần, không UI/plugin thông báo; tạo `smoke-notify-<timestamp>`, chờ
qua giới hạn 10 giây, gửi `Chỉ trả lời: ok`, áp dụng cùng reducer/policy trên SSE,
đọc preview từ messages, rồi xoá đúng session đó. `RC_SMOKE_DIRECTORY` tuỳ chọn;
localhost mặc định dùng worktree chứa script. Không thao tác các request/session
khác và không dừng opencode ở cổng 4096.

Output lần chạy thật của task 006:

```text
NotificationIntent(created, smoke-notify, ses_dc05d0700ffekgG7lhUyPXazRX, 🆕 001, Lane mới: smoke-notify-1796363973482)
NotificationIntent(idle, smoke-notify, ses_dc05d0700ffekgG7lhUyPXazRX, ✅ smoke-notify-1796363973482, ok)
Đã xoá session smoke.
NOTIFY SMOKE: OK (created + idle)
Đã đóng tunnel và SSH.
```

### Kiểm tra tay trên iPhone thật

1. Cài bản ký lên iPhone. Mở app lần đầu: chưa được hỏi quyền thông báo. Kết nối
   server đầu tiên, cấp quyền thông báo; nối thêm server và xác nhận không hỏi lại.
2. Mở ⚙, bật **Giữ kết nối khi chạy nền**. Chọn **Khi dùng ứng dụng**, sau đó
   **Luôn luôn**. Nếu từ chối, kiểm tra hướng dẫn và nút mở Cài đặt → Remote CLI →
   Vị trí → Luôn luôn. Bật lại công tắc/quay lại app; xác nhận có chỉ báo định vị nền.
3. Kết nối hai server. Ở danh sách server hoặc đang xem server A, khoá máy khoảng
   30 phút. Từ terminal tạo lane thử ở project của server B, gửi prompt sau hơn
   10 giây; kiểm tra lần lượt thông báo lane mới và hoàn tất với preview `ok`.
   Lặp lại với server A/project khác để kiểm tra mọi server/lane.
4. Trong các lane thử riêng, tạo lần lượt request quyền bash/edit/external_directory,
   câu hỏi và một lỗi có chủ đích. Kiểm tra mô tả/lệnh/đường dẫn, câu hỏi và thông
   điệp lỗi; thông báo cùng lane được gom chung. Không dùng hai lane demo đang chờ.
5. Nhấn giữ thông báo quyền và thử đủ **Từ chối / Lần này / Luôn cho phép** trên ba
   request riêng. Mỗi chạm phải gửi ngay, không mở giao diện app, thông báo tự gỡ và
   agent tiếp tục theo đáp án. Với câu hỏi chọn đơn ≤ 3 nhãn, thử chạm nhãn; câu hỏi
   nhiều câu/nhiều lựa chọn/> 3 nhãn chỉ mở lane, không có nút trả lời nhanh.
6. Chạm thân thông báo từ cả hai server, kể cả khi app chưa chạy: đúng server/lane
   được mở, thấy tiến trình kết nối nếu cần. Khi foreground kiểm tra banner tự ẩn
   sau 4 giây, chạm mở lane; đang mở chính lane đó không có banner/thông báo hệ thống.
7. Sau khi có thông báo request của lane thử, đóng app rồi chạm action: khi mở lại,
   hành động đã lưu được gửi sau kết nối. Với request thử đã hết hạn, kiểm tra báo
   nhẹ và hàng đợi được bỏ; với lỗi kết nối, kiểm tra thông báo lỗi và thử lại.
8. Tắt từng loại thông báo và thử lại; khởi động lại app để kiểm tra lưu cài đặt.
   Tắt giữ nền hoặc ngắt hết server, xác nhận chỉ báo nền dừng.

Đã kiểm tra tự động bằng unit/widget tests, SSH smoke thật và build iOS simulator.
Khả năng nhận thông báo khi khoá máy lâu và action trên màn hình khoá cần kiểm tra
trên iPhone thật. iOS vẫn có thể huỷ process (vuốt tắt/thiếu RAM); MVP không có APNs.
