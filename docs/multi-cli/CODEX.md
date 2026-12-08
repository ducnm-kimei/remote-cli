# Codex CLI — khảo sát và thiết lập (097)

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

Trong 097, **mọi capability phiên của Codex đều false**, kể cả bridge quảng
cáo true: sessions/history/prompt/interrupt/permissions/models/agents/handoff,
rename/delete/image input. Onboarding/cài đặt giải thích chỉ hỗ trợ thiết lập;
bộ chọn CLI cho phiên hiển thị Codex ở trạng thái tắt.

098/099 phải kiểm tra version và schema/handshake của binary đích, có fixture
cho mỗi protocol được hỗ trợ trước khi bật capability tương ứng. Version đạt
min không tự chứng minh protocol tương thích. Thiếu method/field bắt buộc,
enum mới ảnh hưởng điều khiển, frame sai kiểu hoặc handshake lỗi: báo “Giao
thức Codex chưa được hỗ trợ”, tắt điều khiển Codex, giữ các backend khác.
Có thể bỏ qua trường bổ sung vô hại; không đoán ý nghĩa request/approval lạ,
không fallback sang exec hay TUI. Không gửi prompt khi chưa xác minh.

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
Discovery Codex có worker/deadline/cache riêng, chỉ trả capability false;
không chặn probe hay phiên Claude/Antigravity. Backend phiên lạ vẫn bị từ chối
trước khi chọn adapter, không rơi vào nhánh “else Antigravity”.

Các test dùng fake SSH/PTY/process và thư mục tạm trong worktree; mã thiết bị
test được sinh lúc chạy, không có mã/tài khoản/credential/transcript thật.
Chưa smoke cài hoặc đăng nhập trên server/tài khoản thật; không có model turn
thật trong khảo sát này. Kiểm tra đầy đủ do script điều phối chạy sau task.
