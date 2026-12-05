# opencode v2 — ghi chép tích hợp (khảo sát 2026-12-05, v2.4.4)

Nguồn: server thật của người dùng (Linux, `~/.opencode/bin/opencode`, v2.4.4) + chạy thử cô lập trên Mac.
Spec đầy đủ: `openapi-2.4.4.json` (lấy từ `GET /openapi.json` của chính server).

## Khác biệt chính so với v1 (1.x, app đang dùng)
| | v1 (1.19.x) | v2 (2.4.x) |
|---|---|---|
| Phát hành | npm `opencode-ai`, script `opencode.ai/install` | **chỉ GitHub release** `anomalyco/opencode` tag `v2.x` (script install và npm chỉ có v1) |
| Đường dẫn API | `/global/health`, `/session`, `/doc`… | mọi API dưới **`/api/...`**; spec ở `/openapi.json`. Đường dẫn khác (kể cả `/global/health`, `/doc`) trả **HTML web UI với HTTP 200** |
| Xác thực | không | **HTTP Basic**, user `opencode`, mật khẩu = `OPENCODE_SERVER_PASSWORD` nếu có, nếu không **mỗi lần `serve` sinh mật khẩu ngẫu nhiên** và in ra stdout dòng `server password <pw>`. Thiếu/sai → 401 JSON `{"_tag":"UnauthorizedError",...}` |
| Health | `GET /global/health` → `{healthy:true, version}` | `GET /api/info` → `{"version":"2.4.4","pid":…,"hostname":…,"urls":[…],"paths":{…},"capabilities":{…}}` |
| Bao gói list | mảng | `{"data":[...],"cursor":{"previous":…,"next":…}}`; object đơn: `{"data":{...}}` |
| Sự kiện | SSE `/global/event` | SSE `GET /api/event` (lọc `?types=`), dòng `data: {"id","type","created","location","data":{...},"durable":{...}}`, heartbeat `: heartbeat`; sự kiện đầu `server.connected` |
| Gửi tin | `POST /session/{id}/prompt_async` | `POST /api/session/{id}/prompt` (`id` tuỳ chọn để idempotent, `text`, `files`…) |
| Dừng | `POST /session/{id}/abort` | `POST /api/session/{id}/interrupt` |
| Quyền / câu hỏi | `/permission`, `/question` | `/api/session/{id}/permission/{requestID}/reply` (`decision`), "form" thay "question": `/api/session/{id}/form/{formID}/reply` |
| Dịch vụ nền | — | `opencode serve --service` (cổng ngẫu nhiên, vd 49374) do CLI v2 tự bật; app **không** dùng nó |

Ví dụ thật:
```
GET /api/session → {"data":[],"cursor":{"previous":null,"next":null}}
POST /api/session {} → {"data":{"id":"ses_…","projectID":"…","cost":0,"tokens":{…},"time":{"created":…,"updated":…},"location":{"directory":"…"}}}
SSE: data: {"id":"evt_…","type":"session.created","location":{"directory":"…"},"data":{"sessionID":"ses_…","slug":"clever-eagle","version":"2.4.4",…},"durable":{"aggregateID":"ses_…","seq":0,"version":1}}
```

## Chạy v2 cô lập để thử (không đụng opencode v1 của máy)
```bash
gh release download v2.4.4 -R anomalyco/opencode -p 'opencode-darwin-arm64.zip' -p SHA256SUMS   # kiểm SHA256SUMS
unzip opencode-darwin-arm64.zip -d <dir>/bin
H=<dir>/home; mkdir -p $H
HOME=$H XDG_CONFIG_HOME=$H/.config XDG_DATA_HOME=$H/.local/share XDG_STATE_HOME=$H/.local/state XDG_CACHE_HOME=$H/.cache \
  OPENCODE_SERVER_PASSWORD=<pw> <dir>/bin/opencode serve --hostname 127.0.0.1 --port 4196
curl -u opencode:<pw> http://127.0.0.1:4196/api/info
```
**Không** chạy v2 với HOME thật: v2 có migration dữ liệu v1 (`/api/experimental/migration/v1`).

## Tích hợp nền trong app

- Bootstrap đọc `<binary> --version` sau khi tìm binary; `major >= 2` chọn giao thức v2.
- Mật khẩu server được sinh độc lập theo server trong secure storage. Khi chạy `serve`, shell đọc mật khẩu từ stdin rồi export `OPENCODE_SERVER_PASSWORD`; không đưa mật khẩu vào argv. Các log khởi động được lọc dòng có `password`.
- Health v2 dùng `GET /api/info` với Basic user `opencode`; lệnh dò truyền cấu hình curl qua stdin. HTTP 200 HTML là dấu hiệu giao thức không khớp. HTTP 401 chỉ được khởi động lại khi xác minh tiến trình chiếm cổng 4096 đúng là `opencode serve --port 4096`.
- `/api/project` trả mảng thô; `/api/session` trả envelope `data` và `cursor.next`. Tạo session nhận `location: {directory}`. `GET /api/event` dùng cùng Basic header; parser bỏ dòng heartbeat và chuẩn hoá các sự kiện session sang model lane hiện tại.
- Chạy kiểm thử tích hợp trong worktree bằng `OC_V2_BIN=/đường/dẫn/opencode flutter test test/core/opencode/opencode_v2_integration_test.dart`. Test đặt `HOME` và các thư mục XDG trong thư mục tạm, chọn cổng trống, truyền mật khẩu qua môi trường của tiến trình thử nghiệm, rồi dọn tiến trình/thư mục.

## Chat đầy đủ (task 023)

`OpencodeV2Client` giữ interface của client v1. `opencode_v2_adapter.dart` chuyển schema native sang `ChatMessage`, `PermissionRequest`, `QuestionRequest` và sự kiện mà reducer hiện có đọc được.

| Chức năng | Cách dùng v2 / khác biệt |
|---|---|
| Project / lane | Project dùng `canonical`, không phải `worktree`. Snapshot lấy `/api/session` toàn server một lần: filter `directory` của v2 là đường dẫn **chính xác**, dùng nó theo project sẽ bỏ sót lane ở thư mục con. |
| Lịch sử | `/api/session/{id}/message?order=desc&limit=…`; trang sau gửi `cursor` và **bỏ `order`**. Đảo về thứ tự tăng dần cho app. Cursor vẫn có thể khác null trên trang cuối; trang rỗng kết thúc. `messages(limit:null)` theo hết cursor, không chỉ trang mặc định. |
| Message | Native message có `type`, `text`/`content`, không có `info`, `parts` hoặc `sessionID`; inject session từ URL. Model.Ref dùng `id`, còn Model.Info.modelID là tên upstream. ID part ổn định giữa GET/SSE; ordinal của text và reasoning đếm **riêng từng loại**, không phải vị trí trong content. |
| Gửi / retry | `/prompt` luôn có `id` sinh ở app, dùng lại cùng ID khi retry; `noReply` → `resume:false`. App hiện chưa có composer đính kèm file; adapter đọc được file trong lịch sử. |
| Model / agent | `/model`, `/model/default`, `/agent`, `/provider`; chỉ đưa model `enabled` và agent primary/all không hidden vào picker. Model gửi `{id,providerID}`. Picker cập nhật `/session/{id}/model` hoặc `/agent`; prompt cũng áp dụng lựa chọn cho các caller tạm/handoff. |
| System prompt | V2 không có field `system` trong `/prompt`. App dùng entry riêng `remote-cli-system` tại `PUT /api/experimental/session/{id}/instructions/entries/{key}` (`{value:…}`); xoá entry khi tắt system prompt. Key chỉ có chữ thường, số, `.`, `_`, `-` (không có `/`). |
| Tools override | Tham số `tools` của interface v1 chuyển thành rules `permissions` của session. Đây là cấu hình bền của session trên v2; app hiện không có caller gửi override này. |
| Đang chạy / dừng | `/api/session/active`: `{data:{sessionID:{type:"running"}}}`, thiếu ID nghĩa là idle; `/interrupt` dùng cho cả nút Dừng và tự dừng lane không phản hồi của task 021. |
| Quyền | Global `/permission/request`, theo lane `/session/{id}/permission`. `action/resources/save/source` → `permission/patterns/always/tool`. Reply dùng `{decision:"once"\|"always"\|"reject",message?}`. Nếu chỉ thấy yêu cầu qua SSE/notification, tìm owner bằng danh sách global trước khi reply. |
| Form | Global `/form`, theo lane `/session/{id}/form`. Nhãn UI được đổi lại `options.value`; trả `{answer:{fieldKey:value}}`, giữ boolean/number/integer/multiselect. Hỗ trợ hidden/default/when; huỷ bằng DELETE. Field external hiển thị URL/hướng dẫn để hoàn tất ngoài app, không tạo câu trả lời giả. |
| Xoá / đổi tên / archive | DELETE/PATCH session; PATCH trả 204 nên GET lại session. Archive dùng `{archived:true/false}`. SSE archive/unarchive bổ sung `time.archived` để cập nhật UI cũ. |
| Config | GET `/api/config` là **mảng nguồn config**, merge `document.info` theo thứ tự ưu tiên. **Ẩn đổi model mặc định**: `Config.Patch` của `/api/experimental/config` chỉ có `shell` và `agents.title.model`, không có `model`; không gửi PATCH sai schema. Chọn model từng lane vẫn hoạt động. |
| Onboarding | **Ẩn đăng nhập/đăng xuất, nhập key, cài/gỡ hồ sơ provider trên v2**, kể cả route hồ sơ và initialAction. Hiện `Cấu hình provider bằng CLI trên server: \`opencode auth\``. V2 dùng integration/credential và các attempt OAuth, không map trực tiếp với flow OAuth v1. Catalog/model đã cấu hình bằng CLI vẫn đọc/chọn được. |
| Todo | **Ẩn trên v2**: không có endpoint todo và không có `todo.updated` trong spec 2.4.4. Không gọi endpoint v1, không báo lỗi khi tải chat/lane. |
| Diff | Có `/api/session/{id}/diff`. App v1 hiện chỉ có diff inline từ metadata của tool, chưa có client/màn hình gọi diff session riêng; adapter giữ metadata tool cho UI inline hiện có. |
| Ngoài phạm vi | PTY/terminal, automation, artifacts, machine, voice, push và các màn hình TUI/browser/websearch native không thêm vào app. |

### Kiểm kê toàn bộ sự kiện `/api/event`

Đối chiếu đủ **105 nhánh** của `components.schemas.V2Event`, gồm `server.connected`, mẫu `rpc.*` và ba sự kiện space không có trong query enum. Unit test so sánh spec với `v2HandledEventTypes` / `v2IgnoredEventTypes` để phát hiện loại chưa được phân loại. Một frame có thể tạo nhiều `OpencodeEvent` (info và các part); adapter có trạng thái riêng cho mỗi kết nối, xoá cache khi reconnect, giới hạn số message/session được giữ. Tên không biết được bỏ qua và log debug **chỉ tên**, không log payload.

| Type native | Sang app |
|---|---|
| `server.connected` | `server.connected` |
| `credential.updated`, `credential.switched`, `integration.updated`, `provider.updated`, `model.updated`, `agent.updated`, `config.updated` | `options.updated` → tải lại catalog/picker |
| `project.updated` | `project.updated`, `canonical` → `worktree` |
| `session.created` | `session.created` với `info` và directory |
| `session.agent.selected`, `session.model.selected`, `session.moved`, `session.renamed`, `session.metadata.updated`, `session.archived`, `session.unarchived`, `session.forked` | `session.updated` |
| `session.deleted` | `session.deleted` và dọn cache |
| `session.inbox.enqueued`, `session.inbox.delivered` | `message.updated`, `message.part.updated`; delivered cập nhật thời gian, thiếu prefix thì tải GET |
| `session.inbox.cancelled` | `message.removed` |
| `session.execution.started` | `session.status` busy |
| `session.execution.succeeded`, `session.execution.interrupted` | `session.idle` |
| `session.execution.failed` | `session.error`, chuyển StructuredError.status sang statusCode, giữ thông điệp lỗi |
| `session.step.started`, `session.step.first-token`, `session.step.streamed`, `session.step.ended`, `session.step.failed` | `message.updated` và snapshot part; kết thúc giữ model/agent, time, error, finish, token/cost |
| `session.text.started`, `session.text.ended`, `session.reasoning.started`, `session.reasoning.ended` | `message.part.updated` text/reasoning |
| `session.text.delta`, `session.reasoning.delta` | `message.part.delta` với ID part và field text |
| `session.tool.input.started`, `session.tool.input.delta`, `session.tool.input.ended`, `session.tool.called`, `session.tool.progress`, `session.tool.success`, `session.tool.failed` | `message.part.updated`, giữ tên/callID/input, pending → running → completed/error, metadata, text output |
| `session.retry.scheduled` | `session.status` retry |
| `session.compaction.started`, `session.compaction.delta`, `session.compaction.ended`, `session.compaction.failed`, `session.revert.staged`, `session.revert.cleared`, `session.revert.committed`, `session.synthetic`, `session.skill.activated` | `message.refresh` → GET history để lấy projection chính thức |
| `permission.asked`, `permission.replied` | giữ type, chuẩn hoá request/source |
| `form.created`, `form.replied`, `form.cancelled` | `question.asked`, `question.replied`, `question.rejected` |
| `session.status`, `session.idle` | giữ type và payload trạng thái |
| `session.permissions`, `session.viewed`, `session.usage.updated`, `session.inbox.delivery.changed`, `session.instructions.updated`, `session.shell.started`, `session.shell.ended` | không có UI tương ứng; token/cost và output tool đã đến qua message/step |
| `location.shutdown`, `models-dev.refreshed`, `filesystem.changed`, `reference.updated`, `plugin.updated`, `worktree.updated`, `worktree.resolved`, `command.updated`, `skill.updated` | bỏ qua; không có UI tương ứng |
| `pty.created`, `pty.updated`, `pty.exited`, `pty.deleted`, `persistent-pty.added`, `persistent-pty.removed`, `persistent-pty.updated`, `shell.created`, `shell.exited`, `shell.deleted` | bỏ qua (terminal ngoài phạm vi) |
| `experimental.job.updated`, `websearch.updated`, `experimental.push.updated`, `artifact.updated` | bỏ qua (không có tính năng tương ứng trong app) |
| `tui.prompt.append`, `tui.command.execute`, `tui.toast.show`, `tui.session.select`, `installation.updated`, `installation.update-available`, `vcs.branch.updated` | bỏ qua |
| `mcp.status.changed`, `mcp.resources.changed`, `experimental.mcp.event`, `experimental.space.resync`, `experimental.space.updated`, `experimental.space.deleted`, `rpc.*` | bỏ qua |

### Fixture và lệnh kiểm tra tái lập

`app/test/fixtures/opencode_v2/*.json` thu bằng `python3 tool/capture_v2_fixtures.py` từ binary release 2.4.4 darwin-arm64, SHA256 `c625fe4af6a9351b80f11eecb3932a58484bd3c83dd71dfe4428fbe327317b7b`. Dùng model miễn phí **OpenCode / big-pickle**, không đọc key/config v1 ngoài worktree. Lượt thật chạy `pwd` qua tool `shell`, xin quyền thật (xem `model_permission.json`), reasoning/text stream và trả `pong`. Ngoài quyền do model xin, permission/form còn được tạo bằng API; failure bằng model không tồn tại và interrupt khi session đang chạy. Fixture giữ schema server đã trả, bỏ native/header/body và trường credential, thay home/project bằng `/home/user` và `/home/user/workspace`.

Chạy từ `app/`, đặt `OC_V2_BIN` tới binary riêng. Trong task 023 binary được tải vào `tool/.v2-runtime/` (bị gitignore); server thử nghiệm đặt HOME/XDG/cwd trong chính thư mục runtime của worktree, không dùng HOME thật. Không cần API key cho model miễn phí. Snapshot catalog lúc mới khởi động có thể rỗng trong khi plugin đang tải; công cụ capture lưu lại catalog sau khi plugin đã sẵn sàng.

```bash
python3 tool/capture_v2_fixtures.py
flutter test test/core/opencode/opencode_v2_chat_test.dart test/features/chat/opencode_v2_ui_test.dart
OC_V2_BIN="$PWD/tool/.v2-runtime/opencode" flutter test test/core/opencode/opencode_v2_integration_test.dart
# Sau verify xanh, mỗi smoke một lần:
OC_V2_BIN="$PWD/tool/.v2-runtime/opencode" dart run tool/chat_v2_smoke.dart
dart run tool/chat_v2_smoke.dart --v1  # HTTP localhost:4096, RC_SMOKE_URL nếu cần
flutter build ios --simulator --debug
```

Smoke v2 kiểm tra tạo lane, ba decision quyền, form reply/cancel, stream model thật, lịch sử/cursor/GET message, retry cùng ID, dừng session active và SSE idle, rename/archive/restore, rồi xoá session và dọn tiến trình. Smoke `--v1` dùng cùng client/reducer cũ qua HTTP để không phải đọc SSH key ngoài worktree; `tool/chat_smoke.dart` qua SSH vẫn giữ nguyên.

Kết quả thực thi task 023 và output smoke/build: [`app/tool/v2_smoke_output.md`](../../app/tool/v2_smoke_output.md).
