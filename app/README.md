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

## Reconnect và nhiều server (task 007)

Mỗi server có SSH, tunnel, SSE và backoff riêng. SSH ping mỗi 15 giây, mỗi ping
chờ tối đa 10 giây; hai lần thất bại liên tiếp sẽ đóng transport. SSE đóng/lỗi hoặc
không có byte dữ liệu trong 45 giây sẽ chạy lại toàn bộ kết nối. Đổi mạng và trở
lại foreground kiểm tra health ngay; mạng có lại đánh thức lần retry đang chờ.
Backoff là 1/2/5/10/30 giây, jitter ±20%, chặn trần 30 giây và reset sau thành công.
Host key thay đổi, lỗi xác thực hoặc server đã bị xoá sẽ dừng thử tự động và hiện lỗi.

Reconnect dùng tunnel mới và health trước; chỉ bootstrap đầy đủ khi health thất
bại. Client provider phát URL mới cho lanes/chat. Lane snapshot được giữ trong
lúc offline và tải lại sau mỗi kết nối; snapshot diff đi qua `NotificationPolicy`
và chống trùng theo request ID, session ID hoặc thời điểm bắt đầu lượt busy.
Cây widget chat giữ nguyên khi reconnect để giữ vị trí cuộn và bản nháp. Tin gửi
bị gián đoạn hiện **Chưa rõ đã gửi chưa**; chỉ gửi lại khi người dùng bấm **Gửi lại**,
với message ID cũ. Nếu lịch sử mới đã có ID đó, tin được xác nhận thay vì gửi trùng.

Trong Cài đặt, **Tự kết nối các server khi mở app** mặc định bật, chỉ áp dụng cho
server đã từng ready thành công. **Ngắt kết nối** huỷ retry trong lần chạy app đó;
mở app lần sau vẫn theo công tắc tự kết nối. Server list đếm số lane đang chờ
quyền/câu trả lời, một lane có nhiều request chỉ được tính một lần.

`connectivity_plus` được ghim ở **7.0.0** để build với Xcode hiện tại. Bản 7.3.1
dùng `NWPath.isUltraConstrained`, không có trong Apple SDK trên máy này.

### Smoke reconnect thật

```sh
RC_SSH_HOST=localhost RC_SSH_PORT=22 RC_SSH_USER="$USER" \
  RC_SSH_KEY="$HOME/.ssh/remote_cli_test_ed25519" \
  dart run tool/reconnect_smoke.dart --observe-heartbeat
```

Runner gọi `flutter test tool/reconnect_smoke_test.dart` để dùng chính
`ConnectionManager`, `LanesController`, SSH/tunnel/SSE và notification policy của
app; chỉ thay Keychain bằng bộ nhớ. Bỏ `--observe-heartbeat` nếu chỉ cần smoke 3 vòng.
Vòng 1/3 đóng SSH phía client; vòng 2 đóng listener và socket tunnel phía client.
Mỗi vòng tạo session riêng qua `curl` trực tiếp 127.0.0.1:4096 lúc đang reconnect,
kiểm tra snapshot + intent `created` duy nhất, rồi xoá đúng session vừa tạo.

Output thực tế ngày 2026-12-04:

```text
SSH + health + SSE ready: opencode 1.19.6
Heartbeat: observed 65003ms, offsets=[9885, 19891, 29893, 39891, 49892, 59894] ms
Heartbeat intervals: [10006, 10002, 9998, 10001, 10002] ms
Round 1: client SSH closed; curl created smoke-reconnect-1796369119706892 (ses_dc00e8605ffenbahd1hlwwxaJF) while disconnected
Round 1: OK 1164ms; port 63948 → 64335; snapshot contains ses_dc00e8605ffenbahd1hlwwxaJF; intent=created (once)
Round 1: smoke session deleted
Round 2: client tunnel closed; curl created smoke-reconnect-1796369121077442 (ses_dc00e80c0ffevVsoi2Tb47Wbtr) while disconnected
Round 2: OK 1367ms; port 64335 → 64638; snapshot contains ses_dc00e80c0ffevVsoi2Tb47Wbtr; intent=created (once)
Round 2: smoke session deleted
Round 3: client SSH closed; curl created smoke-reconnect-1796369122673172 (ses_dc00e7a83ffeDDKCbjJkcsGicY) while disconnected
Round 3: OK 1455ms; port 64638 → 64939; snapshot contains ses_dc00e7a83ffeDDKCbjJkcsGicY; intent=created (once)
Round 3: smoke session deleted
RECONNECT SMOKE: OK 3/3
```

Đo `/global/event` trong 65 giây cho thấy `server.heartbeat` khoảng 10 giây/lần
(9,998–10,006 giây), phù hợp timeout 45 giây; không cần polling health mỗi 30 giây.
Kiểm tra đổi Wi-Fi ↔ 4G và chạy nền lâu trên iPhone thật vẫn cần thiết cho hành vi
của hệ điều hành; các nhánh mạng/foreground/retry đã có unit và widget test.

## Model & provider (task 010)

Từ menu server chọn **Model & provider**, hoặc chạm thẻ **Đang dùng model miễn phí**
trên danh sách lane. Chọn model mặc định trong các provider đã kết nối; model có cả
hai giá input/output bằng 0 được gắn nhãn **Miễn phí**. Server có model mặc định
thuộc provider chưa kết nối sẽ được đề nghị chuyển sang Zen miễn phí.

- **Đăng nhập tài khoản** giữ nguyên index method từ API, hỗ trợ prompt có điều kiện,
  mã xác thực và chờ tự động tối đa 10 phút. Có thể huỷ chờ hoặc rời màn hình.
  ChatGPT ưu tiên headless và ẩn method browser khi có headless, vì chuyển hướng
  localhost của browser OAuth chưa được xác minh trên iPhone thật. `webview_flutter`
  là dependency được đặc tả cho phép, dùng để mở trang đăng nhập khi dự án chưa có
  `url_launcher`; callback localhost của các provider khác được chuyển qua SSH.
- **Nhập API key** có tìm kiếm catalog, ô bảo mật, thử model rẻ nhất trong session
  tạm và đề nghị đặt mặc định sau khi có phản hồi. Key chỉ gửi thẳng đến API auth
  của opencode qua tunnel.
- **Provider custom (trợ lý AI)** che secret trên thiết bị, hiển thị bản đã che,
  dùng Zen miễn phí và thử model tiếp theo nếu model gặp lỗi/hết hạn mức. Session
  tạm giữ đầy đủ bộ tool, đặt quyền `ask` cho `*`; ứng dụng tự từ chối mọi yêu cầu
  quyền thuộc đúng session tạm và tiếp tục chờ câu trả lời văn bản. System prompt
  yêu cầu chỉ trả lời văn bản, không gọi công cụ. Session được huỷ/xoá khi rời màn
  hình. JSON được điền vào form hồ sơ
  của task 008 để xem/sửa, lấy `/models`, rồi xác nhận áp dụng. API key được khôi
  phục trong ô bảo mật; header chứa cùng key dùng tham chiếu file key trên server.
  Header có tên liên quan đến key/token/authorization/cookie/session/signature,
  giá trị header dạng secret và query `key`/`token` trong base URL đều được che.
  Header và URL dùng secret riêng được khôi phục từ bảng placeholder trong bộ nhớ
  trước khi mở form; placeholder không có trong bảng bị từ chối. `User-Agent`
  thông thường như `opencode/2.4.4` được giữ nguyên. Khi nhờ sửa, toàn bộ cấu hình
  đã sửa trong form và lỗi HTTP đi qua cùng bộ che; bảng còn nhớ API key mới nhập
  cùng các biến thể JSON/URL để che lỗi server và lịch sử hội thoại.
  Việc đổi model mặc định trong onboarding dùng `PATCH /config` sau xác nhận của
  người dùng.
- Nếu mọi model miễn phí đều báo `retry` với `action.reason = free_tier_limit`
  hoặc thông điệp `Free usage exceeded`, trợ lý hiện thông báo hết hạn mức tạm
  thời cùng nút **Đăng nhập ChatGPT/Copilot** và **Nhập API key**. Mỗi lần gặp hạn
  mức, ứng dụng abort/xoá session trước khi thử model tiếp theo.

### Smoke onboarding thật

Trong `app/`, chạy `dart run tool/onboarding_smoke.dart` với server local 4096 đã
chạy sẵn; `RC_OPENCODE_URL` có thể chỉ tới tunnel có sẵn. Để mở tunnel SSH bằng
script, đặt `RC_SSH_HOST`, `RC_SSH_PORT`, `RC_SSH_USER`, `RC_SSH_KEY` như smoke SSH.
Localhost mặc định dùng worktree chứa script; server khác có thể đặt
`RC_SMOKE_DIRECTORY`. Script không cài provider, ghi auth hay đổi model mặc định.
Mọi session thử đều được dọn và cấu hình được so sánh trước/sau kể cả khi lỗi.

Lần chạy thật 04/12/2026 sau Review 3 thành công trên opencode 1.19.6, server 4096,
dùng `deepseek-v4.1-flash-free`. Input có thêm header bí mật giả khác API key.
Script kiểm tra payload ngay trước khi gọi HTTP, kiểm tra JSON trả về giữ header
placeholder, rồi khôi phục đúng giá trị giả trong bộ nhớ. Zen miễn phí dùng session
có quyền `ask` và giữ nguyên bộ tool như bản sửa Review 2.

Trích output từ `dart run tool/onboarding_smoke.dart`:

```text
Provider có OAuth: 7
OpenAI có method headless: true
Input gửi model (đã che):
model_provider = "example-relay"
model = "gpt-example"
[model_providers.example-relay]
name = "Example Relay"
base_url = "https://api.example-relay.test/v1"
wire_api = "responses"
http_headers = { "User-Agent" = "opencode/2.4.4", "x-api-key" = "<SECRET_1>" }
experimental_bearer_token = "<SECRET_2>"

Thử model miễn phí: deepseek-v4.1-flash-free
Model miễn phí trả lời: ok
Model trợ lý: deepseek-v4.1-flash-free
Đã xác nhận payload gửi model chỉ có placeholder cho API key/header.
```

Trợ lý trả về JSON được parser kiểm tra thành công; các trường chính trong output:

```json
{
  "npm": "@ai-sdk/openai",
  "baseURL": "https://api.example-relay.test/v1",
  "headers": {
    "User-Agent": "opencode/2.4.4",
    "x-api-key": "<SECRET_1>",
    "Authorization": "Bearer <SECRET_2>"
  },
  "models": ["gpt-example"],
  "defaultModel": "gpt-example",
  "apiKeyPlaceholder": "<SECRET_2>"
}
```

```text
Đã khôi phục đúng header từ placeholder trong bộ nhớ; không áp dụng lên server.
Cấu hình server và model mặc định trước/sau trùng nhau.
Đã xác nhận dọn session tạm.
ONBOARDING SMOKE: OK
```

Unit/widget test bao phủ header nhạy cảm và header tuỳ biến, query `key`/`token`,
khôi phục các secret độc lập, placeholder lạ, lỗi server có credential được encode,
và luồng sửa form → lỗi kiểm tra → nhờ trợ lý sửa mà prompt/hội thoại chỉ có bản đã che.

### Kiểm tra OAuth trên iPhone thật

1. Cài bản ký lên iPhone, SSH vào server thử và mở **Model & provider → Đăng nhập
   tài khoản → GitHub Copilot**. Chọn GitHub.com hoặc Enterprise, kiểm tra ô URL
   chỉ xuất hiện khi chọn Enterprise.
2. Bấm **Tiếp tục**, sao chép mã thiết bị, mở trang đăng nhập trong ứng dụng và
   hoàn tất uỷ quyền. Quay lại, kiểm tra provider/model mới xuất hiện và dialog đề
   nghị đặt mặc định. Chọn **Để sau** nếu muốn giữ model hiện tại.
3. Lặp lại với **ChatGPT Pro/Plus (headless)**. Kiểm tra nhãn **Khuyên dùng**, mã
   thiết bị/copy và khả năng hoàn tất callback qua SSH. Method browser được ẩn.
4. Bắt đầu lại một lượt thử, bấm **Huỷ**, rồi thử rời màn hình khi đang chờ. Kiểm
   tra spinner dừng và app không báo đăng nhập thành công sau khi đã huỷ.
5. Trong tài khoản/server thử, kiểm tra **Đăng xuất**, đăng nhập lại và đổi model
   mặc định sau khi xác nhận. Các thao tác OAuth thật này cần tài khoản của người dùng.
