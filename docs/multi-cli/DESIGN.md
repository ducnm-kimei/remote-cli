# Đa CLI: opencode + Claude Code + Antigravity (thiết kế, 2026-12-05)

## Mục tiêu (người dùng)
- Sau khi SSH thành công, người dùng **chọn CLI** sẽ dùng trên server (opencode / Claude Code / Antigravity, chọn nhiều được). CLI chưa có → app tự cài. Chưa đăng nhập → đăng nhập **ngay trên màn kết nối**. Lần sau đã có → kết nối tự động như bình thường.
- Màn Chat hiện **session của mọi CLI** trên server trong một danh sách, mỗi session có logo CLI ở đầu; mở session nào thì điều khiển trực tiếp session đó (đọc lịch sử, gửi, dừng, duyệt quyền).

## Kiến trúc
```
App ──SSH tunnel──► opencode serve :4096        (giữ nguyên: v1/v2 client hiện có)
    └─SSH tunnel──► rc-bridge     :4097          (mới) ──► claude -p (stream-json, --resume)
                                                       └─► agy acp (JSON-RPC; fallback headless nếu thiếu ACP)
```
- opencode có server riêng nên app nói chuyện trực tiếp như hiện nay.
- Claude Code và Antigravity **không có server**: app cài một daemon nhỏ **rc-bridge** lên server (một file Python 3 chỉ dùng thư viện chuẩn, Python ≥ 3.8, `~/.local/share/remote-cli/bridge/rc_bridge.py`), chạy nền như `opencode serve`, giữ tiến trình CLI sống khi điện thoại ngắt kết nối/vào nền. Không có `python3` → báo lỗi rõ, gợi ý cài.
- Xác thực bridge giống opencode v2: HTTP Basic user `rc`, mật khẩu riêng mỗi server (secure storage), truyền vào daemon qua **stdin**, chỉ nghe `127.0.0.1:4097`.
- Trong app: một giao diện `AgentBackend` chung (`opencode`, `claude`, `antigravity`). `Lane` có thêm trường `backend`; danh sách lane gộp session của mọi backend đang bật trên server.

### Khởi động lại bridge an toàn trên macOS/Linux (task 041)

- `/usr/bin/python3` của Xcode/Command Line Tools trên macOS có thể **re-exec**
  sang `Python.app/Contents/MacOS/Python`. Khi đó `ps -o command=` ghi interpreter
  là `Python`, dù lệnh khởi chạy ban đầu dùng `python3`. Chỉ chấp nhận tên
  `python3` sẽ từ chối chính bridge cũ với exit 73, khiến app không thể thay daemon
  bằng mã mới đã upload (kể cả các sửa đăng nhập Claude).
- Helper nhận basename interpreter `python3`, `python3.N`, `python`, `Python`
  ở mọi đường dẫn; đối số thứ hai vẫn phải **khớp chính xác đường dẫn tuyệt đối
  của script helper đang chạy**. Chỉ chấp nhận phần còn lại là `--port <port>`;
  được bỏ trống khi cổng là 4097. Shell wrapper, editor, script/cổng khác hoặc
  đối số thừa đều bị từ chối. Không chuẩn hoá đường dẫn script để chấp nhận
  alias/symlink khác; cwd giống nhau không đủ xác nhận cùng bridge.
- PID lấy từ listener TCP bằng `lsof`/`ss`, sau đó kiểm tra cả argv và tên
  executable do `ps -o comm=` cung cấp. Kiểm tra executable là điều kiện bổ sung,
  không thay thế đối chiếu script/cổng. Không dùng PID file hay `pkill` theo mẫu;
  xác minh lại trước SIGTERM và trước SIGKILL nếu hết thời gian chờ. Thiếu bằng
  chứng nhận diện trả 73 và không gửi tín hiệu đến tiến trình chưa xác minh.
- Kết nối lại vẫn upload theo checksum, thay file nguyên tử → xác minh/dừng bridge
  cũ → khởi chạy bằng mật khẩu qua stdin → kiểm tra `/info?auth=false`. Nội dung
  script thay đổi buộc restart kể cả daemon cùng phiên bản **1.1.0**; giao thức
  không đổi. Khi nhận exit 73 ở bước restart, app hướng dẫn dùng `lsof` và `ps`
  kiểm tra cổng 4097/PID/đường dẫn script; chỉ dừng đúng PID bridge đã xác nhận sau
  khi kết thúc lượt đang chạy, rồi kết nối lại.
- Smoke macOS dùng HOME ngắn trong worktree và cổng ngẫu nhiên khác 4097, chạy
  bằng `/usr/bin/python3`: tái hiện helper cũ trả 73 sau re-exec, upload bản sửa
  cùng đường dẫn, xác nhận check/stop trả 0 rồi restart và health HTTP 200.
  Chạy sau verify bằng
  `RC_BRIDGE_LISTENER_SMOKE=1 python3 -m unittest discover -s bridge/tests -p test_listener_smoke.py -v`.

### Phiên Aqua và GitHub keychain (task 065, 2026-12-06)

macOS khởi động bridge qua LaunchAgent `dev.remotecli.bridge` trong domain
`gui/$(id -u)`, plist ghi nguyên tử quyền 0600, HOME/PATH lấy từ login shell.
SSH/nohup và `setsid` vẫn thuộc Background nên không dùng được keychain như CLI
trong terminal. Bridge cũ được xác minh/dừng bằng helper hiện có rồi thay bằng
LaunchAgent khi app kết nối lại; restart giữ cơ chế lưu prompt/lịch sử và phục hồi
lượt bị gián đoạn, không tự gửi lại prompt. Mật khẩu Basic chỉ đi qua stdin và
Unix socket tạm riêng, không ghi secret vào plist, môi trường hay log. RunAtLoad
và KeepAlive chỉ khi thoát lỗi; không có handoff sống thì launcher thoát thành công
để tránh vòng lặp khi cổng bận. Sau logout/reboot cần app kết nối để cấp lại mật
khẩu trong bộ nhớ. Linux giữ nohup. Không vào được gui domain thì fallback nohup;
`/info.session` đo managername, `/info.keychain` chỉ true khi Aqua và kiểm tra
metadata login keychain thành công. App hiện cảnh báo kèm nút khởi động lại khi
false; không tự mở khoá keychain hoặc nhúng token. Token hết hạn/keychain khoá
vẫn cần người dùng xử lý. Workflow tắt prompt Git và preflight `ls-remote` trước
fetch/PR để báo lỗi xác thực rõ ràng.

## Giao thức rc-bridge (v1) — nguồn sự thật cho task 028/030/031
Mọi response JSON; lỗi `{"error":{"code","message"}}`.
| Method | Path | Mô tả |
|---|---|---|
| GET | `/info` | `{"version","pid","backends":[{"id","installed":bool,"version":str?,"loggedIn":bool?,"binary":str?,"promptCapabilities"?:{"image":bool,...},"capabilities":{"sessions":bool,"prompt":bool,"interrupt":bool,"models":bool,"stream":bool,"resume":bool,"permissions":bool,"history":bool,"imageInput":bool,"imageInputReason"?:str,"archive":bool,"diskCleanup"?:bool,"permissionMode":str?}}]}` |
| GET | `/sessions?backend=&limit=&before=&directory=&account=&archived=1` | `[{"id","backend","title","directory","createdAt","updatedAt","archived":bool,"status":"idle|busy|error|active","model"?,"account"?,"accountLabel"?,"nativeId"?,"origin"?:"app|terminal|desktop|background","state"?:"running|waiting|stopped|finished|idle","liveOnTerminal"?:bool,"liveKind"?:str,"waitingFor"?:str}]`; mặc định chỉ phiên chưa lưu trữ, `archived=1` chỉ phiên đã lưu trữ; `X-RC-Next-Cursor` khi còn trang (kể cả trang lọc rỗng) |
| PATCH | `/sessions/{id}` | `{"archived":true|false}` → session; metadata SQLite, không sửa transcript; 409 nếu lưu trữ phiên đang chạy/chờ |
| GET | `/sessions/disk?olderThanHours=24&limit=100&before=&account=` | `{"items":[{"id","sessionId","account","kind","bytes","protectedReason","title"}],"sessions":[{"sessionId","diskBytes","incomplete"}],"nextCursor","jobsTruncated","freeBytes"}` |
| POST | `/sessions/disk/delete` | `{"items":[previewId],"protectedSessionIds":[wireSessionId],"confirm":"delete-permanently"}` → `{"results":[{"id","deleted","freedBytes","error"}],"deletedCount","freedBytes","freeBytesBefore","freeBytesAfter"}` |
| POST | `/sessions` | `{"backend","directory","model"?,"title"?,"account"?}` → session |
| GET | `/sessions/{id}/messages?limit=&before=` | lịch sử chuẩn hoá: `[{"id","role":"user|assistant","createdAt","parts":[{"id","type":"text|reasoning|tool","text"?,"tool"?,"input"?,"output"?,"status"?}]}]` |
| POST | `/sessions/{id}/prompt` | `{"id","text","attachments"?:[{"path","mime","name"}],"model"?,"confirmActive"?}` — `id` idempotent (gửi lại cùng id không tạo tin trùng); text rỗng được phép khi có ảnh |
| POST | `/sessions/{id}/interrupt` | dừng lượt đang chạy |
| GET | `/permissions` | yêu cầu quyền đang chờ |
| POST | `/permissions/{id}/reply` | `{"decision":"once|always|reject","message"?}` |
| GET | `/events` | SSE, mỗi dòng `data: {"id","type","backend","sessionId","at","data":{...}}`; heartbeat `: hb` mỗi 15s. Loại: `session.created/updated/status`, `message.created`, `part.delta` (text/reasoning), `part.updated` (tool started/running/completed/error), `permission.requested/resolved`, `message.completed`, `session.error` |

Ánh xạ Claude Code (`claude` ≥ 2.x):
- Session = session Claude (`<configDir>/projects/<cwd-slug>/<session-id>.jsonl`, mặc định `~/.claude`). Danh sách/lịch sử đọc từ các file jsonl (đọc lười, theo mtime; không tải toàn bộ file lớn).
- Gửi: giữ một tiến trình `claude -p --input-format stream-json --output-format stream-json --include-partial-messages --verbose --resume <id>` mỗi session đang hoạt động (session mới: `--session-id <uuid>`), cwd = directory; ghi user message dạng stream-json vào stdin; parse stdout → sự kiện chuẩn hoá. Tiến trình rảnh > 10 phút thì đóng; gửi tiếp thì `--resume` lại.
- Dừng: gửi tín hiệu interrupt (SIGINT) cho tiến trình của session.
- Quyền: `--permission-prompt-tool mcp__rcbridge__approve` + `--mcp-config` trỏ tới MCP stdio server nhỏ do chính bridge cung cấp; tool đó gọi ngược về bridge (Unix socket) và chờ quyết định từ app (`permission.requested`).
- Đăng nhập: `claude auth status` (hoặc tương đương) để biết đã đăng nhập; đăng nhập tương tác qua PTY (task 029) hoặc `claude setup-token`.

### Quy ước chi tiết v1 (task 028, xác minh Claude Code 2.1.337)

- Mốc thời gian là chuỗi RFC 3339 UTC. ID native của session Claude là UUID
  (wire ID từ 1.1.0 thêm account namespace như mục 037). Session mới được
  lưu ngay trong metadata của bridge; CLI chỉ khởi chạy khi gửi prompt đầu tiên.
- `POST /sessions` trả HTTP 201. Prompt trả HTTP 202 với
  `{"id","accepted":true,"duplicate":bool}`; interrupt/reply trả `{"ok":true}`.
  ID prompt thuộc từng session, được lưu bền qua restart; gửi lại cùng ID/nội dung
  không thực thi lại, đổi nội dung, model hoặc danh sách/bytes ảnh với cùng ID trả 409 `id_conflict`.
  Một session nhận một lượt tại một thời điểm (409 `session_busy` nếu đang chạy).
  Bridge ghi nhận ID trước khi chuyển stdin để bảo đảm không chạy trùng kể cả khi
  crash; retry ID đã nhận không tự chạy lại một lượt có kết quả giao nhận chưa rõ.
- `messages` trả các tin cũ → mới; mặc định `limit=100`, hợp lệ 1–500. `before` là
  ID tin đầu trang trước, loại trừ tin đó. Trang rỗng kết thúc phân trang. Tin user
  gửi từ app giữ ID app; bridge ánh xạ sang UUID trong transcript Claude. Các block
  assistant cùng `message.id` được gộp; `tool_result` cập nhật tool part tương ứng,
  không tạo một tin user rỗng. `input` là JSON object, `output` giữ string/JSON gốc;
  tool status là `started|running|completed|error`.
- `session.created/updated`: `data` là session; `session.status`: `{"status"}`;
  `message.created`: `data` là message; `part.delta`:
  `{"messageId","partId","type":"text|reasoning","delta"}`;
  `part.updated`: `{"messageId","part":{...}}`;
  `message.completed`: `{"messageId","interrupted":bool}`;
  `session.error`: `{"code","message"}`. Mỗi assistant message có một completion;
  trạng thái session `idle` xác nhận cả lượt đã xong.
- `GET /permissions` và `permission.requested.data` dùng
  `{"id","backend","sessionId","tool","input","createdAt","toolUseId"?}`.
  `permission.resolved.data` là `{"id","decision"}`. `once` chỉ duyệt yêu cầu này;
  `always` ghi nhớ đúng tool + input trong session cho tới khi daemon restart.
  MCP trả `{"behavior":"allow","updatedInput":{...}}` hoặc
  `{"behavior":"deny","message":...}` trong text content của tool response.
  Timeout 30 phút, interrupt, CLI thoát hoặc daemon đóng đều reject yêu cầu chờ.
- SSE không replay sự kiện đã lỡ. Sau reconnect, tải lại sessions, permissions,
  lịch sử session đang xem. Client có timeout mở kết nối/nhận header, timeout khi
  không có byte (heartbeat 15 giây giữ luồng sống), huỷ request/socket khi đóng.
  Đọc danh sách/histories cũng thấy các session từ terminal ngoài bridge; SSE chỉ
  phát sinh từ lượt mà bridge quản lý.
- Khảo sát CLI thật: `claude --version` → `2.1.337`, `claude auth status --json`
  có boolean `loggedIn`; cờ `--permission-prompt-tool` được hỗ trợ nhưng ẩn khỏi
  help thông thường. Fixture và smoke dùng `--model haiku`, không bypass quyền.

### Gửi ảnh qua SFTP và bridge (task 044, 2026-12-06)

- HTTP chỉ chuyển metadata `attachments:[{path,mime,name}]`. File vẫn do outbox
  038 tải qua SFTP, rename nguyên tử và tái sử dụng `remotePath` khi retry. Ảnh
  nằm trong `<directory>/.remotecli-attachments/<base64url(id-app), bỏ dấu =>/`;
  ID app gồm tiền tố `claude:` hoặc `antigravity:` trước ID wire (kể cả account
  Claude và namespace `agy:`). Session cùng cwd cũng không dùng ảnh của nhau.
- Giới hạn chung khớp 038: tối đa **5 ảnh, 20 MiB/ảnh, 30 MiB/tin**. Riêng
  Claude chặn ở **5.000.000 byte/ảnh** để phù hợp giới hạn API 5 MB; picker và
  client Dart kiểm tra sớm, server luôn kiểm tra độc lập và trả lỗi tiếng Việt.
  Không nén, cắt hay tự chuyển ảnh vượt giới hạn.
- Bridge kiểm tra đường dẫn tuyệt đối, không có `.`/`..`; pin cwd canonical và
  mở từng thành phần bằng `openat` + `O_NOFOLLOW`. Mọi symlink dưới cwd, hardlink,
  file không thường, sai chủ sở hữu, sai namespace, file trống hoặc quá lớn bị
  từ chối trước khi đọc payload. Kiểm tra metadata **toàn bộ danh sách** trước
  khi đọc; chỉ đọc header 12 byte để xác nhận magic PNG/JPEG/GIF/WebP khớp MIME.
  `name` từ client không được dùng làm đường dẫn/nhãn lịch sử: nhãn lấy từ basename
  file thực tế, lọc ký tự và giới hạn độ dài. Lỗi xác thực: HTTP **400
  `invalid_attachment`**, thông báo không chứa đường dẫn.
- Sau xác thực metadata, bridge đọc theo khối 48 KiB, tính SHA-256 và chụp vào
  file tạm riêng quyền 600, đã unlink trong runtime dir; kiểm tra signature của
  fd trước/sau để từ chối file đang đổi. Tổng snapshot tối đa 30 MiB. Cùng bản
  chụp dùng cho digest và stdin, tránh đổi ảnh giữa kiểm tra/gửi. Base64 ghi
  từng khối tối đa 64 KiB dưới lock gửi chung; không tạo danh sách base64 lớn,
  không truyền ảnh vào worker, SQLite, SSE hay log. Đóng và thu hồi toàn bộ fd/
  snapshot ngay sau flush, kể cả lỗi hoặc duplicate.
- Claude nhận `message.content:[{type:"text",text}?,{type:"image",source:{
  type:"base64",media_type,data}},…]`; tin không có ảnh giữ content chuỗi cũ.
  `imageInput:true` được bật sau smoke thật điều phối cung cấp ở review 044 vòng 1:
  haiku nhận đúng hình vuông đỏ bên trái, hình tròn xanh dương bên phải trên PNG
  240 × 120, chi phí khoảng 0,001 USD trong ngân sách 0,05 USD.
  Lịch sử user lưu dấu 📎 + tên file dưới ID outbox; ánh xạ UUID transcript giữ
  nhãn ngay cả ở trang lịch sử cũ. Block ảnh native chỉ thành “Ảnh đính kèm”,
  không trả source/base64. Reader lịch sử có giới hạn record riêng đủ chứa
  30 MiB ảnh sau base64; giới hạn HTTP metadata vẫn là 4 MiB.
- Antigravity đọc `agentCapabilities.promptCapabilities` từ ACP `initialize`,
  lưu các boolean `image/audio/embeddedContext` ở `/info.promptCapabilities`.
  Chỉ `image:true` bật `capabilities.imageInput`; thiếu ACP/thiếu cờ/false/lỗi
  probe đều false kèm `imageInputReason`. Tiến trình live cũng phải quảng bá
  image trước khi nhận prompt; gửi `session/prompt.prompt:[{type:"text",text}?,
  {type:"image",mimeType,data},…]`. Không chuyển ảnh vào fallback headless.
- App chỉ bật nút khi `/info` có `imageInput:true` rõ ràng; bridge cũ giữ disable.
  Tooltip dùng lý do backend cung cấp. Lỗi ảnh 400 giữ nội dung và ảnh trong
  outbox, Gửi lại giữ ID/file đã upload; Sửa tin phục hồi bản nháp cùng ảnh.
  Phân loại retry HTTP, confirmation session active, quyền và Auto access giữ
  luồng chung hiện có. Digest text-only giữ nguyên để tương thích SQLite cũ;
  digest có ảnh bổ sung danh sách theo thứ tự gồm đường dẫn, MIME thật, basename
  đã lọc và SHA-256 bytes. Thay `name` không đáng tin từ client không đổi digest.

Smoke thật chạy sau verify bằng
`zsh -lic 'python3 bridge/tests/image_smoke.py'`: một PNG hình khối nhỏ, câu hỏi
không tiết lộ hình/màu, model phải mô tả dựa trên pixel. Mọi HOME/config/scratch
nằm trong worktree, chỉ dùng auth có sẵn qua môi trường/keyring CLI; không sao
chép credential hay đăng nhập mới. Claude dùng haiku, giới hạn chi phí 0,05 USD,
tắt lưu transcript; agy chỉ gửi lượt khi đã đăng nhập và quảng bá image.
Kết quả và quyết định bật/tắt phát hành được ghi trong `bridge/tests/image_smoke_evidence.md`.

### Antigravity — khảo sát task 030, 2026-12-05

- Đã chạy installer chính thức trong HOME tạm `bridge/.agy-survey/home` của
  worktree, tải bản **1.5.25 darwin_arm64**, xác minh SHA-512 theo manifest. Đã chạy
  `--version`, `--help`, help của `conversations list`/`acp`, liệt kê conversation,
  thử headless chưa đăng nhập và trao đổi ACP thật. Không dùng tài khoản/Keychain
  của người dùng, không hoàn tất OAuth, không có lượt model hay transcript thật.
  Fixture thành công dựa trên ví dụ định dạng của tài liệu chính thức, không được
  coi là capture từ tài khoản đã đăng nhập.
- Nguồn đối chiếu: [headless](https://antigravity.google/docs/cli/headless.md),
  [reference](https://antigravity.google/docs/cli/reference.md),
  [conversations](https://antigravity.google/docs/cli/conversations.md),
  [settings](https://antigravity.google/docs/settings.md?tab=cli),
  [auth](https://antigravity.google/docs/install.md?tab=cli),
   [ACP](https://antigravity.google/docs/cli/acp.md),
   [ACP trong editor](https://antigravity.google/docs/ide/extensions/acp.md),
   [quyền ACP](https://agentclientprotocol.com/protocol/tool-calls).
- **Lưu trữ:** CLI đã tạo `~/.gemini/antigravity-cli/`, có
  `conversation_summaries.db` (SQLite), `implicit/*.pb`, `log/`, `cache/`,
  `jetski_state.pbtxt`; cấu hình project trong `~/.gemini/config/projects/`.
  Schema summary đã kiểm tra bằng SQLite thật: `conversation_id`, `title`,
  `preview`, `workspace_uris`, `last_modified_time`, `parent_conversation_id`,
  `raw_summary` (blob), v.v. Tài liệu cho biết conversation đầy đủ dùng SQLite và
  backup trong `conversations_precompact/`; chưa có database conversation đầy đủ
  trong HOME chưa đăng nhập nên không suy đoán schema transcript/protobuf.
  `agy conversations list --limit 0` là bảng text, không có cờ JSON trong help.
  Bridge đọc danh sách/lịch sử native qua **ACP `session/list`, `session/load`**
  (history replay `session/update`), không parse database nội bộ.
- **Đăng nhập:** tương tác `agy` hoặc `agy acp --login`; qua SSH là URL + mã dán
  lại. Token được chia sẻ giữa các ứng dụng qua keyring hệ điều hành; không có
  `auth status` trong help. ACP `initialize` thật trả `loadSession:true`,
  `sessionCapabilities.list/resume`, và các phương thức OAuth/API key/ADC.
  `session/list` và `session/load` thật trong HOME trắng trả JSON-RPC
  **`-32000 Authentication required`**. Sau hợp nhất task 029, `/info.loggedIn`
  dùng chung `BackendCredentials.status` với `--auth-action status`: API key đã
  cấu hình báo true; account dùng `agy_login_status` mở PTY, chỉ nhận banner đăng
  nhập rõ ràng. Renderer lạ/lỗi probe giữ trạng thái không xác định. ACP dùng cho
  sessions/history và không ghi đè kết quả xác thực chung. Mọi tiến trình agy
  (ACP/headless/probe) và Claude lấy env từ `credentials.environment(backend)`;
  đổi credential làm mới cache `/info` và mở lại tiến trình rảnh cho đúng backend.
  Thử `-p` chưa đăng nhập
  vẫn chờ OAuth quá 10 giây dù có `--print-timeout 3s`; không dùng cách đó làm
  health check. Không ghi URL OAuth hay output auth vào log/fixture.
- **Gửi/stream qua ACP (review vòng 1):** khi help có ACP, giữ một tiến trình
  `agy --settings '{"agentMode":"","toolPermission":"request-review"}' acp`
  cho mỗi session hoạt động. `initialize` → `session/new` (hoặc `session/load`
  khi đã có ID native) → `session/prompt` với `prompt:[{"type":"text","text":...}]`.
  Model chọn bằng `session/set_config_option` theo option model CLI trả về
  (fallback `session/set_model` cho ACP cũ). `session/update` ánh xạ
  `agent_message_chunk`/`agent_thought_chunk` → text/reasoning `part.delta`,
  `tool_call`/`tool_call_update` → `part.updated`. Phản hồi `session/prompt`
  chứa `stopReason` kết thúc lượt. Replay trong `session/load` không phát lại
  SSE và không xin quyền; chỉ lượt prompt đang chạy được chuyển quyền tới app.
- **Fallback thiếu ACP:** 1.5.25 cũng có `--input-format stream-json
  --output-format stream-json`; stdin nhận
  `{"event":"user","message":{"content":"..."}}`. Giữ tiến trình/session,
  từng lượt kết thúc bằng `result`; không thêm `-p` khi dùng stream stdin.
  stdout NDJSON `{"event":"init","conversation_id", "init":{...}}`,
  `{"event":"step_update","step_update":{"conversation_id","step_index",
  "state":"ACTIVE|DONE","step_type":"user_input|agent_response|tool|checkpoint",
  "text_delta"?,"tool_name"?,"tool_info"?:{"name","parameters","output","error"?}}}`,
  và `{"event":"result","result":{"conversation_id","status","response",...}}`.
  `text_delta` là phần tăng thêm, kể cả sự kiện DONE. `result.response` lặp lại
  câu trả lời, không được append lần hai. Stream không công bố trường reasoning
  riêng; bridge không tự tạo reasoning từ text hay tool output.
- **Resume/dừng:** ACP lấy ID từ `session/new` và dùng `session/load` sau idle,
  restart hoặc đổi model; interrupt gửi notification `session/cancel`, trả
  `outcome:cancelled` cho quyền đang chờ, chờ lượt dừng rồi đóng tiến trình.
  Nếu CLI không phản hồi thì thu hồi nhóm tiến trình bằng SIGTERM/SIGKILL có
  thời gian chờ hữu hạn. Fallback dùng `--conversation <id>` (alias `--resume`,
  `-r`), ID native từ init/result và dừng bằng SIGINT; không dùng `--continue`
  phụ thuộc cwd. ID app dùng namespace `agy:` và ánh xạ bền sang ID native.
  Mất context/không hỗ trợ resume trả lỗi, không tự mở conversation khác.
- **Quyền ACP:** `session/request_permission` trong lượt đang chạy trở thành
  `permission.requested` (`backend:antigravity`), nằm trong `GET /permissions`.
  `/permissions/{id}/reply`: once → option có `kind:allow_once`, always →
  `allow_always`, reject → `reject_once`; gửi **optionId gốc** CLI cấp trong
  `{"outcome":{"outcome":"selected","optionId":...}}`. Không suy optionId từ
  tên hiển thị. Thiếu option allow tương ứng trả 400
  `agy_permission_option_unavailable`, giữ yêu cầu chờ; không tự nâng quyền.
  CLI chịu trách nhiệm lưu/phạm vi của always; bridge không tự cache quyết định
  always của agy. Timeout mặc định 30 phút chọn reject_once; không có reject_once
  thì cancelled. Interrupt, CLI thoát và daemon đóng huỷ quyền chờ; lịch sử
  chỉ đọc luôn trả cancelled, không sinh thẻ quyền.
- **Ép chế độ quyền:** đã kiểm tra trên binary 1.5.25 thật rằng `--settings`
  **trước** `acp` nhận cấu hình và khởi tạo ACP; sau `acp` bị từ chối cờ, JSON
  sai kiểu (ví dụ `toolPermission:false`) bị chặn trước initialize. Cả ACP và
  fallback đều pin `agentMode:""`, `toolPermission:"request-review"` cho tiến
  trình, giữ luật allow/ask/deny đã cấu hình. Nếu help không có `--settings`,
  `/prompt` trả 503 `agy_unsafe_permissions` với hướng dẫn cập nhật; không khởi
  chạy lượt/ghi nhận prompt. Lượt ACP khởi tạo thất bại cũng không tự rơi về
  headless. Chưa có cơ chế tương đương khác được khảo sát.
- **Quyền fallback:** headless không có vòng hỏi/đáp quyền. `control_request`/
  `control_response` trên stdin bị từ chối và đóng session. Các tool cần Ask được
  soft-deny, có thể vẫn kết thúc SUCCESS/exit 0; không đồng nghĩa mọi tool đã chạy.
  Luật đặt trong `~/.gemini/antigravity-cli/settings.json`, ví dụ
  `{"permissions":{"allow":["command(git status)"],"ask":[],"deny":["write_file(.env)"]}}`.
  `/permissions` không sinh yêu cầu agy fallback; `capabilities.permissions:false`,
  `permissionMode:"configured-rules"`. Cấu hình quyền thay đổi có hiệu lực khi
  tiến trình session được mở lại.
- **Capabilities v1:** Claude có cả bốn khả năng; agy 1.5.25 có
  `stream:true,resume:true,permissions:true,history:true`,
  `permissionMode:"interactive"` qua ACP. Fallback thiếu ACP báo
  `permissions:false,permissionMode:"configured-rules"`. Sau hợp nhất task 031,
  cả hai backend còn báo `sessions:true,prompt:true,interrupt:true`; Claude có
  `models:true`, Antigravity có `models:false` vì picker hiện tại chỉ có model
  Claude. Model Dart giữ API map mà app 031 đang dùng cùng getter có kiểu cho
  các cờ và `permissionMode`; capabilities vắng mặt vẫn giữ mặc định Claude cũ,
  Antigravity bị ẩn, còn map rỗng hoặc thiếu cờ không bật tính năng tương ứng.
  `history` bao gồm lịch
  sử bền của bridge và replay native qua ACP; session native được tiếp quản sẽ
  chụp lịch sử trước lượt đầu của bridge để giữ ID/phân trang ổn định. Hoạt động
  terminal đồng thời sau tiếp quản không được đồng bộ vào snapshot này. Replay ACP
  tải cả transcript trước khi cắt trang; chunk không có timestamp dùng mốc thời
  gian của summary làm giá trị thay thế. Backend
  agy cũ không quảng bá stream trong help dùng `-p ... --output-format json`,
  phát một khối text khi xong; không có resume thì từ chối lượt tiếp theo khi
  context đã mất. App giải mã capability thiếu thành false và bỏ qua cờ mới.
  Tính năng chưa hỗ trợ: câu hỏi tương tác dạng ACP elicitation, duyệt quyền và
  reasoning riêng trong fallback headless, SSE cho thao tác terminal ngoài bridge;
  không giải mã DB native trực tiếp. Test quyền/live ACP dùng fake theo chuẩn,
  chưa xác minh lượt model/duyệt quyền bằng tài khoản thật.

### URL đăng nhập qua PTY (task 046, 2026-12-06)

- `agy` tương tác ngắt cứng URL OAuth ở gần chiều rộng terminal. App ghép các
  dòng chỉ chứa ký tự URL, trim hai đầu từng dòng và bỏ ANSI/control trước khi
  ghép; giữ nguyên ký tự/percent encoding trong URL. CRLF chỉ tính là một xuống
  dòng. Dừng ở dòng trống, hướng dẫn có khoảng trắng, dấu kết thúc câu, hoặc sau
  mảnh cuối ngắn rõ rệt. Chờ ranh giới cuối thay vì công bố URL khi mới nhận một
  phần qua SSH, kể cả phần đầu đã chứa đủ ba tham số bắt buộc. Giới hạn 4096 ký tự
  và giữ nguyên danh sách host HTTPS cho phép của 029, không nhận userinfo/cổng lạ.
- Chỉ luồng đăng nhập yêu cầu PTY **1000 × 40**; các PTY khác mặc định 120 cột.
  `display` che cả các mảnh URL đang ghép, trim padding, giới hạn 240 ký tự/dòng
  và 16 dòng cuối. Widget vẫn cuộn dọc trong vùng cao tối đa 180; kiểm thử ở màn
  rộng 320 với dòng trang trí 1000 ký tự để phát hiện tràn bố cục.
- Trước khi mở trình duyệt, URL authorize Google/Claude/OpenAI phải có
  `client_id`, `response_type`, `redirect_uri` không rỗng, không lặp; redirect phải
  có scheme. Link xác nhận thiết bị OpenAI chính xác
  `https://auth.openai.com/codex/device` không dùng query OAuth và được nhận riêng.
  Thiếu tham số → vô hiệu hoá nút mở, hiện **“Liên kết đăng nhập bị cắt, hãy thử
  lại”**, **“Sao chép liên kết đầy đủ”** và **“Thử lại”**. Clipboard luôn lấy URI
  đã ghép hiện tại. Thử lại đóng phiên cũ, xoá link cũ và mở PTY mới.
- **Giữ `BackendCredentials.command("antigravity", login=True) → [binary]`.**
  `agy acp --login` in URL một dòng và có lời nhắc dán mã/URL, nhưng chưa chứng
  minh được việc đổi mã thành credential keyring mà probe `status` nhận sau đó.
  Fake CLI tự ghi cờ loggedIn không chứng minh hành vi keyring của CLI thật; do
  task không hoàn tất OAuth bằng tài khoản người dùng, không đổi lệnh bridge.
  Giải pháp ghép/kiểm tra URL và PTY rộng xử lý lỗi độc lập với lựa chọn này.
- Test Dart dùng dữ liệu giả: URL 5 dòng 119 ký tự, `response_type` ở dòng thứ
  ba; nhận từng gói, CRLF/ANSI tách gói; ACP/Claude một dòng; hướng dẫn không bị
  nối; host lạ/URL quá dài; thiếu tham số; mở/copy/retry qua widget. Smoke thật:
  `python3 bridge/tests/survey_login_url.py` tải agy theo manifest SHA-512, chạy
  lệnh bridge trong HOME tạm **nằm trong worktree** với PTY 120 và 1000 cột,
  chặn Keychain, không mở trình duyệt/không gửi mã. Chỉ lưu URL đã thay giá trị
  nhạy cảm bằng ký tự giả, giữ độ dài/ranh giới dòng, trong thư mục survey bị git
  bỏ qua. Từ `app/`, chạy
  `RC_LOGIN_URL_CAPTURE=../bridge/.agy-survey/login-url.json flutter test test/core/agents/cli_login_capture_test.dart`
  để kiểm tra capture bằng parser sản phẩm. Output auth/URL/code/token thật không
  được ghi log hay fixture.

Kiểm chứng thực tế tại worktree 046: agy **1.5.25**, URL **704 ký tự**;
PTY 120 cột ngắt thành **118 / 118 / 118 / 118 / 118 / 114** ký tự, PTY 1000 cột
in một dòng **704** ký tự. Cả hai capture đã thay giá trị nhạy cảm bằng dữ liệu
giả và qua parser Dart với từng gói 13 ký tự; URI ghép khớp đầy đủ và có
`client_id`, `response_type=code`, `redirect_uri`. HOME mới có menu khởi tạo;
script dùng Enter như app để chọn mặc định, chỉ trả lời truy vấn terminal sau đó,
không mở trình duyệt và không gửi mã OAuth. Fixture 5 dòng 119 ký tự dùng cùng
thứ tự tham số thật, bớt hai scope để giữ đúng số dòng được yêu cầu.
`flutter build ios --simulator --debug` thành công, Xcode build **259,2 giây**,
kết quả `app/build/ios/iphonesimulator/Runner.app`.

Helper HTTP của test bridge dùng timeout 30 giây như client app, thay vì 5 giây
ngắn hơn ngân sách probe auth 20 giây. Lượt verify trên máy bận đã gặp timeout ở
`/info` và `/info?auth=false`; điều chỉnh chỉ ngân sách vận chuyển của test,
giữ các assertion trạng thái/nội dung và kiểm tra health không gọi auth probe.

## Cài đặt CLI (chạy qua SSH, có tiến trình hiển thị)

### Nhiều tài khoản Claude và danh sách lớn (task 037, 2026-12-06)

- Bridge **1.1.0** phát hiện config dir mặc định `~/.claude`, biến môi trường
  `CLAUDE_CONFIG_DIR`, các thư mục `~/.claude*` có `projects/` hoặc
  `.credentials.json`, và alias lấy bằng `zsh -ic alias` / `bash -ic alias`
  (mỗi shell tối đa 3 giây). Chỉ parse assignment `CLAUDE_CONFIG_DIR` và tên
  alias, chỉ mở rộng `$HOME`/`${HOME}`/`~`; không thực thi alias, không mở rộng
  biến KEY/TOKEN, không đọc file credential Claude. Các assignment khác bị bỏ qua.
  Cùng đường dẫn canonical được gộp; alias được ưu tiên làm nhãn. Config từ biến
  môi trường/alias phải là thư mục có thật trên server đó; bỏ alias cũ trỏ tới
  thư mục đã xóa. `$HOME_OTHER` không được hiểu nhầm thành `$HOME`.
- `/info.backends[id=claude].accounts` chứa
  `{id,label,configDir,loggedIn?,email?,plan?}`; ID là 16 ký tự đầu SHA-256 của
  đường dẫn canonical. Probe dùng chung `BackendCredentials.status` với 034:
  `CLAUDE_CONFIG_DIR=<config> claude auth status --json`, tối đa bốn probe song
  song, giữ unknown khi lỗi. Email/subscriptionType là các trường cho phép công
  bố, không chuyển tiếp raw auth JSON. `/info?auth=false` vẫn không chờ probe auth.
- Màn CLI lấy cùng dữ liệu qua helper SSH `--auth-action accounts`; từng tài khoản
  có luồng PTY 029 riêng với `--auth-config-dir`, status/login/save đều giữ config
  dir đó. API key/selector của tài khoản bổ sung nằm ở `<config>/remote-cli`,
  tách khỏi credential mặc định của bridge; key/OAuth token môi trường mặc định
  không lọt sang tài khoản khác. Một alias đã đăng nhập cho phép mở Chat dù config
  mặc định chưa đăng nhập; picker Session mới xét tài khoản đã đăng nhập riêng
  của đúng server. Hoàn tất login một tài khoản tải lại email/gói và danh sách
  trạng thái; có thể chọn Để sau cho những tài khoản còn lại.
- Session wire là `<account-id>:<native-uuid>` và có `account`, `accountLabel`,
  `nativeId`; ID app thêm tiền tố backend `claude:`. CLI chỉ nhận UUID native ở
  `--resume`/`--session-id` và user frame; prompt, history, interrupt, quyền đều
  được định tuyến theo session. SQLite bridge cũ được nâng ID và các liên kết
  prompts/messages/auth_rejections cùng lúc để giữ chống gửi trùng và lịch sử.
  HTTP vẫn nhận UUID mặc định cũ. Tùy chọn `projects=` phục vụ embedding/test cũ
  giữ UUID cũ và chỉ một nguồn dữ liệu được chỉ định tường minh.
- `/sessions?backend=claude&limit=200&before=<cursor>&directory=<cwd>&account=<id>`
  giữ response array tương thích. `limit` hợp lệ 1–1000 **cho mỗi tài khoản**;
  header `X-RC-Next-Cursor` chứa cursor opaque với ranh giới `(mtime, id)` riêng
  từng tài khoản, không bỏ sót tài khoản mới/cũ xen kẽ hay mtime trùng nhau.
  Trang rỗng vẫn có thể có cursor nếu các transcript trong trang đang hỏng/dở dang.
  Timestamp mtime có sáu chữ số phần giây cố định để giữ đúng thứ tự khi phân trang
  giữa mốc giây tròn và mốc có phần lẻ.
  `directory` lọc server theo cwd; dựa trên slug project chuẩn Claude và các
  project đã được index để hỗ trợ tên thư mục project cũ/tùy chỉnh.
- Mỗi trang dùng `os.scandir` + `stat`, chỉ lấy transcript UUID ngay dưới thư mục
  project, bỏ subagent. Sắp mtime trước khi đọc; tối đa N metadata/tài khoản,
  đầu 16 KiB + cuối 16 KiB/file. SQLite `claude_metadata` khóa đường dẫn và
  signature `(mtime_ns,size)`, lưu cả cwd/title/model/created/updated, dùng lại
  sau restart. File hỏng không làm mất trang tiếp theo. Mở một session cũ hơn
  trang đầu tra UUID/path trực tiếp, không parse lại cả danh sách.
- `status:active` khi mtime dưới hai phút hoặc `/proc` cho thấy argv của tiến trình
  Claude thuộc user có UUID tương ứng. Hint `/proc` cache hai giây, bỏ PID do bridge
  quản lý, không đọc environ. macOS/host hạn chế `/proc` dùng mtime. Đây là heuristic:
  CLI vừa đóng vẫn có thể hiện active hai phút; UUID không có trong argv có thể
  không được nhận diện khi terminal đang chờ lâu. Bridge không dừng tiến trình
  terminal bên ngoài; interrupt chỉ điều khiển tiến trình mà bridge sở hữu.
- Chat hiển thị nhãn tài khoản cạnh logo, bộ lọc khi server có nhiều tài khoản, dấu chấm
  “Đang chạy ở terminal”, và “Tải thêm” cho Claude. Session mới chọn tài khoản,
  lưu tài khoản dùng gần nhất theo server vào secure storage (chỉ ID, không token).
  Server chỉ có một tài khoản ẩn cả bộ lọc và phần chọn tài khoản ở Session mới;
  hai server mỗi server một tài khoản cũng không tạo bộ lọc giả. Khi xem mọi server,
  nhãn bộ lọc thêm tên server, khóa lọc gồm server/account để không trộn tài khoản.
  Gửi vào terminal Claude đang nghỉ phải xác nhận “Tiếp quản phiên đang mở ở
  terminal?” và giải thích terminal cũ có thể lệch trạng thái; Huỷ không gửi
  request prompt. Bridge trả 409 `session_active` nếu thiếu `confirmActive:true`.
  Terminal bận (`running`/`waiting` hoặc transcript vừa ghi trong 10 giây) trả
  409 `terminal_busy` kể cả đã xác nhận. Bridge đọc lại tín hiệu ngay trước khi
  nhận prompt để chặn terminal bắt đầu chạy sau snapshot/xác nhận. App báo
  “Terminal đang xử lý — chờ xong mới gửi được.” và giữ nội dung trong ô nhập
  hoặc outbox để người dùng gửi lại.
  Hộp thoại hết hạn sau 20 giây để không gửi muộn sau timeout outbox.
- `BridgeSessionClient` cache Future danh sách và quyền trong từng vòng refresh;
  `sessions(dir)`/`sessionStatus` dùng snapshot đó. Controller tải từng nguồn
  backend độc lập, không đưa 300 thư mục bridge vào vòng gọi opencode v1.
  `MultiAgentClient.projects()` gộp thư mục trùng. Mỗi refresh chỉ một GET
  `/sessions`/backend; “Tải thêm” gọi thêm một trang và gộp theo ID. Refresh đầy
  đủ quay về trang đầu. Timeout REST bridge 30 giây; lỗi danh sách được hiển thị
  cùng snapshot cũ. Response giữ cursor cạnh đúng trang, gộp các lần bấm Tải thêm
  đồng thời và bỏ response trang cũ về sau khi đã bắt đầu refresh mới.
  Bootstrap kiểm phiên bản daemon, khởi động lại có xác minh
  khi daemon <1.1.0 kể cả helper login đã upload file mới trước đó.

Đo trên máy dev macOS arm64 bằng `test_multi_account.py` (HTTP loopback có Basic
auth, Python chuẩn, HOME tạm trong worktree; 10.000 transcript/4 config dir, file
nhỏ, khoảng 8 KiB và 51 file JSONL có dữ liệu khoảng 5 MiB, không dùng sparse;
không phải cold disk cache):

| Phép đo | Thời gian |
|---|---:|
| `/sessions` lần đầu, 800 metadata | 0,188 s |
| Lần hai, RAM cache | 0,136 s |
| Restart daemon, SQLite cache | 0,189 s |

Test chặn mọi lần mở `.jsonl` ở lượt sau restart, xác nhận SQLite có đúng 800
metadata ở trang đầu. Test Dart dùng 300 thư mục và hai backend, xác nhận cả
`projects()`/lọc directory/status và refresh controller đều chỉ 1 GET/backend.
Số đo này không thay cho đo trên HP/ổ đĩa thực. Test fake CLI xác nhận config dir,
resume UUID, history, quyền, interrupt và ID trùng nhau giữa bốn tài khoản.
Test HOME độc lập với shell zsh giả kiểm tra server A có bốn tài khoản còn server B
chỉ có `.claude`; kiểm thử widget xác nhận nhãn/bộ lọc/picker không đi theo server A
khi đổi sang B, chọn lại tài khoản gần nhất đúng server, và login PTY đúng config.
Chạy lại số đo bằng `python3 -m unittest discover -s bridge/tests -p test_multi_account.py -v`.
Nghiệm thu tại worktree 037 ngày 2026-12-06: `scripts/verify.sh` xanh (Dart 773
test qua, 1 skip; Python 70 test, 2 skip). `flutter build ios --simulator --debug`
thành công, Xcode build 13,7 giây, kết quả `app/build/ios/iphonesimulator/Runner.app`.

### Dọn dẹp và giải phóng dung lượng (task 045, 2026-12-06)

- Bridge **1.2.0** công bố `capabilities.archive:true` cho Claude/Antigravity và
  `diskCleanup:true` cho Claude. Bảng `session_flags` dùng ID đã namespace tài khoản;
  lưu trữ không thêm phiên terminal vào bảng phiên do app sở hữu, không làm đổi
  `origin`, mtime hoặc bytes transcript. SSE `session.updated` đồng bộ cờ giữa
  các thiết bị. App đọc cả hai danh sách (cursor độc lập), dùng cờ server làm
  nguồn sự thật; bridge cũ tiếp tục dùng cờ cục bộ. `Đã lưu trữ` xem/mở/khôi phục
  được cho cả ba CLI. Không tự di chuyển cờ lưu trữ cũ trên thiết bị lên server.
- Extractor metadata có `metadataVersion:3`. Cache SQLite thiếu/sai phiên bản
  hoặc thiếu `origin/state` được tính lại. Tiêu đề bỏ các user record `isMeta`,
  sidechain và các tiền tố `<local-command-caveat>`, `<command-name>`,
  `<command-message>`, `<command-args>`, `<local-command-stdout>`,
  `[Request interrupted`; dùng yêu cầu thật đầu tiên, hoặc
  `Claude Code · <basename cwd>`. Giữ `custom-title` do người dùng đặt. Nếu preamble
  dài hơn cửa sổ đầu 16 KiB, stream record có giới hạn kích thước đến yêu cầu thật
  đầu tiên rồi cache; phân loại lượt cuối vẫn chỉ dùng cửa sổ đầu/cuối 16 KiB.
- Trong Chat: `Sửa → Dọn dẹp`; khi lọc một server có nút trực tiếp. Màn lane/server
  và `Sửa server` cũng có nút. Lọc mọi server/một server, CLI, quá 1/3/7 ngày
  (mặc định 24 giờ). Xem trước số phiên trên **các trang đã tải**, có nút tải thêm;
  chỉ phiên finished/stopped hoặc opencode idle/error có thời gian rõ ràng.
  Loại phiên running/waiting/busy/active, ghim, đang mở trong app, outbox chưa gửi
  hoặc chưa đọc được. Kiểm tra lại trước mỗi PATCH; opencode còn tải lại trạng thái
  và yêu cầu quyền/câu hỏi. Server opencode cũ bị bỏ qua có giải thích. Kết quả
  giữ danh sách thao tác thành công để **Hoàn tác**; lỗi không dừng cả lô.
- Thay đổi quy tắc 042: finished/stopped không phải app, quá **24 giờ** vào nhóm
  `Đã xong · N`; app chỉ sau 7 ngày. Phiên tương tác trong 7 ngày vẫn ở danh sách
  chính. Cài đặt riêng từng server trong Dọn dẹp: 6 giờ/24 giờ/3 ngày/7 ngày/không
  bao giờ. Đây chỉ là cách gom danh sách, không lưu trữ hay xoá tự động. Nhãn dự
  án lấy từ directory của session; `/.worktrees/<id>` trả tên trước `.worktrees`,
  thư mục thường trả basename, `/` giữ `/`.
- `Giải phóng dung lượng` tách biệt lưu trữ. Quét một trang session/lần (100 mặc
  định; tối đa 1000); tái sử dụng metadata đã có để bảo vệ trạng thái. Kích thước
  chỉ `lstat/scandir`, không đọc nội dung tạo phẩm. `diskBytes` cộng transcript,
  thư mục cùng UUID, `file-history/<UUID>`, `session-env/<UUID>`, todo đúng UUID và
  `jobs/<job-id>/tmp` có liên kết UUID chính xác trong state metadata (tối đa 64 KiB).
  Cache kích thước 30 giây theo inode/mtime/size; trước xoá luôn đo lại không cache.
- UI nhóm theo dung lượng giảm dần: tạo phẩm `jobs/*/tmp`,
  `subagents/tool-results`, transcript của phiên đã lưu trữ. Hiện số phiên, tổng
  byte, từng mục nhận diện bằng tiêu đề/ID và lý do khoá. Mặc định chỉ chọn tạo
  phẩm đủ điều kiện; transcript phải được lưu trữ và chọn rõ ràng. Xác nhận có
  số mục, dung lượng và **không thể hoàn tác**. Bổ sung đặc tả về xoá có kiểm soát
  được ưu tiên so với dòng ngoài phạm vi xoá transcript trong đặc tả ban đầu.
  Không xoá file-history/session-env/todos hay worktree của agent; chỉ tính dung
  lượng, vì chưa có đủ bằng chứng đây là dữ liệu tái sinh an toàn.
- Phạm vi xoá được tạo từ metadata đúng config tài khoản 037, không nhận đường
  dẫn từ client; token xem trước hết hạn sau 10 phút và mất khi restart. Từ chối
  `..`, symlink (kể cả thành phần trung gian), tài khoản/chủ sở hữu khác, inode/
  mtime/bytes đã đổi. Xoá qua directory fd với `O_NOFOLLOW`, từng file/từng thư mục
  chính xác; không dùng shell hoặc glob xoá. Kiểm tra trạng thái/quyền ngay trước
  xoá, file transcript/thư mục con đang được mở bởi CLI, ghim/outbox/phiên mở từ
  client. macOS dùng `lsof` của đúng UID (bao gồm process tên node/version), Linux
  kiểm tra fd của Claude thuộc UID; không kiểm tra được thì khoá thao tác.
- Job chỉ xoá khi state đã completed/finished/stopped/failed/cancelled/done và
  state/thư mục/tệp con không mới trong 2 phút. Job chưa liên kết session vẫn
  hiện kích thước nhưng bị khoá. Mỗi trang quét tối đa 1000 job/account,
  `jobsTruncated:true` báo danh sách chưa đầy đủ; cây tạo phẩm quá 20.000 entry bị
  từ chối. Chưa đo/xoá tạo phẩm opencode/Antigravity vì chưa có ánh xạ rẻ, chắc chắn.
- Mỗi kết quả gồm số mục thành công, byte file thực tế mất đi (đo trước/sau), lỗi
  từng token không có đường dẫn/tên tệp; đo riêng ổ trống trước/sau bằng
  `shutil.disk_usage` ngay trên server (không cần thêm SSH `df`). Dung lượng ổ trống
  có thể khác tổng byte file do filesystem và tiến trình khác. Lưu trữ giữ nguyên
  hội thoại; xoá thật đúng các mục đã xác nhận là không thể hoàn tác. Không log
  tiêu đề/nội dung/đường dẫn của mục. Task 045 chưa bật tự lưu trữ hoặc tự xoá nền;
  tự lưu trữ theo thời gian được bổ sung bởi 057 bên dưới. Không tự xoá nền.
- Phạm vi task chỉ app/bridge/test/thiết kế. `ship.sh`, `oc-archive.py --merged`,
  `status.sh` và ghi chú merge tay trong `WORKFLOW.md` thuộc điều phối như đặc tả.
  Dữ liệu thật ở ngoài worktree không được truy cập: chưa có phép đo mới số phiên
  Mac theo CLI/trạng thái hoặc xác nhận trên 7 transcript thật. Các số 148 MB
  transcript, 107 MB thư mục con, 9 MB file-history, 951 MB jobs (khoảng 1,2 GB)
  là dữ liệu đầu vào người dùng cung cấp, **không phải kết quả thực thi task**.

### Tự lưu trữ Claude/Antigravity sau thời gian im lặng (task 057, 2026-12-06)

- Bridge nhận `--auto-archive-minutes N`, mặc định **5**, **0** tắt. `/info` thêm
  `autoArchiveMinutes`. Không có kho cài đặt bridge chung nên cấu hình bằng cờ
  dòng lệnh; không thêm `/settings`. `--auto-archive-dry-run` chỉ đếm ứng viên,
  không đổi cờ archive/restore. Helper nhận diện listener chấp nhận đúng các cờ
  mới hợp lệ, vẫn từ chối đối số lạ, lặp, script hoặc cổng khác.
- Bộ tự lưu trữ chạy cùng `refresh_snapshot(refresh=True)` của tick **300 giây**
  056 và kéo làm mới `refresh=1` (giữ coalescing/throttle 3 giây). Cold list chỉ
  tạo snapshot, để Chat kịp gửi heartbeat trước lượt tự lưu trữ đầu tiên. Không
  thêm thread/timer phía bridge. Tái sử dụng danh sách `(ID,mtime)` và snapshot
  tiến trình/sổ phiên/job 048/056; không gọi extractor metadata hoặc đọc transcript.
  Mỗi lô đổi tối đa **200** phiên, giao dịch riêng từng phiên dưới khoá ngắn;
  kiểm lại mtime ứng viên bằng stat, lỗi một phiên bỏ qua. Log một dòng tổng số
  thay đổi và chế độ dry-run, không có tiêu đề, ID, nội dung, argv/env/token.
- Chỉ xét Claude/Antigravity không còn bất kỳ tín hiệu sống nào: sổ phiên còn
  PID/procStart hợp lệ (kể cả interactive idle), headless, `agy active`, runtime
  còn tiến trình hoặc giữ lượt/busy/stopping, pending permission/job waiting.
  Không lưu trữ nếu probe tiến trình thất bại. Archive thủ công dùng cùng chặn
  runtime, ngoài chặn 045 đã có. Tiến trình bridge **đã rảnh** được reaper cũ đóng
  sau `min(idle_seconds, N phút)` khi bật tự lưu trữ; không đóng lượt busy.
  Do đó phiên hết hoạt động thường được lưu trữ trong khoảng 5–10 phút; phiên
  còn tiến trình ngoài bridge luôn được giữ dù không ghi transcript.
- Hoạt động cuối là max mtime Claude / `updatedAt` ACP và cột `MODIFIED` agy /
  `updatedAt` bridge / thời điểm bridge nhận tin mới hoặc chấp nhận tin gửi.
  Mốc thực nhận tin được giữ trong `session_flags.activity_at`; đọc lại lịch sử
  và heartbeat không tạo hoạt động mới. Summary agy thiếu thời gian giữ mốc chưa
  biết (epoch 0), không tự coi mỗi lần đọc là tin mới hoặc lưu trữ khi thiếu mốc.
  `session_flags` migrate thêm `archived_by`,
  `archived_at`, `restored_at`, `archive_activity`, `restore_hold`, `viewed_at`.
  Các cờ cũ được giữ; watermark cho cờ archive cũ lấy thời điểm migration.
- Lưu trữ tự động trả `archivedBy:"auto"`, thủ công trả `"manual"`, cùng
  `archivedAt`. `PATCH archived:false` ghi `restoredAt` và tính lại N phút từ
  lúc khôi phục: không phát sinh hoạt động hay lượt xem thì tự lưu trữ lại; có
  hoạt động mới thì tính từ hoạt động đó. Mốc này bền qua restart. Prompt mới vào phiên archived tự khôi phục ngay; workflow
  `--resume` đổi mtime/agy MODIFIED cũng tự khôi phục trong scan hoặc lần đọc
  phiên tiếp theo. Khôi phục tự động ghi `restoredAt`, không đặt hold thủ công.
  Mọi thao tác chỉ ghi SQLite bridge; không sửa/xoá/di chuyển transcript.
- `POST /sessions/{id}/view` chỉ nhận ID từ URL, trả `{ok:true}`. Chat gửi khi mở,
  khi trở lại foreground và mỗi **2 phút** còn đang xem; ngừng khi rời Chat,
  TickerMode ẩn hoặc app vào nền. GET phiên/messages cũng gia hạn viewed_at;
  lần xem cách hiện tại **≤ N phút** loại khỏi tự lưu trữ. Bridge cũ không có
  `autoArchiveMinutes` thì app không gọi endpoint mới.
- App giữ nhãn/thời điểm archive qua snapshot, SSE và phân trang, hiện **“Tự
  lưu trữ lúc …”** / **“Do bạn lưu trữ”** và nút **Khôi phục** trên mỗi dòng.
  Cờ ghim chỉ ở thiết bị nên chọn cách ít thay đổi: controller gặp phiên ghim
  có `archivedBy:auto` trong snapshot/SSE thì PATCH khôi phục, kể cả khi preference
  ghim tải xong muộn hơn danh sách. Không khôi phục cờ manual hoặc thiếu nguồn.
  Khi thiết bị chưa kết nối, bridge chưa biết ghim; phiên sẽ trở lại khi app
  nhận trang chứa nó. Màn server `/servers/{id}` và danh sách lọc một server hiện
  cấu hình đọc-chỉ **“Tự lưu trữ sau 5 phút không hoạt động”** (hoặc “đang tắt”).
  Giữ Dọn dẹp 045 cho phiên cũ/lô chưa xử lý và chức năng dung lượng; giữ nhóm
  Đã xong 042 làm lưới an toàn khi tắt tự động hoặc bridge cũ.
- OpenCode giữ cơ chế archive theo task khi `ship.sh → oc-archive.py`; Claude/
  Antigravity archive theo thời gian im lặng. Ghi chú tương ứng trong WORKFLOW.md
  thuộc điều phối, ngoài phạm vi file của agent 057.
- Test dùng đồng hồ giả, không sleep để chờ 5 phút; xác nhận bytes/mtime transcript
  không đổi, chặn mọi lần mở `.jsonl` trong scan, 10.000 transcript với lô 200,
  restart/migration/khôi phục/heartbeat/cấu hình 0/lỗi cục bộ và log không có nội
  dung. Dữ liệu CLI thật của người dùng nằm ngoài worktree được cho phép nên
  **không truy cập hoặc bật archive trên dữ liệu đó trong task này**; nghiệm thu
  số phiên trước/sau và PID Claude hiện tại cần điều phối thực hiện trong phạm vi
  dữ liệu thật được cấp quyền riêng.

### Phiên đáng quan tâm và nhóm Đã xong (task 042, 2026-12-06)

Quy tắc gom và lưu trữ dưới đây là lịch sử 042; thay đổi hiện hành ở mục 045 trên.

- `origin` ưu tiên **có ID trong bảng `sessions` hoặc `prompts` của bridge →
  `app`**, kể cả session terminal được app tiếp quản, sau restart và theo namespace
  tài khoản 037. Bridge chạy `claude -p` nên chính session người dùng tạo trong app
  cũng ghi `entrypoint:sdk-cli`; chỉ nhìn `entrypoint` sẽ phân loại sai.
  Transcript chưa từng tương tác qua app mới suy từ `entrypoint`: `cli` →
  `terminal`, `claude-desktop` → `desktop`, `sdk-cli` → `background`, thiếu/khác →
  `terminal`. `background` mô tả nguồn headless, không khẳng định công việc đã xong.
- `state` ưu tiên yêu cầu quyền đang chờ → `waiting`, rồi runtime `busy` hoặc
  hint `active` 037 → `running`, bridge `error` → `stopped`. Khi không có các dấu
  hiệu đó, metadata lượt cuối xác định: `tool_use` chưa có `tool_result`,
  `isApiErrorMessage`, lỗi hoặc interrupt rõ ràng → `stopped`; assistant có text
  kết thúc bình thường, không còn tool chưa trả kết quả → `finished`; user mới,
  reasoning đơn thuần, tool đã trả kết quả nhưng chưa có câu trả lời cuối hoặc
  dữ liệu không đủ → `idle`. Nhận marker chuẩn `[Request interrupted by user…]`,
  không dò từ khoá trong câu trả lời hay nội dung tool để đoán lỗi.
- Phân loại chỉ dùng **cùng đầu 16 KiB + cuối 16 KiB** 037 đã đọc. Không mở thêm
  lịch sử khi liệt kê, không vượt khoảng đọc để tìm bằng chứng. Khoảng trống
  giữa đầu/cuối reset bộ suy trạng thái; record cuối chưa ghi xong trả `idle`.
  Bỏ subagent/sidechain. Hint `active` giữ nguyên giới hạn của 037: phiên vừa đóng
  vẫn có thể báo `running` tối đa hai phút trên macOS.
- `claude_metadata.value` lưu thêm hai field theo signature cũ `(mtime_ns,size)`.
  Cache 037 thiếu field được đọc lại một lần trong ngân sách của trang; từ lần
  sau/restart dùng SQLite bình thường. Bridge lưu trạng thái hoàn tất/dừng/lỗi
  của lượt app vào metadata `sessions`, để reaper/restart không mất dấu. Bắt đầu
  lượt mới xoá kết luận lượt cũ; không lưu một khẳng định `running` bền khi daemon
  không còn sống. SSE `session.status.data` thêm `state`, tương thích client cũ.
- Antigravity dùng nguồn/trạng thái nếu summary ACP cung cấp metadata rõ ràng;
  không có nguồn thì `terminal`, không có bằng chứng kết thúc thì `idle`.
  Session thuộc bridge vẫn là `app`, trạng thái lấy runtime/quyền/kết quả lượt
  đã lưu. Không gọi `session/load` hay giải mã database native để phân loại.
- Màn Chat giữ `running`/`waiting`, phiên được ghim, phiên app còn mới, phiên
  `terminal`/`desktop` còn mới, và phiên người dùng vừa mở/gửi tin trong **7 ngày**
  ở danh sách chính. `background` đã `finished`/`stopped` và mọi phiên không hoạt
  động **quá 7 ngày** vào nhóm mặc định thu gọn **“Đã xong · N”**. Background
  `idle` còn mới giữ ở danh sách chính vì thiếu bằng chứng đã xong. Ghim hoặc mở
  lại phiên trong nhóm đưa nó ra danh sách chính; bỏ ghim khi hết thời gian gần
  đây có thể đưa phiên trở lại nhóm. Không đặt cờ lưu trữ tự động.
- Tìm kiếm áp dụng trước khi chia nhóm và tự mở các kết quả trong “Đã xong”;
  lọc server/CLI/tài khoản áp dụng cho cả hai nhóm. “Tải thêm” giữ nguyên cursor
  và chỉ nạp một trang khi người dùng yêu cầu; N là số phiên đã nạp và khớp bộ lọc.
  `origin`/`state` đi qua model, snapshot, SSE và trang nạp thêm. Server cũ thiếu
  một trong hai field giữ danh sách như trước; enum mới chưa biết được bỏ qua.
- Cờ ghim/lưu trữ cục bộ hiện có được giữ; `lastInteractedAt` bổ sung vào cùng
  secure storage theo `(serverId, backend/sessionId)`, chỉ chứa thời gian mở/chấp
  nhận tin người dùng, không có text. Việc chọn phiên từ deep link cũng cập nhật
  mốc này. Lưu trữ thủ công chuyển vào nhóm lưu trữ riêng. Bộ đếm session chính
  loại nhóm “Đã xong”; số đang chạy tính cả `active`, phiên bridge chờ quyền chỉ
  tính vào “chờ bạn”. Hành vi lưu trữ/phân loại và cách đếm opencode giữ nguyên.

Đo cùng bài kiểm thử HTTP Basic của 037, 10.000 transcript/4 config dir, trang đầu
800 metadata, có 51 file khoảng 5 MiB, dữ liệu thật được ghi trong HOME tạm của
worktree (không phải phép đo cold disk cache):

| `/sessions` | Trước 042 | Sau 042 |
|---|---:|---:|
| Lần đầu | 0,184 s | 0,191 s |
| RAM cache | 0,143 s | 0,137 s |
| Restart/SQLite cache | 0,184 s | 0,183 s |

Ngưỡng kiểm thử 037 được giữ: lần đầu <5 s, RAM cache và restart <1 s. Test restart
cấm mở transcript và xác nhận 800 metadata trong SQLite; kiểm thử Dart 300 thư mục
vẫn xác nhận một GET `/sessions`/backend/refresh.
Nghiệm thu worktree 042: `scripts/verify.sh` xanh, Dart **806 test qua, 1 skip**;
Python **79 test, 3 skip** (các smoke opt-in không chạy).
`flutter build ios --simulator --debug` thành công trong một lượt, Xcode build
**61,3 giây**, kết quả `app/build/ios/iphonesimulator/Runner.app`.

**Giới hạn kiểm tra máy thật trong task 042:** mọi truy cập file bị giới hạn vào
worktree 042, trong đó không có snapshot metadata của `~/.claude/projects` hay DB
bridge thật. Vì vậy chưa đo phân bố `origin`/`state` trên Mac và chưa xác định
thư mục/thời điểm của sáu phiên `sdk-cli` ngoài phiên app đã được mô tả trong đặc
tả. Phân bố `entrypoint` 45 cli / 10 desktop / 7 sdk-cli / 1 thiếu là thông tin
đầu vào của task, không phải kết quả chạy mới và không thể thay cho phân bố
`origin` sau khi đối chiếu `sessions`/`prompts`. Không suy đoán nội dung/nguồn
của sáu phiên này và không truy cập checkout khác.

### Phiên workflow và quét nhẹ (task 056, 2026-12-06)

- Quy tắc này thay chính sách quét mỗi request và timer danh sách 15 giây của
  048. Bridge giữ chỉ mục transcript và snapshot sổ sống/jobs/tiến trình/agy.
  Lần GET danh sách đầu tiên khởi tạo snapshot; một thread nền duy nhất làm mới
  mỗi 300 giây. `GET /sessions?refresh=1` chờ quét xong, gộp các yêu cầu đồng thời,
  cách hai lượt quét thật ít nhất 3 giây. GET thường đọc snapshot, không gọi
  `ps`, agy hay duyệt thư mục. Phân trang vẫn đọc metadata lười theo ngân sách
  037 và cache SQLite; `X-RC-Scanned-At` và `/info.scannedAt` là thời điểm quét UTC.
  `/info.processSignals:true` quảng bá nhận diện tiến trình cho client mới;
  server thiếu cờ/header tiếp tục dùng trạng thái và đường gửi OpenCode native.
- Mỗi lượt quét chỉ gọi một `ps` của UID hiện tại (Darwin/Linux, timeout 2 giây,
  `LC_ALL=C`); thời điểm khởi động đó cũng xác minh `procStart` theo 052. Chỉ giữ
  pid/ppid/start/backend/cờ headless và ID sát cờ `--session-id/--resume/-r`,
  `agy --conversation`, hoặc `opencode run --session/-s`. Không giữ/log/trả raw
  argv, prompt, env hoặc output lỗi. Với Claude mới chưa có ID, chỉ ghép khi cwd
  từ `lsof` và transcript ghi sau lstart là duy nhất; trường hợp mơ hồ bỏ qua.
- PID runtime app và toàn bộ cây con của chúng bị loại khỏi tín hiệu ngoài app.
  Runtime busy vẫn `session_busy`; runtime idle vẫn gửi được. Workflow resume
  đúng phiên app giữ `origin:app` và thêm `liveKind:headless`. Mồ côi sau restart
  được coi là workflow. Ancestor gần nhất có phiên chắc chắn thành
  `parentSessionId`; app ghi “con của <tiêu đề cha>”, không trộn với subagent ẩn.
- Sổ interactive và tiến trình gắn ID ưu tiên hơn transcript. Mtime dưới hai
  phút chỉ là dự phòng nếu lượt cuối chưa kết thúc rõ ràng, kể cả khi sổ
  interactive tồn tại nhưng rỗng. Metadata v4 nhận `result`, assistant kết thúc
  bình thường, lỗi và interrupt; không coi kết quả vừa ghi là đang chạy. Giữ
  trạng thái 7 giây khi mất tín hiệu sống để tránh nháy lúc chuyển bên điều khiển;
  kết quả/dừng do chính runtime app xác nhận kết thúc ngay. Giữ ngữ nghĩa job
  blocked/waiting và origin app bền của 042/045.
- Tab Chat tải snapshot khi vào tab/kết nối lại; kéo xuống gọi `refresh=1`, có
  spinner và “Đang quét…”, thời điểm “Cập nhật lúc HH:mm”. Lỗi giữ danh sách cũ.
  Chỉ phiên đang mở đọc lại lịch sử/trạng thái mỗi 4 giây khi live, dừng khi hết
  live/rời màn/background. GET riêng phiên kiểm tra tiến trình/sổ của phiên đó
  ngoài khóa chung và không khởi chạy `--resume` để xem. Bridge cũ thiếu trường
  mới vẫn dùng trạng thái cũ và tải lại khi kéo xuống.
- Nhãn “Đang chạy (workflow)” và nguồn workflow bổ sung terminal/desktop/app;
  terminal Claude dùng banner nghỉ/bận và xác nhận tiếp quản theo task 071.
  Headless dùng cùng `confirmActiveSend/confirmActive` với cảnh báo ghi chồng
  transcript, gợi ý chờ tiến trình cũ tự thoát. OpenCode bổ sung tín hiệu tiến
  trình vào phiên lấy từ server native, cả cấu hình chỉ OpenCode; `--continue`
  không có ID chắc chắn và tiến trình đã thoát dùng trạng thái server native.
  Không dừng headless ngoài bridge, kể cả qua bộ tự dừng lane không phản hồi.
- Cowork-local là tùy chọn chưa bật: giới hạn file của task chỉ cho phép worktree,
  không thể xác minh cấu trúc HOME thật. Không mở `local_*.json`, thông tin tài
  khoản Cowork, credential, env tiến trình hay peerToken. Smoke haiku riêng ở
  `bridge/tests/headless_smoke.py` dùng HOME/config tạm trong worktree, một lượt
  `sleep 20`, ngân sách 0,05 USD và timeout cứng 60 giây; không sao chép credential
  hay in output CLI. Kết quả chỉ báo số trạng thái của phiên thử trong HOME đó,
  không đại diện cho toàn bộ phiên trên Mac.

Nghiệm thu worktree 056: verify xanh (992 Dart qua/2 skip, 144 Python/3 skip),
build iOS simulator debug thành công (Xcode 46,8 giây). Bài 10.000 transcript:
cold 0,380 s, snapshot 0,011 s, restart 0,378 s. Smoke haiku chưa chạy được vì
`claude` không có trong PATH môi trường thực thi; wrapper CLI giả có PID thật
đã qua chuyển `running → finished`. Chi tiết: `bridge/tests/headless_smoke_evidence.md`.

### Trạng thái chính thức và tự làm mới (task 048, 2026-12-06)

- Mỗi config Claude đã phát hiện ở 037 có index metadata riêng cho `sessions/`
  và `jobs/`. Cache tên file theo inode/mtime thư mục; kiểm tra signature
  inode/mtime/size/ctime của từng file để vẫn nhận cập nhật ghi tại chỗ. Số lần
  đọc JSON trạng thái phụ thuộc số phiên sống/job, không phụ thuộc 10.000 transcript.
  PID được kiểm tra lại ở mỗi snapshot bằng `kill(pid, 0)` và `ps -o lstart= -p`;
  `LC_ALL=C` cố định định dạng. So sánh `procStart` theo epoch, sai số tối đa hai
  giây; nhận epoch giây/millisecond, RFC 3339 hoặc chuỗi lstart (quy tắc múi giờ
  cập nhật ở mục 052 dưới đây). PID chết,
  PID tái sử dụng, metadata hỏng hoặc thiếu thời điểm khởi động đều không là live.
- Khi sổ `sessions/` đọc được, heuristic mtime/argv của 037 bị vô hiệu cho các
  phiên không có bản ghi sống. Live `busy` → `status:active,state:running`, live
  `idle` → `status:idle,state:idle`; cả hai có `liveOnTerminal:true` và `liveKind`
  nếu CLI cung cấp. Phiên mới chưa có transcript vẫn hiện từ `cwd`/ID của sổ sống,
  với tiêu đề mặc định Claude Code; không cần đọc hội thoại để phát hiện phiên đó.
  Tiến trình do bridge sở hữu bị loại khỏi sổ terminal; runtime/quyền của bridge
  tiếp tục là nguồn trạng thái cho lượt app. Chỉ khi thư mục thiếu/không đọc được
  mới giữ phương án dự phòng mtime và hint `/proc` của CLI cũ.
- Job chỉ được ghép khi có `sessionId` UUID rõ ràng hoặc `linkScanPath` trỏ tới
  transcript UUID bên trong cùng config canonical. Không liên kết theo cwd, tiêu
  đề hay suy đoán nội dung. Chỉ chiếu các field `state,detail,needs,tempo` cùng
  hai định danh liên kết; không giải mã/lưu các giá trị output hay tokens. Nếu có
  nhiều job cho một session, dùng file cập nhật gần nhất. `blocked` hoặc `needs`
  thành `waiting`; `done/stopped` thành `finished/stopped` khi không có lượt live
  busy/runtime busy mới hơn đang chạy. `waitingFor` lấy needs/detail, che URL mọi
  scheme, chuỗi giống token, bearer/key/secret rồi giới hạn 200 ký tự. Không thêm
  thẻ duyệt giả: yêu cầu của job cần xử lý tại CLI nơi nó đang chạy.
- Antigravity lấy bổ sung trạng thái bằng cùng binary/env credential đang dùng:
  `agy conversations list --limit 0`, stdin đóng, timeout 3 giây, cache 3 giây.
  Chỉ chạy khi probe chung đã xác nhận `loggedIn:true`; unknown/false không gọi
  lệnh list để tránh chờ OAuth. Lệnh chạy trước khóa chung của bridge, có khóa
  riêng chống chạy trùng; GET session dùng cache và cập nhật nền ngoài khóa.
  Parser xác nhận đủ năm cột ID/STATUS/SIZE/MODIFIED/TITLE và UUID đúng cột,
  không tìm từ active/idle trong tiêu đề. Active → running/live; idle, timeout,
  lỗi hoặc định dạng lạ giữ phân loại từ nguồn sẵn có. Không gửi prompt/model.
  Phiên native từng được app tiếp quản mà đang live đọc lịch sử ACP mới thay vì
  chỉ dùng snapshot cũ trong SQLite.
- App dùng timer 15 giây khi tab Chat đang hiển thị và app foreground. Timer dừng
  ở tab khác, khi offstage hoặc app xuống nền; cache Future 037 dùng chung một
  request `/sessions`/backend cho mỗi tập thường/lưu trữ (045), bridge cũ chỉ một
  tập. Vòng tiếp theo chỉ lên lịch sau khi request
  xong; lỗi tăng khoảng chờ 30/60/120 giây và thành công quay về 15 giây. Refresh
  nền giữ snapshot, vị trí cuộn, các trang đã tải thêm và cursor; không bật thanh
  loading và không tải lịch sử từng phiên bridge để dựng danh sách.
- Dòng live ghi “Đang chạy ở terminal”; phiên live idle có thêm “Đang nghỉ” và
  không cộng vào số đang chạy. Chat Claude nghỉ có banner “Phiên đang mở ở
  terminal. Gửi tin sẽ tiếp quản phiên; terminal cũ có thể lệch trạng thái.”;
  khi bận ghi “Terminal đang xử lý — chờ xong mới gửi được.”. Chat poll
  lịch sử/trạng thái mỗi 4 giây trong cùng điều kiện hiển thị và
  foreground, dừng ngay khi hết live/rời màn. Cơ chế merge lịch sử/phân trang hiện
  có giữ các tin cũ và vị trí cuộn. Terminal nghỉ nhập/gửi được sau `confirmActive`;
  `running`/`waiting` hoặc transcript thay đổi trong 10 giây bị chặn bằng
  `terminal_busy`, không mở hộp xác nhận nếu app đã biết bận. Chỉ PID tương tác
  còn sống không đủ để suy đang chạy; sổ busy/job và mtime xác định lượt bận.
  Sau tiếp quản, `--resume` thuộc bridge và nguồn lưu bền là `origin:app`; banner
  terminal tắt ngay khi không còn nhận diện tiến trình terminal. Bridge không
  dừng hay can thiệp tiến trình ngoài app. Workflow vẫn có banner chỉ xem và
  hợp đồng xác nhận cũ. Antigravity/OpenCode giữ hành vi gửi hiện có vì tín hiệu
  live chưa phân biệt nghỉ/bận đáng tin như Claude. Không suy phiên live
  đang dùng tool là phiên cần phục hồi lượt quyền bị gián đoạn.
- Running/waiting/stopped/finished/idle có biểu tượng và nhãn riêng; waiting có
  waitingFor nếu có. Bộ đếm chỉ cộng running và waiting vào từng nhóm tương ứng.
  Live idle vẫn giữ ở danh sách chính; ngưỡng nhóm “Đã xong” và nhãn dự án của 045
  còn hiệu lực. Refresh giữ cả hai cursor thường/lưu trữ và các trang đã tải.
  Mọi phiên live, kể cả idle hoặc có job done, đều bị chặn khỏi lưu trữ/dọn dẹp
  ở app và bridge; trước xoá kiểm tra lại tín hiệu sống, giữ các lớp bảo vệ 045.
  Trường mới vắng mặt giữ hành vi server cũ, client cũ tiếp tục đọc status cũ.
- Mọi nguồn trạng thái mới chỉ mở read-only từ config canonical đã biết, đi từng
  thành phần qua directory fd và `O_NOFOLLOW`, kiểm tra regular file và giới hạn
  kích thước. Bỏ qua symlink, file lỗi và metadata không hợp lệ. Không mở `*.key`,
  không truy cập giá trị peerToken/messagingSocketPath, không log output CLI,
  hội thoại hay nội dung job; không ghi/xóa trong sổ sessions/jobs của Claude.

Kiểm thử 048 dùng config giả trong worktree, PID `sleep` thật và lstart thật,
PID đã thoát/PID sai thời điểm, job có/không có liên kết, redaction/truncation,
guard cấm mở `.key`, symlink thoát config, agy giả và timeout/chưa đăng nhập.
Kiểm thử widget dùng thời gian giả để xác nhận lifecycle/tab, chống chồng request,
backoff, banner/poll 4 giây, xác nhận gửi, nhãn và bộ đếm. Bài 10.000 transcript/4
config của 037 vẫn qua ngưỡng (đo khi chạy song song test Dart: cold 1,207 s,
warm 0,755 s, restart/SQLite 0,757 s; 800 metadata).

**Giới hạn xác minh dữ liệu thật:** chỉ được truy cập file trong worktree 048 theo
prompt và AGENTS.md. Không có snapshot `~/.claude/sessions`, jobs hay bảng agy thật
trong worktree, nên không đọc HOME thật/Keychain, không chạy CLI có thể đọc các
đường dẫn đó và không báo phân bố trạng thái Mac/PID Claude thật như kết quả đã
  đo. Cần lượt nghiệm thu có quyền đọc đúng các nguồn đó để bổ sung số liệu thực.

### Múi giờ procStart của Claude (task 052, 2026-12-06)

- `procStart` dạng `%a %b %d %H:%M:%S %Y` trong sổ Claude là **UTC**, dù chuỗi
  không ghi múi giờ. Kiểm chứng trên **Claude Code 2.1.337, macOS, UTC+7
  (Asia/Saigon)** do điều phối cung cấp: pid 9085 ghi
  `Sun Dec  6 01:14:22 2026`, còn `LC_ALL=C ps -o lstart= -p 9085` in
  `Sun Dec  6 08:14:22 2026`. Đây là hai cách biểu diễn cùng thời điểm, chênh bảy
  giờ trên mặt đồng hồ; không phải bằng chứng PID tái sử dụng.
- Bridge phân tích chuỗi trong sổ bằng `calendar.timegm` (UTC), còn `ps` dùng
  `time.mktime` (giờ địa phương). Để tương thích phiên bản Claude/hệ điều hành
  khác, chấp nhận nếu cách hiểu UTC **hoặc** địa phương của `procStart` cách
  epoch thật của PID không quá **2 giây**. Từng cách chuyển đổi được bảo vệ lỗi
  riêng, nên giờ địa phương ở biên DST không làm mất ứng viên UTC. Epoch giây/ms
  và ISO 8601 có `Z`/offset giữ cách phân tích cũ, không bị diễn giải lại múi giờ.
  PID chết hoặc cả hai ứng viên sai thời điểm vẫn không là live.
- Mỗi `ClaudeSignals` giữ `proc_start_mismatches`: số session bị bỏ qua vì lệch
  `procStart` ở snapshot gần nhất, chỉ xét ID hợp lệ và PID sống có thời điểm
  khởi động đọc được. Giá trị thiếu/hỏng cũng tính khi PID sống; bỏ PID do bridge
  quản lý, ID hỏng và session có PID khác đã xác minh sống. Reset mỗi snapshot,
  không cộng lặp khi poll. `/info` và `/info?auth=false` trả tổng các config ở
  `diagnostics.claudeProcStartMismatches`, kể cả khi cache auth còn hiệu lực;
  trước snapshot đầu tiên là 0. Chẩn đoán có thể hiện “n phiên bị bỏ qua vì
  procStart lệch”. Đọc `/info` không quét lại sổ, không gọi thêm `ps` và không log
  nội dung bản ghi.
- Test đặt `TZ` và gọi `time.tzset()` cho `Asia/Saigon`, `America/Los_Angeles`,
  `UTC`, `Asia/Kolkata` (+5:30), khôi phục TZ sau mỗi lượt. Bao gồm chuỗi UTC/
  địa phương, ngưỡng ±2/±3 giây, PID tái sử dụng, epoch/ISO có offset, giờ DST
  thiếu/lặp, lỗi chuyển đổi địa phương, PID `sleep` thật với chuỗi UTC đúng định
  dạng Claude, và số đếm `/info` qua cache. Mọi sổ test nằm trong worktree.
- Giới hạn nghiệm thu 052: prompt giới hạn mọi truy cập file trong worktree nên
  chưa đọc `~/.claude/sessions` thật và chưa có số phiên Claude thật được nhận
  live. Bằng chứng pid 9085 ở trên là dữ liệu đầu vào của task; bài PID `sleep`
  thật xác minh đường xử lý mới nhưng không thay cho phép đo sổ người dùng.
  Đối chiếu bổ sung chỉ đọc qua `ps` tại worktree 052 xác nhận cả pid **9085** và
  **31415** vẫn sống, thời điểm thật đều khớp `procStart` do task cung cấp qua
  phép so mới. Đây là kiểm tra hai mẫu đầu vào với tiến trình thật, chưa phải
  quét/đếm sổ phiên thật.

Nghiệm thu tại worktree 052: `scripts/verify.sh` xanh trong một lượt, Flutter
analyze sạch; Dart **985 test qua, 2 skip**, Python **127 test, 3 skip**.
`flutter build ios --simulator --debug` thành công trong một lượt, Xcode build
**39,8 giây**, kết quả `app/build/ios/iphonesimulator/Runner.app`.

### Trạng thái đăng nhập và phục hồi auth (task 034, 2026-12-05)

- SQLite của bridge dùng WAL, `connect(timeout=10)` và `busy_timeout=10000`.
  Kết nối chia sẻ giữa HTTP/CLI/reaper dùng `check_same_thread=False`; cùng một
  `RLock` bao quanh execute, đọc hết cursor, commit và close, kể cả helper được
  gọi trực tiếp ngoài HTTP. Lời gọi đến sau khi bridge đóng bị từ chối trước khi
  chạm SQLite. Test hồi quy gồm HTTP và worker đồng thời, writer bên ngoài giữ
  transaction, và shutdown; test interrupt chờ tool đã chạy và các thread đã dừng.
- Banner/menu “Sign in with another account” tự nó giữ kết quả `unknown`.
  Chỉ URL OAuth hoặc yêu cầu xác thực rõ ràng (“Sign in to continue”, chọn
  phương thức xác thực) mới xác nhận `loggedOut`. `backendId` của luồng tạo
  session 033 tiếp tục lọc đúng CLI cùng các hành động Kiểm tra lại/Đăng nhập.

| Kết quả kiểm tra | Màn kết nối | Chat / session |
|---|---|---|
| `loggedIn` | Dấu ✓, không mở card đăng nhập | Dùng bình thường |
| `loggedOut` rõ ràng | Hiện luồng đăng nhập 029; có Để sau | Có thể mở chat để đọc / thử gửi |
| `unknown`, timeout, lỗi kiểm tra | Dòng nhỏ “Chưa xác định trạng thái đăng nhập”, Kiểm tra lại / Đăng nhập | Mở Chat và tạo session vẫn hoạt động |
| Đã từng `loggedIn`, đang kiểm tra lại | Giữ ✓, kiểm tra nền; chỉ hỏi nếu kết quả mới là `loggedOut` | Không phải chờ kiểm tra |
| CLI từ chối xác thực khi gửi | Không tự mở trình duyệt | Banner đúng backend + Đăng nhập; xong có Gửi lại |

- App lưu danh sách backend đã xác nhận theo `serverId` trong secure storage
  (`cli.auth.known.v1.<serverId>`), không lưu output hay credential CLI. Kết quả
  loggedOut mới hoặc `auth_required` xoá xác nhận cũ; lỗi kiểm tra không xoá lịch sử.
- Claude chạy `auth status --json`, timeout **20 giây** (SSH bao ngoài 25 giây).
  App dùng `/info?auth=false` khi health check/bootstrap bridge để probe auth chậm
  không làm hỏng kết nối; kiểm tra đăng nhập chạy riêng qua SSH.
  `loggedIn:true`, `authMethod` khác `none`/rỗng, hoặc `apiProvider` khác
  `firstParty`/rỗng đều là đã cấu hình. Không source `.bashrc`. Đã chạy **Claude
  2.1.337 thật**: HOME trắng → loggedOut; `ANTHROPIC_API_KEY=dummy` → loggedIn.
  Không gửi prompt, không kiểm tra key bằng API trả phí.
- Antigravity nhận cấu hình từ `GEMINI_API_KEY` / `GOOGLE_API_KEY`; hoặc
  `GOOGLE_GENAI_USE_VERTEXAI=true` (cũng hỗ trợ `AGY_ADC_AUTH=true`) kèm ADC
  có cấu trúc credential ở `GOOGLE_APPLICATION_CREDENTIALS`,
  `$CLOUDSDK_CONFIG/application_default_credentials.json`, hoặc
  `~/.config/gcloud/application_default_credentials.json`.
- Đường dẫn OAuth Gemini CLI được đối chiếu với [mã nguồn OAuth của Gemini
  CLI](https://github.com/google-gemini/gemini-cli/blob/main/packages/core/src/code_assist/oauth2.ts):
  **`~/.gemini/oauth_creds.json`**; bridge chỉ đọc cục bộ để tìm field credential
  không rỗng, không gửi token hay kiểm tra hết hạn. `settings.json`, thông tin
  account hoặc thư mục cache đơn thuần không đủ bằng chứng.
- **Khảo sát agy 1.5.25 thật:** tải native arm64 vào worktree, kiểm SHA-512,
  chạy trong HOME tạm với sandbox chặn Keychain/`security` và không có credential
  kế thừa. `initialize` trả `authMethods` gồm `oauth-personal`, `oauth-business`,
  `gemini-api-key`, `agent-platform` **ngay cả khi chưa đăng nhập**; `session/list`
  mới trả `-32000 Authentication required`. Vì vậy danh sách authMethods không
  phải bằng chứng đăng nhập và không dùng initialize thành công để báo true.
  Không hoàn tất OAuth để tránh dùng tài khoản thật; HOME trắng không tạo
  `oauth_creds.json`. Theo [tài liệu auth agy](https://antigravity.google/docs/install.md?tab=cli),
  credential sau OAuth của **agy nằm trong keyring hệ điều hành**, không có tên
  file OAuth agy dưới `.gemini` đã được xác minh. Không suy đoán một tên file
  agy khác. Khác biệt cần nhớ: agy 1.5.25 thực thi Gemini key cần cả
  `modelProvider:"gemini"`; tài liệu bản này chỉ hỗ trợ `GEMINI_API_KEY` cho
  lượt chạy. Nhận diện `GOOGLE_API_KEY`/Vertex ở đây có nghĩa “đã cấu hình”; lỗi
  auth lúc chạy vẫn được xử lý riêng.
- Khi không có cấu hình cục bộ, probe PTY chỉ nhận banner đăng nhập / email gói
  tài khoản rõ ràng là true; URL OAuth / yêu cầu sign in là false; không khớp
  hoặc lỗi là unknown. Không dùng prompt làm health check, không tốn token.
- HTTP lỗi auth trả **401 `error.code:auth_required`**; SSE dùng
  `session.error.data:{code:"auth_required",message,promptId?}` cùng backend và
  sessionId trong envelope. Nhận Claude `authentication_error`, yêu cầu `/login`,
  401; ACP authentication required và URL OAuth trên stdout/stderr của agy.
  HTTP Basic của bridge vẫn có code `unauthorized` riêng.
  Client giữ lỗi auth trong kết nối để chat mở sau khi outbox gửi từ màn khác
  vẫn có nút Đăng nhập; cùng một event không huỷ kết quả đăng nhập mới hơn.
- User message do bridge nhận có `pending:true` cho tới khi kết thúc lượt; app
  giữ tin này trong outbox 026 và chưa xác nhận từ SSE/lịch sử. Khi auth bị từ
  chối, bridge xoá user message chưa xác nhận và đánh dấu `auth_rejections`
  bền trong SQLite để retry **cùng ID/nội dung** sau đăng nhập thực thi lại.
  Digest vẫn được giữ để đổi nội dung cùng ID bị từ chối; lịch sử native của
  lượt đã bị từ chối không xác nhận nhầm outbox. UUID native của lượt retry được
  đổi để Claude không bỏ qua user frame đã nằm trong transcript lỗi cũ; ID app
  vẫn giữ nguyên. Thành công/generic error/interrupt xác
  nhận user như bình thường. ID các prompt đã thực thi vẫn chống gửi trùng.
  Không log output auth, URL OAuth, code, token hay exception gốc.

| CLI | Kiểm tra | Cài |
|---|---|---|
| opencode | luồng hiện có | luồng hiện có |
| Claude Code | `command -v claude` + các đường dẫn phổ biến (`~/.local/bin/claude`, `~/.claude/local/claude`) | `curl -fsSL https://claude.ai/install.sh \| bash` |
| Antigravity | `command -v agy`, `~/.local/bin/agy` | `curl -fsSL https://antigravity.google/cli/install.sh \| bash` |

## Thứ tự task
- **027** Khung đa CLI trong app: chọn CLI sau SSH, phát hiện/cài, nhớ lựa chọn, `Lane.backend` + logo, danh sách gộp (opencode là backend đầu tiên). depends 025, 026.
- **028** rc-bridge (Python) + adapter Claude Code + client Dart cho bridge. Độc lập (thư mục mới).
- **029** Đăng nhập tương tác trên màn kết nối (PTY qua SSH, bắt URL, ô nhập code) cho claude/agy/opencode auth. depends 027.
- **030** Adapter Antigravity trong bridge. depends 028.
- **031** Nối UI: lane Claude/Antigravity trong danh sách + chat (timeline 024, quyền, dừng, outbox 026) qua bridge. depends 027, 028.

## Điều khiển phiên terminal: `rcc` và hàng đợi (task 072)

`bridge/rcc` chạy CLI trong pty để terminal và app dùng **cùng một phiên**.

```bash
rcc claude                 # như `claude`, app gửi tin được
rcc opencode               # = opencode attach vào server chung
rcc agy                    # chạy được, nhưng app chưa gõ vào (xem dưới)
alias claude='rcc claude'  # cài đặt tự thêm; tắt bằng alias-off
```

Lệnh không tương tác (`-p`, subcommand, stdin không phải tty) chạy thẳng CLI.

**Socket:** `~/.remotecli/pty/<pid>.sock` và `<pid>.json` (thư mục 0700, socket 0600, kiểm cùng uid). Giao thức một dòng JSON, có `v: 1`: `status`, `send`, `interrupt`.

**Chỉ gõ khi chắc chắn an toàn:** file phiên của Claude báo `idle`, và không có chữ gõ dở. Dán xong kiểm lại rồi mới Enter; nếu trạng thái đổi thì không Enter. `agy` chưa có tín hiệu idle/xin quyền đáng tin nên `injectable: null`.

**Hàng đợi** (bridge, lưu trong SQLite):

| API | Việc |
|---|---|
| `GET /sessions/{id}/queue` | `{injectable, deliverer, messageQueue, items}`; mỗi item có `deliverer`, `reason`, `imageCount` |
| `POST /sessions/{id}/queue` `{id, text, mode, model?, attachments?}` | `mode`: `idle` (mặc định) hoặc `now`; gửi lại cùng `id` là idempotent |
| `DELETE /sessions/{id}/queue/{itemId}` | huỷ tin chưa gửi |

Trạng thái tin: `queued`, `sending`, `delivered`, `unknown` (không xác nhận được), `failed` (chữ có thể còn trong ô nhập). Tin `unknown`/`failed` không bao giờ tự gửi lại.

**Giới hạn của `now`:** chỉ bấm Esc khi lượt đang chạy đã có câu trả lời hoặc lời gọi tool trong transcript. Đo với Claude 2.1.339: Esc trước thời điểm đó khiến Claude trả câu cũ về ô nhập và tin sau bị dính vào. Khi không dừng được, tin chờ đến lúc rảnh. Lượt chỉ sinh văn bản thường chỉ ghi transcript khi xong, nên cũng chờ.

### Hàng đợi tin nhắn chung (task 173)

Capability `messageQueue: true` (claude, codex, antigravity) báo mọi tin gửi vào phiên đang hoạt động có thể đi qua hàng đợi này: tin chờ tới khi giao được, không trả `session_busy`/`terminal_busy` chỉ vì phiên bận, và không cần "Gắn điều khiển". `terminalQueue` và các endpoint cũ giữ nguyên cho app cũ; field cũ không đổi nghĩa (`injectable` vẫn chỉ `true` khi có terminal rcc).

Mỗi tin có `deliverer`, chọn lại mỗi lượt giao:

| deliverer | Khi nào | Cách giao |
|---|---|---|
| `terminal` | Claude (và agy có tín hiệu idle) chạy qua rcc, có socket | Bơm vào pty như trên (chỉ khi idle, không có chữ gõ dở) |
| `bg-attach` | Claude nền (`liveKind=bg`) chưa có socket | Bridge gọi `BackgroundAttachments.attach` đúng một lần cho phiên, chờ socket tối đa `attach_seconds` (30s); sau đó giao như `terminal`. Gắn lỗi → `failed` (`attach_*`); quá hạn → bridge `detach` tiến trình đã dựng và `failed` `attach_timeout`; không dựng lại cho tin đã hỏng |
| `runtime` | Claude headless do bridge chạy, Codex, agy-ACP | Chờ runtime rảnh rồi gọi đường `prompt` của bridge (cùng id tin → idempotent). Lỗi "chưa lúc này" (`session_busy`, `terminal_busy`, `session_stopping`…) → tin quay lại `queued`; lỗi khác → `failed` kèm mã |
| `none` | agy mở ở terminal không có tín hiệu idle | `failed` ngay, `error: agy_terminal_unsupported`; không gõ vào terminal |

Claude ở terminal thường (không rcc) vẫn bị từ chối `409 terminal_unavailable` như trước.

**`mode: now` theo backend:** claude terminal — Esc rồi gõ (như trên); claude headless và agy-ACP — `interrupt` runtime rồi `prompt`; Codex — `turn/steer` với `expectedTurnId` của lượt đang chạy (chèn vào lượt, không cần dừng); nếu steer lỗi hoặc không có lượt thì `interrupt` rồi `turn/start`. Bridge không bao giờ gửi `turn/start` khi runtime Codex còn busy: đo trên app-server 0.177.3, `turn/start` khi bận trả lại *cùng turnId* nên tin thứ hai không được xử lý riêng.

**Bất biến:** FIFO, mỗi phiên một tin tại một thời điểm; `sending` chốt trước khi giao nên restart bridge đổi thành `unknown` và không giao trùng; `unknown`/`failed` không tự gửi lại; huỷ chỉ được khi chưa `sending`. Phiên bị xoá hoặc lưu trữ → các tin `queued` thành `failed` (`session_closed`/`session_archived`), không treo. Tối đa `LIMIT` (20) tin `queued` mỗi phiên.

**Ảnh:** chỉ deliverer `runtime` nhận `attachments` (kiểm `imageInput` của backend ngay khi thêm; Codex kiểm theo model lúc giao). Các deliverer gõ vào terminal từ chối `400 image_input_unsupported` — không im lặng bỏ ảnh. Tin `now` có ảnh trên Codex không dùng steer mà interrupt + start.

Không log nội dung tin. OpenCode không đi qua bridge queue: server tự xếp hàng `prompt_async` và app giữ hàng đợi (task 174).

OpenCode không đi qua `rcc` hay hàng đợi này: app gửi và dừng bằng API của server chung.

Giao diện hàng đợi trong app: task 088, thay bằng bong bóng hàng đợi ở task 174 (dưới đây).

### Cài, cập nhật, gỡ `rcc` (task 087)

- Khi kết nối bridge, app tải `rcc` lên `~/.local/share/remote-cli/rcc/rcc.py` (chỉ khi nội dung khác, thay nguyên tử) và tạo lệnh `~/.local/bin/rcc`. File `rcc` không do remote-cli tạo được giữ nguyên. Lỗi ở bước này không làm hỏng kết nối.
- `rcc --setup status|install|alias-on|alias-off` in JSON. `install` bật alias sẵn (như `alias-on`); `alias-off` lưu dấu từ chối để lần cài/kết nối sau không bật lại, `alias-on` xoá dấu. Lỗi đọc/ghi file cấu hình shell chỉ trả `error` để app hiển thị, không làm hỏng kết nối.
- Alias nằm trong khối `# >>> remote-cli >>>`, mỗi dòng có đuôi `# rcc`. Ubuntu: `.bashrc`, `.zshrc`; macOS: `.zshrc`, `.bash_profile`. Tên người dùng đã tự định nghĩa trong các file đó được bỏ qua (alias nằm ở file `source` khác thì không phát hiện được). Alias chỉ có hiệu lực với terminal mở sau đó.
- `server/uninstall.sh` gỡ lệnh, file, alias, dấu từ chối và socket.

### Hàng đợi tin nhắn trong app (task 174)

Mọi phiên đang mở của mọi CLI dùng **một** cách gửi: bấm Gửi là xong, không còn chọn "Gửi khi rảnh / Gửi ngay" và không còn nút "Gắn điều khiển" (`BgAttachControl` đã bỏ).

- Phiên đang chạy/chờ thẻ/chưa đồng bộ: tin hiện ở cuối cuộc trò chuyện thành một bong bóng nhãn **Đang chờ** với hai nút **Gửi ngay** và **Huỷ**; phiên rảnh thì gửi luôn. Nhãn khác: *Đang giao*, *Đã giao* (giữ vài giây rồi nhường chỗ cho tin thật), *Chưa rõ* (chưa chắc đã giao; không bao giờ tự gửi lại, huỷ phải xác nhận), *Gửi lỗi* (có nút Thử lại).
- **Gửi ngay** hỏi xác nhận "Dừng lượt đang chạy để gửi ngay?" khi lượt đang chạy, rồi dừng lượt và gửi. Với bridge (`messageQueue`), app huỷ bản chờ rồi gửi lại cùng chữ với `mode: now` (id mới; chưa có endpoint "đẩy lên" — task 173).
- **Claude/Codex/Antigravity** (bridge có capability `messageQueue`): hàng đợi nằm ở bridge nên tin vẫn được giao khi app tắt. Bridge cũ chỉ có `terminalQueue` giữ hành vi cũ: chỉ phiên terminal `rcc` có hàng đợi, không có chế độ `now`.
- **opencode**: hàng đợi nằm trong app (lưu máy), tin chỉ được giao khi app còn kết nối; mở lại app sẽ giao tiếp, tin đang giao dở khi app chết thành *Chưa rõ*. Outbox coi `409` của opencode là "đang bận", giữ tin chờ rảnh thay vì báo lỗi.
- Ảnh: hàng đợi bridge chỉ nhận chữ; tin có ảnh đi đường gửi thẳng như trước, phiên terminal báo "Hàng đợi terminal chỉ nhận tin nhắn văn bản."

**Trả lời thẻ câu hỏi / xin quyền không bao giờ bị chặn:** nút luôn bấm được (kể cả khi đang đồng bộ hay mất kết nối). Câu trả lời lưu bền theo từng thẻ (`chat.pendingReplies.v1.*`) rồi gửi; lỗi tạm (mạng, 5xx, 408/409/423/425/429) tự thử lại tối đa 6 lần, lùi 2s→30s, thẻ hiện "Đang chờ gửi — app sẽ tự thử lại."; hết lượt hiện "Chưa gửi được câu trả lời. Chạm Thử lại để gửi." Mở lại app giao tiếp. `404` = thẻ đã đóng/hết hạn: báo một lần, không thử lại; 4xx khác = bị từ chối, báo và bỏ. Bấm hai lần chỉ gửi một.
