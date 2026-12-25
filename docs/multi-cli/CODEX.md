# Codex CLI — khảo sát, thiết lập và tính năng phiên (097–099)

## Mốc đã khảo sát

Khảo sát ngày 2026-12-08 bằng `codex-cli 0.161.0`: `app-server --help`,
`app-server generate-json-schema --help`, `exec --help`, `exec resume --help`,
`resume --help`, `login --help`. Đã thực sự sinh schema, không chạy model,
không mở lịch sử hay đọc thông tin xác thực của máy phát triển:

```sh
CODEX_HOME="$PWD/docs/multi-cli/.codex-survey" codex app-server generate-json-schema \
  --out "$PWD/docs/multi-cli/.codex-survey/schema"
```

SHA-256 của `codex_app_server_protocol.v2.schemas.json` đã sinh:
`62f227e897351f20fe8b8984341512d1cc4ebf42def4487bc65d36fb7c40bba6`.
Mốc 0.174.0 dùng bộ schema đã sinh sẵn từ server thật, SHA-256:
`d60a49a16685d533adca034f43a5782668c1fc67f752fd774482dd5b838adea6`.
Không dùng `--experimental`; help vẫn đánh dấu cả app-server và generator là
experimental. Schema sinh theo binary đang chạy là nguồn cho adapter tiếp theo.

Nguồn chính thức đã đối chiếu ở tag `rust-v0.161.0` của
[openai/codex](https://github.com/openai/codex/tree/rust-v0.161.0):
`README.md`, `codex-rs/cli/src/login.rs`,
`codex-rs/login/src/device_code_auth.rs`, `codex-rs/app-server/README.md`;
[bộ cài standalone](https://chatgpt.com/codex/install.sh).
Các kết luận trạng thái/expiry dưới đây dựa trên source chính thức và fake,
không phải một lần đăng nhập thật.

## Quyết định cho 098/099

Chọn `codex app-server --listen stdio://` do bridge sở hữu, giao thức v2.
Transport là các JSON object từng dòng với `id`, `method`, `params`,
`result`/`error`; phải xử lý cả request từ server và notification.
Thực hiện `initialize` (`clientInfo`, capabilities được hỗ trợ) rồi
`initialized` trước thao tác. `InitializeResponse` có `userAgent`,
`codexHome`, `platformFamily`, `platformOs`; không có số phiên bản protocol
để suy ra khả năng từ một trường không tồn tại.

| Nhu cầu | Giao diện đã thấy trong schema 0.161.0 |
| --- | --- |
| Danh sách phiên (098) | `thread/list`: cursor/limit, cwd, archived, sortKey/sortDirection, sourceKinds; mặc định chỉ nguồn tương tác, cần chỉ định nguồn `exec` nếu muốn gồm phiên headless |
| Lịch sử (098) | `thread/read` metadata, `thread/turns/list`, `thread/items/list` có phân trang; `includeTurns:true` còn có nhưng full history đã bị đánh dấu deprecated với paginated threads |
| Tạo/tiếp tục (098) | `thread/start`, `thread/resume` với native `threadId`; không dùng `--last` vì có thể tiếp tục nhầm phiên; resume không tự gửi prompt |
| Chat (098) | `turn/start`, `turn/interrupt`, notification thread/turn/item và delta; không suy ra kết thúc turn từ một item đơn lẻ |
| Approval (099) | Request `item/commandExecution/requestApproval`, `item/fileChange/requestApproval`, `item/permissions/requestApproval`, và input/elicitation khi adapter có hỗ trợ |
| Trả approval (099) | Trả đúng request id; command/file có `accept`, `acceptForSession`, `decline`, `cancel`; amendment/network policy có kiểu object riêng, không ánh xạ mù sang “always” |
| Auth của app-server | `account/read`, `account/login/start` type `chatgptDeviceCode`, `account/login/cancel`, `account/login/completed`; 097 dùng CLI SSH riêng để độc lập daemon/bridge cũ |

`codex exec --json` xuất JSONL các sự kiện thread/turn/item, phù hợp job
headless. Có `codex exec resume <SESSION_ID> --json` và `codex resume
<SESSION_ID>` (picker/`--last`, `--all`, `--include-non-interactive`). Exec
không cung cấp kênh request/response hai chiều cho UI approval và API liệt kê/
phân trang lịch sử; không chọn nó làm transport chat của app. Không dùng cờ
bypass approval để bù giao thức còn thiếu. Rollout JSONL, state DB và auth
storage trong Codex home là dữ liệu riêng do CLI quản lý; adapter dùng API
lịch sử của app-server, không đoán đường dẫn hay parse transcript thật.

## Phiên bản và lỗi giao thức

Phiên bản tối thiểu cho thiết lập là **0.161.0 stable**. Chỉ nhận output đúng
`codex-cli x.y.z`; bản thấp hơn, prerelease, output khác hoặc lệnh version lỗi
được báo rõ, chặn đăng nhập tự động. Bộ cài ghim 0.161.0 để tái lập mốc đã
khảo sát. Không tự nâng cấp một Codex đã tồn tại.

097 chỉ bật thiết lập. Từ 098, bridge chỉ bật sessions/history/prompt/interrupt/
stream/resume sau khi binary có version tối thiểu 0.161.0, SHA-256 của schema v2
thuộc danh sách đã khảo sát, và handshake có đủ các trường bắt buộc. Danh sách
này gắn mỗi hash với tên giao thức: `62f227e8…40bba6` là
`app-server-v2-0.161.0`, `d60a49a1…38adea6` là `app-server-v2-0.174.0`. Hash
lạ vẫn bị từ chối như cũ; version đạt ngưỡng không tự chứng minh tương thích.
App nhận capability `protocol` theo tên giao thức tương ứng; bridge cũ/không
nhận ra schema giữ điều khiển tắt. Từ 099 bật thêm quyền, model, ảnh, đổi tên,
lưu trữ và xoá theo giao thức bên dưới; agents/handoff/diskCleanup vẫn tắt.

098/099 phải kiểm tra version và schema/handshake của binary đích, có fixture
cho mỗi protocol được hỗ trợ trước khi bật capability tương ứng. Version đạt
min không tự chứng minh protocol tương thích. Thiếu method/field bắt buộc,
enum mới ảnh hưởng điều khiển, frame sai kiểu hoặc handshake lỗi: báo “Giao
thức Codex chưa được hỗ trợ”, tắt điều khiển Codex, giữ các backend khác.
Có thể bỏ qua trường bổ sung vô hại; không đoán ý nghĩa request/approval lạ,
không fallback sang exec hay TUI. Không gửi prompt khi chưa xác minh.

## Tự khôi phục khi schema thay đổi

App cập nhật bridge qua SSH bằng asset đi kèm khi asset có phiên bản mới hơn. Tăng `VERSION` của bridge khi phát hành mã cần triển khai. Luồng cập nhật xác minh tiến trình đang chạy và hash sau khởi động, giữ bản cũ để phục hồi nếu bản mới lỗi. Bridge từ `1.4.0` giữ chỗ cập nhật khi hết lượt đang chạy. Với bridge cũ chưa có giao diện giữ chỗ, người dùng xác nhận cập nhật trong mục quản lý CLI sau khi các lượt đã kết thúc. Tiến trình mới chạy từ `rc_bridge_managed.py`. App cũ tiếp tục dùng kết nối với bridge này và kiểm tra bản sao `rc_bridge.py` mà nó tải lên.

Helper đăng nhập dùng riêng `rc_bridge_auth.py`. Khi file launcher đã bị thay đổi,
luồng cập nhật chỉ sử dụng `rc_bridge_rollback.py` nếu SHA-256 khớp với hash của
tiến trình đang chạy. Có thể đặt bản phát hành cũ đã xác minh vào file khôi phục
mà không đụng tiến trình hiện tại. Nếu không có bản khớp, app báo rõ tình trạng
và bridge đang chạy tiếp tục phục vụ.

`/info?includeCodex=1` trả phiên bản, hash schema và `compatibilityReason`. App yêu cầu `POST /codex/recovery` khi nhận `unknown_schema`. Lỗi sinh schema, `initialize`, xác thực và RPC giữ nguyên luồng chẩn đoán tương ứng. Bridge xử lý một lần cài đồng thời, ghi nhớ lần thất bại để tránh tải lại mỗi lần kết nối, và cho phép thử lại trong mục quản lý CLI.

Bản Codex `0.161.0` được cài riêng trong thư mục trạng thái Remote CLI. Gói phát hành chính thức được kiểm SHA-256 trước khi giải nén. Bridge chạy thử schema, `initialize`, `model/list` và `thread/list` trước khi đưa gói vào sử dụng. Codex fallback dùng SQLite riêng, giữ cấu hình tài khoản và thư mục phiên theo `CODEX_HOME`. Khả năng mở lại phiên được tạo bằng CLI mới hơn phụ thuộc vào định dạng dữ liệu và model mà bản cũ đọc được. Khi mở một tiến trình Codex RPC mới, bridge luôn thử schema của Codex hệ thống trước. [Gói phát hành Codex 0.161.0](https://github.com/openai/codex/releases/expanded_assets/rust-v0.161.0)

Codex `0.177.3` trên Mac và `0.177.4` trên server sinh cùng hash `07815987d36dbce253fcbc4d09a1cc1e375c724be0ebd4a7eb42df714cd2d890`. Từ bridge `1.6.2`, hash này được nhận với giao thức `app-server-v2-0.177.3`. Binary thật trả `-32601` cho `thread/items/list` dù schema có khai báo method này. Bridge lấy lịch sử bằng `thread/turns/list` với `itemsView: "full"`, giữ phân trang và ID tin nhắn; giao thức `0.161`/`0.174` vẫn đọc qua `thread/items/list`. Bridge chỉ công bố input text/image cho app dù model mới có thêm audio, và dùng các frame item đầy đủ khi thông báo hoàn tất chỉ chứa summary. `thread/resume` tiếp tục dùng ID chính xác và kiểm tra workspace, sandbox và phê duyệt. Khi app-server khác còn ghi vào phiên, app có thể đọc lịch sử và chỉ tiếp quản khi tiến trình đó đã nhả phiên.

## Đối chiếu schema 0.161.0 và 0.174.0

Khảo sát offline hai bộ schema đã sinh sẵn (`schema-0.161.0` và
`schema-0.174.0`), không chạy model hay đọc dữ liệu thật. Chỉ các method,
notification và server request mà bridge dùng được đối chiếu; thay đổi chỉ là
trường tuỳ chọn trừ khi ghi rõ.

| Thành phần bridge dùng | 0.161.0 | 0.174.0 | Xử lý |
| --- | --- | --- | --- |
| `initialize` / `initialized` | `InitializeParams` | Thêm `InitializeCapabilities.requiredHumanApproval` (cần `experimentalApi`, mặc định tắt) | Giữ `experimentalApi:false`; không gửi trường mới |
| `model/list` | `ModelListParams` | Thêm `modelProvider` tuỳ chọn; `Model`/response không đổi | Không gửi trường mới |
| `thread/list` | Cursor, cwd, archived, sort, sourceKinds | Thêm `currentAccountOnly`, `includedThreadIds`, `excludedThreadIds`; đổi mô tả `useStateDbOnly`; response không đổi | Không dùng trường mới, giữ nguyên phân trang/2 bucket archived |
| `thread/read`, `thread/start`, `thread/resume` | Cùng params/response | Không đổi | Giữ nguyên |
| `thread/name/set`, `thread/archive`, `thread/unarchive`, `thread/delete`, `thread/unsubscribe` | Cùng params/response | Không đổi | Giữ nguyên |
| `thread/turns/list`, `thread/compact/start` | Cùng params/response | Không đổi | Giữ nguyên |
| `thread/items/list` | Cursor/limit/sort | Thêm `deferOutput` tuỳ chọn; item có thêm `startedAtMs`/`completedAtMs` tuỳ chọn | Bỏ qua trường mới |
| `turn/start` | `TurnStartParams` | Thêm `parentTurnId`, `rootTurnId` tuỳ chọn; `approvalPolicy`/`approvalsReviewer`/`sandboxPolicy` không đổi | Giữ `untrusted`/`user` và dùng sandbox đã xác minh khi mở phiên |
| `turn/interrupt` | Cùng params/response | Không đổi | Giữ nguyên |
| Notification `turn/started`, `turn/completed` | `Turn` | Thêm `rootTurnId` tuỳ chọn; trạng thái/`completedAt` không đổi | Bỏ qua trường mới |
| Notification `item/started`, `item/completed` | `ThreadItem` | Thêm thời điểm item; `ItemCompletedNotification` thêm `contentTokenCount`; `AgentMessage` thêm `delivery`, `memoryCitation`, `moderation`, `questions` tuỳ chọn | Bỏ qua trường mới |
| Delta `item/agentMessage/delta`, `item/reasoning/*`, `item/commandExecution/outputDelta` | Cùng params | Không đổi | Giữ nguyên |
| `MessagePhase` | `commentary`, `final_answer` | Thêm `partial_answer` (“stable text, có thể còn output sau”) | Chấp nhận `partial_answer`, nhưng không coi là câu trả lời cuối; chỉ `final_answer`/phase cũ `null` được chọn làm kết quả |
| `thread/compacted` | Có | Có | Giữ nguyên |
| Server request `item/commandExecution/requestApproval`, `item/fileChange/requestApproval`, `item/permissions/requestApproval` | Cùng params | Không đổi | Giữ duyệt từng yêu cầu |
| Notification mới | — | `thread/readState/changed`, `thread/search/partial`, `thread/section/changed` | Bỏ qua; không ảnh hưởng điều khiển |
| Client method mới | — | `account/securitySetup/read`, `feedback/save`, `modelProvider/*`, `thread/attachmentOwner/list` | Ngoài phạm vi, không gọi |

`AskForApproval`, `ApprovalsReviewer`, `SandboxPolicy`, `SandboxMode` không
đổi giữa hai bản, nên chính sách quyền/sandbox giữ nguyên mức chặt nhất đang
dùng. Không có method/notification/server request nào bị loại bỏ.

## Phát hiện, cài và đăng nhập

- Tìm `codex` trong login shell PATH và `~/.local/bin/codex`, xác minh version,
  rồi chạy `codex login status`. Status của 0.161.0 ghi stderr: exit 0 + đúng
  `Logged in using ChatGPT` là đăng nhập; exit 1 + `Not logged in` là chưa.
  API key/access token/workload identity không được coi là ChatGPT. Output
  không nhận ra/lỗi/timeout là unknown, không lưu raw output vào chẩn đoán.
- Chỉ cài sau nút Tiếp tục/Lưu và chuẩn bị CLI của người dùng. Reconnect với
  Codex thiếu không tự cài. Dùng bộ cài OpenAI qua curl hoặc wget, bật
  `CODEX_NON_INTERACTIVE`, cài dưới `~/.local/bin`, không cần Node/sudo.
  Server cần tar, mktemp và công cụ SHA-256 (sha256sum/shasum/openssl), Internet
  và quyền ghi. Bộ cài chính thức xác minh checksum, khoá cài và staging;
  source mặc định releases.openai.com, fallback GitHub openai/codex.
  Hiện tiến độ/lỗi, kiểm tra lại `codex --version` sau cài; chạy lại phát hiện
  bản đã có trước, không tải lại, không restart daemon hay CLI khác.
- Chỉ khởi động `codex login --device-auth` khi người dùng bấm đăng nhập.
  URL duy nhất được mở là `https://auth.openai.com/codex/device`, không query,
  fragment, userinfo hoặc port lạ. Mã một lần lấy từ banner có cấu trúc đã
  khảo sát, chỉ giữ trong bộ nhớ và hiển thị riêng để nhập trên trang ChatGPT.
  Không yêu cầu dán mã về SSH, không có API key/multi-account cho Codex.
- CLI poll tối đa 15 phút. App đóng PTY khi huỷ/hết hạn, bỏ kết quả trễ bằng
  generation, xoá mã khỏi state; thử lại mở PTY mới. Chỉ xác nhận thành công
  sau `login status`, không tin riêng dòng “Successfully logged in”. Thiết bị
  phải được cho phép đăng nhập trong thiết lập bảo mật ChatGPT nếu tài khoản
  yêu cầu. Không tự fallback sang browser callback hay API key.

## Tương thích và kiểm chứng

App dùng các lệnh SSH Codex trực tiếp cho thiết lập, không cần bridge đang
chạy biết backend mới. Bridge có SSH auth helper Codex (device auth/status,
từ chối save key/accounts) và discovery tuỳ chọn `/info?includeCodex=1`.
Không yêu cầu tham số này thì giữ nguyên hai entry bridge Claude/Antigravity
cho app cũ; query mới bị bridge cũ bỏ qua cũng không ảnh hưởng thiết lập.
Discovery Codex có worker/deadline/cache riêng;
không chặn probe hay phiên Claude/Antigravity. Backend phiên lạ vẫn bị từ chối
trước khi chọn adapter, không rơi vào nhánh “else Antigravity”.

Các test dùng fake SSH/PTY/process và thư mục tạm trong worktree; mã thiết bị
test được sinh lúc chạy, không có mã/tài khoản/credential/transcript thật.
Chưa smoke cài hoặc đăng nhập trên server/tài khoản thật; không có model turn
thật trong khảo sát này. Kiểm tra đầy đủ do script điều phối chạy sau task.

## Phiên và chat (098)

- App hỏi discovery với `includeCodex=1`, chọn Codex trong form tạo phiên,
  dùng cwd đã chọn. Bridge sở hữu một app-server stdio chung, ID HTTP có dạng
  `cdx:<native-thread-id>`, ID app `codex:cdx:<native-thread-id>`.
- Danh sách đi hết cursor `thread/list`, gồm nguồn cli/vscode/exec/appServer;
  metadata câu trả lời từ `thread/turns/list`, chỉ lấy agentMessage cuối của
  turn completed, bỏ commentary, tool-only, failed/interrupted/inProgress.
  Thứ tự và cursor HTTP dùng mốc completion + ID ổn định theo 095; không dùng
  updatedAt/mtime, tool delta hay thời điểm app vừa nhận làm mốc câu trả lời.
- Lịch sử dùng `thread/read` không includeTurns, `thread/turns/list` và
  `thread/items/list` có cursor. Overlay SQLite giữ đoạn stream chưa flush và
  thông báo từ chối quyền. Không tự mở rollout, DB hay auth storage của Codex.
- Gửi mới tiếp tục đúng threadId, `excludeTurns:true`, rồi `turn/start` với
  clientUserMessageId của outbox. Receipt/idempotency lưu trước khi gửi để
  retry/restart không chạy trùng prompt. App không suy ra hoàn tất từ
  item/completed: chỉ turn/completed mới ghi turnComplete/completion.
- `turn/interrupt` đợi đúng turn/completed interrupted trước khi cho gửi lại;
  timeout giữ trạng thái chặn. Khởi động lại bridge khôi phục lịch sử/receipt/
  completion qua API native và SQLite; không tự gửi lại lượt cũ.
  Sau lượt đã xác nhận kết thúc, `thread/unsubscribe` nhả thread và lease;
  lượt tiếp theo resume lại đúng ID, không giữ writer của phiên terminal idle.
- Terminal giữ native ID (kể cả TUI idle) luôn chỉ xem, không có nút tiếp quản.
  Kiểm tra process ngay trước resume và start. Tiến trình `codex app-server`
  (daemon hoặc listener) không giữ thread nào. Writer không rõ ID chỉ giữ các
  thread cùng thư mục làm việc (so sánh `os.path.realpath` để bỏ qua symlink);
  chỉ khi không đọc được cwd mới coi là giữ tất cả. Cùng quy tắc áp dụng cho
  hiển thị terminal, quyền ghi và tự lưu trữ;
  probe process lỗi cũng chặn. Lease flock trong state giữ
  một writer bridge cho mỗi thread qua nhiều bridge process. Chỉ đóng terminal
  rồi mới tiếp tục trên app; bridge không kill tiến trình terminal.
- Bridge đọc cấu hình và yêu cầu quản trị của Codex cho workspace. Theo mặc định,
  phiên có quyền ghi trong thư mục làm việc, với mạng và các thư mục tạm nằm
  ngoài phạm vi ghi mặc định. Cấu hình chỉ đọc được giữ khi server áp dụng nó.
  Bridge kiểm tra cwd và quyền hiệu lực ở start/resume rồi dùng cùng chính sách
  cho lượt, với `untrusted` và người duyệt `user`. Yêu cầu quyền bổ sung và
  thao tác vượt workspace đã nhận diện cần duyệt trên app.
  Request lạ trả lỗi,
  ngắt transport và tắt điều khiển Codex. Frame/enum điều khiển không nhận ra
  cũng tắt Codex với thông báo “Giao thức Codex chưa được hỗ trợ”.

Hai schema 0.161.0 và 0.174.0 có cùng định dạng `workspaceWrite`. Một phép thử
riêng với gói macOS 0.161.0 đã ghi được file trong workspace tạm và bị từ chối
khi ghi ra thư mục ngang cấp, không sử dụng tài khoản hay gọi model.
[Schema 0.161.0](https://raw.githubusercontent.com/openai/codex/rust-v0.161.0/codex-rs/app-server-protocol/schema/typescript/v2/SandboxPolicy.ts)
[Schema 0.174.0](https://raw.githubusercontent.com/openai/codex/rust-v0.174.0/codex-rs/app-server-protocol/schema/typescript/v2/SandboxPolicy.ts)

Fixture `bridge/tests/fake_codex.py` chỉ ghi state/audit tổng hợp trong thư mục
tạm của worktree. `test_codex_sessions.py` kiểm tra native pagination, lịch sử,
delta/tool, completion, interrupt/resume, restart, idempotency, terminal idle/
process không xác định, lease, schema/handshake sai, request lạ và sandbox sai.
Test Flutter kiểm tra capability gate, adapter, thứ tự response, picker/list,
terminal chỉ xem và discovery dùng chung tunnel. Chưa smoke model/terminal thật;
không đọc credential/transcript thật. Bản mới hơn chỉ được bật sau khi khảo sát
schema và thêm fixture tương ứng. Process TUI không công bố thread ID chỉ chặn
các phiên cùng cwd; không suy đoán thread theo thời gian hay theo ID không có
trong argv. `codex app-server` thường trực không chặn phiên nào.

Kiểm tra trong worktree 098: `flutter analyze` không có issue; 81 test Flutter
trong các file capability/adapter/response metadata/discovery/picker/list/chat
terminal đều pass; golden chọn CLI đã cập nhật theo mô tả sandbox mới. Nhóm
Codex sessions/setup có 29 test fake pass; 20 test hồi quy response order và
terminal takeover pass. `git diff --check` sạch. Không chạy `scripts/verify.sh`
theo yêu cầu giao việc; gate toàn bộ do script điều phối thực hiện.

## Quyền và tính năng ngang hàng (099)

Nguồn đối chiếu bổ sung là các type được sinh trong
[schema TypeScript v2 của tag rust-v0.161.0](https://github.com/openai/codex/tree/rust-v0.161.0/codex-rs/app-server-protocol/schema/typescript/v2)
và union `ClientRequest.ts` của cùng tag. Không chạy CLI/model hay đọc dữ liệu
xác thực/lịch sử thật để xác minh các tính năng này.

| Tính năng | API native và hành vi trên app |
| --- | --- |
| Duyệt hoặc từ chối | Request command/file trả `accept` hoặc `decline` vào đúng JSON-RPC request ID; không dùng itemId/approvalId thay ID callback |
| Quyền bổ sung | Hiển thị profile được yêu cầu; đồng ý trả đúng profile, bỏ các giá trị null, `scope:turn`; từ chối trả profile rỗng |
| Tự duyệt | Bridge tự duyệt theo cờ bền vững của từng session (mặc định tắt, có kế thừa từ cha). App chỉ đặt cờ và hiển thị lý do do bridge trả về; xem [task 167](167-server-permission-automation.md) |
| Model | `model/list` có cursor, chỉ model không hidden; gửi ID `model` vào `thread/start`/`turn/start`, không hardcode danh sách model Claude |
| Ảnh | `inputModalities` của catalog quyết định capability; model chỉ nhận text tắt nút ảnh kèm lý do; `turn/start.input` dùng `image.url` data URL từ snapshot ảnh đã kiểm tra |
| Đổi tên | `thread/name/set` với native threadId; tên được CLI lưu, không có alias thay thế trong app |
| Lưu trữ/khôi phục | `thread/archive`/`thread/unarchive`; hai danh sách native archived và chưa archived đồng bộ flags của bridge |
| Xoá vĩnh viễn | Xác nhận trong action sheet; HTTP DELETE còn bắt buộc `confirmed:true`; archive native trước `thread/delete`, chỉ dọn overlay sau khi native trả thành công |
| Không bật | Agents, bàn giao phiên và diskCleanup; bridge cũ hoặc protocol chưa xác minh giữ các thao tác tắt, không lưu trữ giả bằng cờ local cho Codex |

“Luôn cho phép” được ẩn trên card và thông báo Codex. Native có quyết định theo
session và amendment với phạm vi riêng; adapter chỉ duyệt từng yêu cầu, tự duyệt
theo chính sách phiên vẫn gửi `once`. Không tự thêm execpolicy/network amendment.
Lệnh không có command rõ ràng, stdin approval, managed-network approval,
fileChange không phân tích được hoặc có grantRoot, và profile quyền bổ sung
luôn cần duyệt tay. Lệnh shell có command được phân loại bằng parser chung,
bao gồm tách merge khỏi access và chặn cú pháp/đăng nhập không phân tích được.
Đề xuất execpolicy/network amendment không được áp dụng khi trả `accept`;
chúng không thay thế command trong việc phân loại tự duyệt.

Pending approval không chặn reader/dispatcher của app-server. Bridge phát
`permission.requested/resolved` và trạng thái waiting/running; GET permissions
cho phép đồng bộ lại khi reconnect. Hết hạn, interrupt, turn kết thúc hoặc mất
transport đều giải quyết pending, không duyệt ID đã hết hiệu lực. Yêu cầu ngoài
turn do bridge sở hữu (bao gồm discovery/history) bị từ chối.

`turn/completed` hợp lệ phát completion và idle qua luồng thông báo chung của
app. Phiên thành công có thể đi qua chính sách hoàn tất hiện có. Lưu trữ do
không hoạt động dùng `autoArchiveMinutes` của bridge, kiểm tra lại metadata native,
pending, process terminal, viewedAt, restoreHold, cây phiên và dry-run trước khi
gọi archive; worker kiểm tra mỗi phút và khi refresh chủ động. Gửi tiếp phiên đã
archived gọi unarchive native rồi resume đúng ID.
Terminal đang giữ phiên vẫn chỉ xem, không nhận approval hay bị sửa/xoá qua app.

Ảnh chỉ ở snapshot và stdin của lượt gửi, không vào SSE/SQLite/log; lịch sử hiện
nhãn ảnh. Digest chống gửi trùng bao gồm model và hash/nội dung ảnh theo thứ tự.
Fixture Python/Dart kiểm tra quyết định quyền, tự duyệt, thông báo, timeout/
disconnect, model/ảnh, thao tác native, xác nhận xoá, các guard tự lưu trữ và
capability bật/tắt. Chưa smoke các thao tác với tài khoản hay model thật.

Kiểm tra 099: `flutter analyze --no-pub` không có issue; các test Flutter liên
quan đến Codex, quyền/tự duyệt, thông báo, ảnh, terminal và quản lý phiên đều
qua, gồm golden chọn CLI đã cập nhật. Có 93 test Python fake qua trong nhóm
Codex và hồi quy quyền/hoàn tất/lưu trữ/thứ tự phản hồi; test ảnh kiểm tra thêm
ID part không trùng khi khôi phục tin có cả chữ và ảnh. Không chạy
`scripts/verify.sh` theo yêu cầu; script điều phối thực hiện gate toàn bộ.
