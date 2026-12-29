# Remote CLI — App mobile điều khiển opencode qua SSH (MVP cá nhân)

> Cập nhật: 2026-12-04 · Đối tượng: dùng cá nhân trên iPhone/iPad (Android là phụ)

## 1. Mục tiêu

- Nhập thông tin SSH → kết nối server → **không mở terminal**, mà mở **giao diện chat** với opencode.
- Xem và điều khiển **nhiều lane** (session opencode) cùng lúc, trên nhiều project/server.
- **Nhận thông báo** mỗi khi: có session mới mở, agent làm xong, agent xin quyền / hỏi câu hỏi, có lỗi.
- Trả lời, duyệt quyền, dừng agent trực tiếp trong app.

**Ngoài phạm vi MVP:** push qua APNs/FCM, phát hành App Store, nhiều người dùng.

## 2. Kiến trúc

```
┌──────────────── iPhone / iPad (Flutter) ─────────────────┐        ┌──────────── Server (Mac này / Linux) ───────────┐
│ UI: Servers → Lanes → Chat                                │        │                                                  │
│ OpencodeClient (HTTP + SSE)                               │  SSH   │  opencode serve --hostname 127.0.0.1 --port 4096 │
│   └─ http://127.0.0.1:<localPort>  ──── port-forward ═════╪══════► │    ├─ /global/event  (SSE mọi project)           │
│ SshManager (dartssh2): auth, tunnel, exec, keepalive      │        │    ├─ /session…  /permission…  /question…        │
│ BackgroundKeeper: định vị nền (iOS) / foreground service  │        │    └─ storage: ~/.local/share/opencode           │
│ Notifier: local notification + deep link vào lane         │        │  opencode TUI → `opencode attach <url>`          │
│ Storage: Keychain (secret) + SQLite (cache)               │        │  (để phiên gõ ở terminal cũng hiện trên app)     │
└───────────────────────────────────────────────────────────┘        └──────────────────────────────────────────────────┘
```

Nguyên tắc:
- opencode serve chỉ nghe `127.0.0.1`, **không mở port ra ngoài**; mọi truy cập đi qua SSH tunnel.
- Một kết nối SSE `/global/event` cho mỗi server → nhận sự kiện của **mọi project/session** → chia về lane theo `sessionID`.
- Thông báo MVP = **local notification** do app tự tạo khi đang chạy nền (giữ sống bằng định vị nền) — không cần Firebase/APNs/tài khoản Apple trả phí.

## 3. API opencode sẽ dùng (đã xác minh trên opencode 1.19.6, `GET /doc`)

| Chức năng | Endpoint |
|---|---|
| Kiểm tra server sống | `GET /global/health` |
| Stream sự kiện toàn server | `GET /global/event` (SSE) · theo project: `GET /event?directory=` |
| Danh sách project | `GET /project` |
| Danh sách / tạo / xoá / đổi tên session | `GET /session?directory=` · `POST /session` · `DELETE/PATCH /session/{id}` |
| Trạng thái các session (busy/idle) | `GET /session/status` |
| Lịch sử tin nhắn | `GET /session/{id}/message` |
| Gửi prompt (không chờ) | `POST /session/{id}/prompt_async` `{ parts, model?, agent? }` |
| Dừng agent | `POST /session/{id}/abort` |
| Quyền đang chờ / trả lời | `GET /permission` · `POST /permission/{requestID}/reply` `{ reply: once\|always\|reject }` |
| Câu hỏi của agent / trả lời | `GET /question` · `POST /question/{requestID}/reply` `{ answers }` |
| Diff của session | `GET /session/{id}/diff` |
| Model, agent, lệnh slash | `GET /provider` · `GET /agent` · `GET /command` |

Sự kiện SSE quan trọng:

| Sự kiện | Dùng để |
|---|---|
| `session.created` | 🔔 "Lane mới" + thêm lane vào danh sách |
| `session.updated`, `session.deleted` | Cập nhật tiêu đề / xoá lane |
| `session.status` | Hiện ⏳ đang chạy / ✅ rảnh |
| `session.idle` | 🔔 "Đã xong" (kèm đoạn đầu câu trả lời cuối) |
| `session.error` | 🔔 "Lỗi" |
| `message.updated`, `message.part.updated`, `message.part.delta` | Stream nội dung chat, tool call |
| `permission.asked` / `permission.replied` | 🔔 "Chờ duyệt" + thẻ duyệt trong chat |
| `question.asked` / `question.replied` | 🔔 "Agent hỏi" + thẻ trả lời |
| `todo.updated` | Hiện todo list của agent |
| `server.connected` | Xác nhận SSE đã thông |

## 4. Luồng chính

### 4.1 Thêm server & kết nối
1. Form: tên, host, port, user, xác thực (private key import/tạo ed25519 trong app, hoặc mật khẩu).
2. Lần đầu: hiện fingerprint host key → người dùng xác nhận → lưu (TOFU). Lần sau sai fingerprint → chặn.
3. Secret (key, mật khẩu) lưu Keychain qua `flutter_secure_storage`.

### 4.2 Bootstrap opencode trên server (qua SSH exec)
1. Tìm binary: `command -v opencode` trong login shell (`$SHELL -lc`), vì nvm/brew chỉ có PATH trong login shell.
   - Chưa có → app hỏi "Cài opencode?" → chạy script cài chính thức (`curl -fsSL https://opencode.ai/install | bash`, không cần sudo) → đẩy **hồ sơ provider** (lưu trong Keychain của app: baseURL, model, header, API key) lên `~/.config/opencode/` → chạy thử model.
   - Có nhưng quá cũ so với bản app hỗ trợ → nút "Cập nhật".
2. Kiểm tra server: `curl -s 127.0.0.1:4096/global/health`.
3. Chưa chạy → khởi động bền vững:
   - macOS: LaunchAgent `~/Library/LaunchAgents/dev.remotecli.opencode.plist` (tự chạy lại khi khởi động máy).
   - Linux: systemd user service `opencode-remote.service` (fallback: `nohup … &`).
4. Mở local port-forward `127.0.0.1:<random>` → `127.0.0.1:4096`.
5. Mở SSE `/global/event`, tải `/project`, `/session`, `/session/status`, `/permission`, `/question`.

### 4.2b Onboarding model (quyết định 2026-12-04)
- Sau khi SSH ready, server chưa có provider trả phí → vẫn **dùng được ngay** bằng model miễn phí của OpenCode Zen (không cần key).
- Màn hình "Model & provider" cho 3 cách: đăng nhập tài khoản OAuth (ChatGPT Plus/Pro, GitHub Copilot…, ưu tiên kiểu headless/mã thiết bị), nhập API key cho provider có sẵn, hoặc provider custom do **trợ lý AI chạy bằng model miễn phí** tạo cấu hình từ thông tin người dùng dán vào.
- Secret luôn bị che trước khi gửi cho model miễn phí; key thật chỉ ghi thẳng vào file key trên server.

### 4.3 Chat trong một lane
- Mở lane → `GET /session/{id}/message` (phân trang) → render.
- Gửi → `prompt_async` → nội dung về qua SSE (`message.part.delta` để hiện chữ chạy).
- Tool call (read/edit/bash…) hiện dạng thẻ thu gọn; edit có xem diff.
- Thẻ quyền: [Từ chối] [Lần này] [Luôn cho phép]. Thẻ câu hỏi: chọn đáp án.
- Nút ⏹ dừng (`abort`), chọn model/agent cho lane.

### 4.4 Lane mới
- Tạo từ app: chọn project (directory) → `POST /session`.
- Tạo từ terminal trên server: chạy `opencode attach http://127.0.0.1:4096` (thay vì `opencode`) → session nằm trên server chung → app nhận `session.created` ngay. Cung cấp alias `oc='opencode attach http://127.0.0.1:4096'` trong script cài.

### 4.5 Thông báo (MVP)
```
App xuống nền → BackgroundKeeper giữ process sống (iOS: định vị nền; Android: foreground service)
   → SSH + SSE vẫn mở → sự kiện đến → Notifier quyết định có báo không → local notification
   → bấm vào → deep link remotecli://server/<sid>/session/<id> → mở đúng lane
```
- Lúc app đang mở: không bắn notification hệ thống, chỉ banner trong app + badge lane.
- Gộp/chống spam: `session.idle` chỉ báo nếu session vừa chuyển từ busy; tối đa 1 thông báo/lane/10s.
- Notification action iOS: "Cho phép" / "Từ chối" cho `permission.asked` → gọi API ngay khi app đang sống.
- Cài đặt bật/tắt từng loại thông báo, theo server.

### 4.5b Push từ xa — hoãn (quyết định 2026-12-04)
- Người dùng **chưa có tài khoản Apple Developer** → iOS không cho push từ xa (APNs). MVP chỉ dùng thông báo trên máy + giữ app sống bằng định vị (4.5).
- Khi có tài khoản: dùng **OneSignal** thay Firebase (đã đánh giá): server chỉ giữ REST API key của 1 app; plugin `remote-notify` gọi `POST /notifications` với `include_aliases.external_id` + `buttons`; app dùng `onesignal_flutter` 5.x (`OneSignal.login`, `addClickListener` → `actionId`). Miễn phí ≤ 1.000 MAU. Plugin chỉ gửi khi app không còn kết nối, chống trùng theo id sự kiện; nội dung push chỉ là tóm tắt ngắn.
- Hệ quả của việc ký app bằng Apple ID miễn phí (Personal Team): app **hết hạn sau 7 ngày**, phải build/cài lại từ Xcode; tối đa 3 app tự ký trên một máy; không có capability Push Notifications. Định vị nền + thông báo trên máy vẫn dùng được.

### 4.6 Kết nối lại
- SSH keepalive 15s; phát hiện mất kết nối → backoff 1s, 2s, 5s, 10s, 30s (tối đa).
- Nghe thay đổi mạng (Wi-Fi ↔ 4G) → reconnect ngay.
- Sau khi nối lại: tải lại `/session/status`, `/permission`, `/question`, và tin nhắn của lane đang mở để bù sự kiện bị lỡ; so sánh trạng thái cũ để vẫn báo "Đã xong" nếu lỡ `session.idle`.

## 5. Giao diện

```
iPhone                                  iPad (split view)
┌──────────────────────┐               ┌───────────────┬───────────────────────────────┐
│ Servers          ＋  │               │ 🟢 mac-mini    │ api-refactor · ⏳ đang chạy    │
│ 🟢 mac-mini          │               │  ▸ backend     │───────────────────────────────│
│   backend            │               │   • api-ref ⏳ │ 👤 thêm rate limit cho /login  │
│    • api-refactor ⏳ │               │   • fix-bug ✅ │ 🤖 Mình sẽ sửa middleware…     │
│    • fix-bug   ✅    │               │  ▸ web         │   ▸ read  src/auth.ts          │
│ ⚪ vps-prod          │               │   • ui-pol ⚠️  │   ▸ edit  src/auth.ts (+24 −3) │
└──────────────────────┘               │ ⚪ vps-prod    │ ⚠️ Chạy `npm test`?             │
 ⏳ đang chạy ✅ xong ⚠️ chờ duyệt ❌ lỗi │               │  [Từ chối] [Lần này] [Luôn]    │
                                       │               │ [ Nhắn opencode…       ] [➤]  │
                                       └───────────────┴───────────────────────────────┘
```
Màn hình: Danh sách server · Form server · Danh sách lane (nhóm theo project, lane chờ duyệt nổi lên đầu) · Chat · Xem diff · Cài đặt thông báo.

## 6. Công nghệ

| Phần | Chọn |
|---|---|
| App | Flutter 3.47 (iOS 17+, iPadOS, Android) |
| SSH | `dartssh2` (auth key/password, local forward, exec, keepalive) |
| HTTP/SSE | `dio` hoặc `http` + parser SSE tự viết (đơn giản, kiểm soát reconnect) |
| State | `riverpod` |
| Lưu trữ | `flutter_secure_storage` (secret) · `drift`/SQLite (cache server, lane, tin nhắn) |
| Model JSON | `freezed` + `json_serializable`, sinh từ OpenAPI phần cần dùng |
| Thông báo | `flutter_local_notifications` |
| Giữ nền | iOS: `geolocator` (background location, accuracy thấp, `pausesLocationUpdatesAutomatically=false`) · Android: `flutter_foreground_task` |
| Markdown/code | `flutter_markdown` + highlight |
| Deep link | `go_router` |
| Giọng nói | `speech_to_text` (nhận dạng trên máy qua Apple Speech / Android SpeechRecognizer, không gửi audio qua server của mình) |

## 7. Cấu trúc thư mục

```
remote-cli/
├── PLAN.md
├── app/                         # Flutter app
│   └── lib/
│       ├── main.dart
│       ├── core/                # ssh/, opencode/ (client, sse, models), storage/, notify/, background/
│       ├── features/
│       │   ├── servers/         # danh sách + form + bootstrap
│       │   ├── lanes/           # danh sách lane, trạng thái
│       │   └── chat/            # chat, thẻ tool/permission/question, diff
│       └── router.dart
├── server/
│   ├── install.sh               # cài LaunchAgent/systemd + alias `oc`
│   └── launchd/ systemd/        # file mẫu
└── tools/
    └── sse-probe.ts             # script test SSE/endpoint thủ công
```

## 8. Lộ trình triển khai

| Giai đoạn | Nội dung | Kết quả kiểm tra |
|---|---|---|
| **0. Server** | Script `install.sh`: chạy `opencode serve` bằng LaunchAgent trên Mac này, alias `oc`. `sse-probe` in sự kiện ra terminal | Mở session bằng `oc`, thấy `session.created` / `session.idle` trong probe |
| **1. Khung app + SSH** | Tạo project Flutter, form server, Keychain, kết nối SSH vào `localhost`, host key TOFU, bootstrap, port-forward, `GET /global/health`, tự cài opencode + đẩy hồ sơ provider nếu server chưa có | Simulator kết nối Mac này, hiện "opencode 1.19.6 OK" |
| **2. Lanes** | Client API + SSE `/global/event`, danh sách project/lane, trạng thái realtime, tạo lane mới | Tạo session ở terminal → hiện trên app trong < 1s |
| **3. Chat** | Lịch sử, gửi prompt, stream delta, thẻ tool, permission, question, abort, chọn model/agent, markdown/code | Hoàn tất một tác vụ code thật chỉ bằng app |
| **4. Thông báo & nền** | Local notification, deep link, action Cho phép/Từ chối, giữ nền bằng định vị (iOS) / foreground service (Android), chống spam | Khoá máy 30 phút, agent làm xong → nhận thông báo, bấm vào đúng lane |
| **5. Ổn định** | Reconnect + bù sự kiện, đổi mạng, nhiều server, layout iPad split view, cache offline | Tắt Wi-Fi giữa chừng → app tự nối lại, không mất trạng thái |
| **6. (Sau MVP, cần Apple Developer)** | Push từ xa qua plugin opencode + OneSignal (xem 4.5b), xem file/diff nâng cao, gửi ảnh, nhập giọng nói | — |

Ước tính khi agent viết code:
- Giai đoạn 0–3: khoảng vài giờ, test hoàn toàn trên Mac này + iOS Simulator, không cần người dùng ngồi cạnh.
- Giai đoạn 4–5: thêm vài giờ code, nhưng phải test trên iPhone/iPad thật (cắm cáp, ký bằng Apple ID, cấp quyền định vị/thông báo, khoá máy chờ) — tốc độ phụ thuộc vào lúc người dùng cầm máy test.
- Tổng: MVP chạy được trong ~1–2 ngày lịch, phần lớn thời gian là test trên máy thật.

## 9. Kiểm thử

- **Unit**: parser SSE, reducer sự kiện → state lane, logic chống spam thông báo, backoff.
- **Integration** (chạy với `opencode serve` thật trên Mac này): tạo session, prompt, permission, abort qua client Dart.
- **Simulator**: toàn bộ UI, chat, SSH tới `localhost`.
- **Máy thật** (cắm cáp, Apple ID miễn phí): chạy nền, thông báo, đổi mạng, pin.
- Checklist test tay cho mỗi giai đoạn (cột "Kết quả kiểm tra" ở mục 8).

## 10. Bảo mật

- opencode serve chỉ bind `127.0.0.1`; nếu server có nhiều user, kiểm tra opencode có hỗ trợ mật khẩu cho server không và bật lên.
- Private key/mật khẩu chỉ ở Keychain; không log secret; xác minh host key.
- API key của provider nằm trên server (`~/.config/opencode/xingchi.key`), app không bao giờ thấy.
- Nên dùng key SSH riêng cho app, có thể giới hạn trong `authorized_keys`.

## 11. Rủi ro & hạn chế đã biết

| Rủi ro | Ảnh hưởng | Cách xử lý |
|---|---|---|
| iOS vẫn tắt app nền (vuốt tắt, thiếu RAM, khởi động lại) | Mất thông báo | Chấp nhận cho MVP; giai đoạn 6 thêm APNs |
| Build bằng Apple ID miễn phí hết hạn sau 7 ngày | Phải cài lại từ Xcode | Chấp nhận; nâng tài khoản Developer khi cần |
| Session mở bằng `opencode` thường (không `attach`) chạy server riêng | Không thấy realtime trên app | Dùng alias `oc`; sau MVP có thể thêm plugin cầu nối |
| API opencode thay đổi giữa các bản | Vỡ client | Ghim phiên bản, kiểm tra `/doc` khi nâng cấp, bỏ qua field lạ |
| Định vị nền tốn pin | Pin hao | Accuracy thấp, có công tắc tắt chế độ nền |
| Provider xingchi chặn client lạ (403) | — | App không gọi provider; chỉ opencode gọi với `User-Agent` đã cấu hình |

## 12. Môi trường hiện có (đã kiểm tra)

- macOS 14 (arm64), Flutter 3.47.5, Xcode 16.2, iOS Simulator 17.5 / 18.3
- opencode 1.19.6 (npm, Node 20 qua nvm), model thực thi DeepSeek/GLM của `opencode-go`, chọn theo `WORKFLOW.md` (không dùng provider `xingchi` nữa)
- SSH `localhost:22` đang mở
- iTerm đã tắt Rosetta; Terminal.app vẫn còn bật Rosetta
