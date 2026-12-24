# Task 167 — quyền tự duyệt ở server

## Kết quả điều tra và giới hạn bằng chứng

Điều tra chỉ đọc mã trong worktree trước khi sửa. Không đọc dữ liệu hội thoại,
secret, checkout chính hoặc cấu hình SSH ngoài worktree. Không có kết nối HP hay
ID native của phiên gặp lỗi trong dữ liệu được cung cấp tại worktree. Vì vậy:

- Chưa xác minh phiên trên HP được tạo từ terminal hay app. Nội dung prompt/model
  không chứng minh nguồn tạo phiên. Codex chỉ nhận request ở đây khi có runtime
  bridge đang busy, đúng thread/turn và đã loaded; phiên terminal có thể được
  attach/resume vào bridge sau khi tạo.
- Chưa biết version/script SHA của daemon HP, hoặc giá trị bảng
  `session_automation` của phiên đó. Version trong nguồn worktree là `1.5.4`;
  đây **không phải** bằng chứng HP đang chạy bản này. Khi đối chiếu triển khai,
  phải lấy cả `version` và `scriptSha256` từ `/info`.
- Không thể kết luận cờ trên HP chỉ bật ở app hay đã lưu ở bridge. Cần GET
  `/sessions/codex:cdx:<native-id>/automation` bằng kết nối được xác thực và đối
  chiếu `sessionId=codex:<native-id>`, `autoAccess`, nguồn cờ và cha.
- Chuỗi lỗi trong ảnh là giá trị fallback của `SessionAutomationState.explain`
  cũ khi không có entry `reasons[id]`. Nó không phải kết quả tra SQLite trên HP.
  Đặc biệt, khi bridge nhận quyền quản lý thì `_process` cũ không POST từ app;
  `_blockReason` trả null cho một yêu cầu app cho là được phép; `explain` vẫn
  có thể hiện câu “không tìm thấy bộ tự duyệt”. Vì vậy câu đó không đủ để kết
  luận controller thiếu hoặc bridge mất cờ.

Nguyên nhân kiến trúc chứng minh được: tồn tại hai nơi quyết định quyền; OpenCode
không qua `automation_allows`; app có fallback duyệt khi đồng bộ bridge lỗi;
bridge bỏ qua kết quả phân tích credentials/unsafe/shellSyntax, Dart cũng chỉ
chặn question/deny. Cache đã xác nhận trên app còn có thể ghi đè trạng thái
bridge mặc định hoặc kế thừa. Thay đổi này loại bỏ các đường đó.

## Bảng bốn CLI

| CLI | Nhận yêu cầu | Cờ/khoá bền vững | Phân loại | Trả lời tự động | Thẻ/thông báo và ghi nhận |
| --- | --- | --- | --- | --- | --- |
| Claude | MCP `approve`, runtime bridge đang busy | `claude:<account>:<native-id>` qua `relation_key` | `automation_reason` chung | Trả `behavior=allow` cho invocation hiện tại; sweep qua `_resolve(once)` | Không emit `permission.requested` nếu duyệt ngay; audit `permission.automated` chỉ có nhãn |
| OpenCode | Worker bridge đọc SSE `/global/event`, nhận `permission.asked`; native server vẫn giữ quyền thủ công | `opencode:<native-id>`; API automation chấp nhận cả `ses_…` và prefix rõ backend | `automation_reason` chung | Worker POST `/permission/{id}/reply?directory=…` `{reply: once}` ngay khi nhận event; v2 sweep giữ fallback cũ | App tạm ẩn event native trong khi bridge xử lý; chỉ bridge trả handled hoặc lý do hỏi tay; audit gửi riêng vào hub |
| Codex | JSON-RPC `item/*/requestApproval` trên app-server, kiểm tra thread/turn/ownership | `codex:<native-id>`; `cdx:…` và `codex:cdx:…` cùng khoá | Chung, cộng điều kiện native `requiresManualApproval` đã có | `decision=accept` cho yêu cầu một lần; sweep qua `_resolve(once)` | Không emit requested/waiting nếu duyệt ngay; frame đã trả lời được chống lặp theo turn; audit không có command |
| Antigravity | ACP `session/request_permission`, session và lựa chọn native | `antigravity:agy:<id>` — giữ cùng khoá ledger quan hệ | Chung; phải có option `allow_once` | Chọn đúng option allow_once; sweep dùng cùng option map | Không emit requested nếu duyệt ngay; thiếu once vẫn thủ công và có lý do |

Cả bốn tra `session_automation` trong SQLite của bridge. Cờ unset đi theo
`session_links.tree_parent`, có chống vòng lặp; false tường minh chặn kế thừa.
Không tra cờ theo directory/project. Cờ được phép đặt trước khi có runtime/chat.
Session mới và terminal session dùng cùng khoá native, không cần mở chat để duyệt.

## Một nguồn quyết định

Bộ phân tích shell duy nhất còn ở bridge. Dart không còn parser hay hàm
`shouldAutoApprove`, không còn POST tự duyệt hoặc nhật ký reserve trước POST.
`permission_automation_policy.dart` chỉ giữ nội dung nhắc Auto merge và nhãn câu
hỏi; Auto merge trong prompt không phải quyền duyệt công cụ.

Bridge trả `automationReason` ngoài `input` để không đổi schema đầu vào công cụ.
Adapter chỉ đưa lý do này vào metadata hiển thị. Với yêu cầu native không có lý
do, app gọi `/automation/evaluate` để lấy lý do; không dùng câu trả lời để duyệt.
Thiếu API/bridge cũ/lỗi mạng thì hiện lý do về khả năng hỗ trợ và giữ duyệt tay.

Question, deny, đăng nhập/mật khẩu, lệnh thiếu nội dung, cú pháp không phân tích
an toàn và yêu cầu native đánh dấu thủ công đều giữ hỏi. Merge vẫn cần Auto merge;
lệnh vừa merge vừa truy cập cần thêm Auto access. Shell parser vẫn không thực thi
shell. Bộ vector 047 cũ được giữ ở `permission_automation_cases.json` và test bridge;
app gửi nguyên chuỗi heredoc, substitution, eval, read cho cùng API này.

App gửi thay đổi cờ trước khi ghi cache thiết bị; chỉ intent chưa xác nhận được
đồng bộ lại sau reconnect. Cache đã xác nhận không ghi đè bridge. Lỗi ghi cache
không rollback quyết định đã được server lưu. Sự kiện `automation.updated` cập
nhật lại cả các controller con đang theo cha. Đăng ký audit OpenCode được thay
khi đổi kết nối bridge. App cũ có thể không hiểu audit mới nhưng vẫn nhận resolved
cho thẻ có sẵn; endpoint reply kiểm tra pending dưới lock nên không trả native
hai lần nếu client cũ và sweep cùng trả lời.

## OpenCode: SSE thay hook chết, không đưa credential vào plugin

Bridge có worker SSE độc lập với reaper, khởi động cùng daemon; không cần app mở
chat hoặc OpenCode nạp lại plugin. Worker đọc `/global/event`, envelope
`{directory, payload: {type, properties}}`, xử lý `permission.asked` và POST ngay
`/permission/{requestID}/reply?directory=…` với `{reply: "once"}`. Khi SSE phát
`server.connected`, worker quét quyền bị lỡ; reaper và đổi cờ cũng quét. Cả ba
đường và trường hợp app nhận event trước đều dùng `process_opencode_permission`.
SQLite giữ reservation trước POST và completion sau POST thành công. Các luồng
đồng thời không gửi hai lần. POST timeout/không rõ kết quả giữ hỏi tay với lý do
thật, không tự gửi lại sau restart. Capability gắn với worker, không còn gắn với
việc cài plugin thành công.

App không phân loại hoặc POST reply tự động. Khi nhận event native, app tạm giữ
request ở trạng thái reserved và gọi `/automation/evaluate` kèm `requestID`,
`directory`, session và tool/input. Bridge thực hiện trả lời native nếu được phép,
hoặc trả `handled=false` và lý do. App chỉ gỡ chờ khi có kết quả server; API cũ/lỗi
mạng mở lại duyệt tay. Notification gateway đợi cùng future qua `settled`, nên
không phát banner/thông báo trong lúc chờ. Test widget kiểm tra không có thẻ hay
đếm chờ trước và sau kết quả handled; kết quả manual hiện lý do thật. Test gateway
kiểm tra hai kết quả này và không gửi reply từ thiết bị.

Plugin chỉ còn `shell.env` để truyền quan hệ cha/con; không gọi bridge và không
đọc credential. Không còn endpoint ghi audit từ plugin `/automation/record`.
File `remote-cli-automation.json` không được tạo nữa; cài đè plugin managed cũng
xoá file cũ, không chờ bridge dừng bình thường. Source plugin không chứa fetch,
authorization hoặc đường đọc config bridge.

Sweep phân vùng directory: lấy metadata mọi session (kể cả con/worktree) qua
`/experimental/session` có phân trang, cộng metadata native cũ và context SSE lưu
bền trong SQLite. Ghi quan hệ cha/con trước khi tra cờ, rồi GET `/permission` và
POST reply với **cùng directory**. Session tắt cờ trong cùng directory không được
duyệt. Context SSE giúp bản server cũ thiếu global session API; directory chưa
được biết bởi bất kỳ nguồn discovery nào vẫn là giới hạn. URL native từ
`RC_OPENCODE_URL` (mặc định loopback 4096); không thay config/auth server. Server
native yêu cầu auth riêng vẫn cần cấu hình transport tương ứng.

### Bằng chứng OpenCode cài thật và phần bị chặn

- Lệnh `opencode --version` chạy trong lượt sửa này trả `1.19.6`.
- Review cung cấp kết quả kiểm binary máy đích: 0 lần gọi
  `trigger("permission.ask")`, 4 lần `shell.env`. Đây là bằng chứng do reviewer
  cung cấp, không phải phép đo mới của agent. Không dùng fake hook làm bằng chứng
  runtime nữa.
- `PLAN.md` mục 3 ghi `/doc` đã được kiểm trên 1.19.6: SSE `/global/event`, sự kiện
  `permission.asked`/`permission.replied`, GET `/permission`, POST
  `/permission/{requestID}/reply` với `reply=once|always|reject`. Client v1 đang dùng
  chính các tên này và truyền `directory` trên GET/POST. Đây là bằng chứng có sẵn
  trong worktree, **chưa phải xác minh trực tiếp lại trong lượt này**.
- Đã thử GET `/global/health` và `/doc` ở `127.0.0.1:4096` bằng urllib. Sandbox trả
  `[Errno 1] Operation not permitted` ở socket connect. Yêu cầu chạy ngoài sandbox
  bị hệ thống từ chối (`approval request failed`). Không đọc binary/config ngoài
  worktree để lách hạn chế; chưa lấy được OpenAPI hoặc SSE trực tiếp từ server.

Vì vậy phần nghiệm thu runtime vẫn chưa hoàn tất: người điều phối cần lấy `/doc`
và bắt SSE trên OpenCode 1.19.6 thật, đối chiếu envelope/event/endpoint trên, rồi
bật cờ và kiểm POST once ngay khi tạo quyền ở hai directory. Không được coi các
test fake bên dưới là thay thế bằng chứng cài thật.

## Ranh giới lệnh sau review

- Tên tool chứa `login`/`credential` không đủ để hỏi tay. Ví dụ
  `mcp__auth__login_status`, `mcp__github__get_credential_info` vẫn tự duyệt khi
  Auto access bật. Chỉ action đăng nhập thực sự (`login`, `authenticate`, v.v.)
  hoặc metadata `requiresLogin`/`requiresSecret` và nhập bí mật mới giữ hỏi tay.
- `while true; do ls` thiếu `done`, `cat <(ls)`, nhiều process substitution và
  redirect tới substitution giữ hành vi tự duyệt như main khi Auto access bật.
  Nội dung bên trong vẫn được phân tích: merge cần Auto merge; nhập bí mật hỏi tay.
- **Khác hành vi cũ:** dynamic `eval` (`eval "$X"`) và `read -s` giữ hỏi tay theo
  review. Không khôi phục tự duyệt hai trường hợp này.

## Kiểm tra trong lượt sửa review

- `python3 -m unittest discover -s bridge/tests -p test_automation_server.py`:
  19 test xanh, gồm vector 047, bốn backend, event SSE xử lý ngay không reaper,
  race app/SSE chỉ một POST, reconnect, v1/v2, hai directory và child worktree,
  restart, login/status, xoá credential cũ và loop/process substitution.
- Probe chỉ đọc cho OpenCode cài thật được thêm tại
  `bridge/tests/test_opencode_permission_contract.py`. Lệnh:
  `RC_TEST_OPENCODE_URL=http://127.0.0.1:4096 python3 -m unittest discover -s bridge/tests -p test_opencode_permission_contract.py`.
  Probe đối chiếu version, OpenAPI quyền/directory và envelope SSE thực tế;
  trong lượt này lỗi tại connect `/global/health` vì sandbox, chưa tới các assert
  contract. Không đặt biến môi trường thì test chủ động skip để không phụ thuộc
  máy chạy test có daemon OpenCode.
- `test_automation.py`: 11 test tích hợp lỗi ở setup do sandbox cấm bind Unix
  socket; test vector thuần xanh. `test_session_env.py`: 9 test thuần xanh,
  5 test tích hợp lỗi cùng nguyên nhân. Các yêu cầu chạy ngoài sandbox bị hệ thống
  từ chối; không coi hai file tích hợp này là xanh.
- `flutter analyze` và test Flutter liên quan: wrapper bị chặn ghi
  `/opt/homebrew/share/flutter/bin/cache/engine.stamp.tmp.*`/`engine.realm`.
  Yêu cầu chạy ngoài sandbox bị từ chối. Test app chưa được thực thi.
- `dart format` qua wrapper cũng bị chặn SDK cache. Chạy formatter bằng Dart
  runtime đã có sẵn (chỉ ghi file trong worktree) thành công cho các file vừa sửa.
- Không chạy `scripts/verify.sh`, build, commit, push hoặc triển khai HP.

Còn cần chạy Flutter analyze/test và test bridge tích hợp ở môi trường cho phép;
kiểm tra runtime OpenCode thật nêu trên; xác nhận provenance, version/SHA và cờ
đúng khoá của phiên Codex HP rồi kiểm bốn yêu cầu đọc không hiện thẻ/thông báo.
