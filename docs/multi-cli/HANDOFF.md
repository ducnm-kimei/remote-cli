# Limit theo account và gói bàn giao — task 073

Bridge vẫn chỉ nghe localhost, dùng HTTP Basic và SSE hiện có. Mục tiêu bàn giao
là tự chạy tiếp sau bước đối chiếu chỉ đọc. Yêu cầu người dùng và trạng thái repo
đo được có ưu tiên cao hơn bản tóm tắt của model.

## Bằng chứng spike và giới hạn xác minh (2026-12-07)

Review vòng 1 cung cấp **capture thật từ transcript của người dùng 2026-12-02**,
đã lược ID/secret, từ `~/.claude/projects/**/*.jsonl`. Báo cáo spike trước đã bỏ
sót bằng chứng này. Bản sửa dùng frame review cung cấp, không đọc thêm ngoài
worktree. `bridge/tests/fixtures/usage_limit_contract.json` có capture five_hour,
biến thể seven_day được review xác nhận, và projection chỉ giữ text của capture
five_hour để kiểm thử thiếu epoch. Các ca cũ tự dựng được gắn `source=synthetic`.
Provenance đầy đủ ở `bridge/tests/fixtures/usage_limit_sources.md`.

Parser nhận `apiError=usage_limit_reached` hoặc `error=rate_limit` đi cùng
`apiErrorParams.rate_limit_info.status=rejected`. Nguồn reset/scope chính là
`apiErrorParams.rate_limit_info`, dự phòng `quotaLimits`. Ví dụ capture thật:

```json
{"type":"assistant","isApiErrorMessage":true,"error":"rate_limit","apiError":"usage_limit_reached","apiErrorParams":{"rate_limit_info":{"status":"rejected","resetsAt":1796212800,"rateLimitType":"five_hour"},"plan_limit_line":"You've hit your 5-hour limit · resets 7pm (Asia/Saigon)"}}
```

Mốc thật `1796212800` → `2026-12-02T12:00:00.000000Z`, scope `five_hour`;
weekly `1796511600` → `2026-12-05T23:00:00.000000Z`, `seven_day` → `weekly`.
Epoch giây/ms hoặc ISO có timezone luôn ưu tiên hơn text, kể cả khi đã quá hạn.
Thiếu mốc đó: `zoneinfo` tìm lần sắp tới của `resets 7pm (Asia/Saigon)`, luôn lớn
hơn bây giờ; giờ đã qua hôm nay chuyển sang ngày mai. Hỗ trợ `6am`, `11:30pm`,
`12:40pm`. Thiếu/không nạp được timezone hoặc Python 3.8 không có zoneinfo trả
`null`, không dùng timezone server thay thế, không thêm dependency.

Result/errors và stderr cũng nhận câu `hit your 5-hour limit`/`weekly limit`;
regex scope gồm `5-hour|five.hour`, `weekly|7.day|seven.day`, và các loại có `opus`.
Giữ tương thích `usage limit reached|epoch`, `rate_limit_event` với
`status=rejected|allowed_warning` dù chưa thấy các biến thể này trong capture
thật. Không lấy assistant/tool text thường làm bằng chứng limit. Auth/401,
overload/529, lỗi mạng và 429 chung không được gán `usage_limit`.

Phiên terminal: parser dùng ngay head/tail 16 KiB đã đọc cho metadata. Nếu đuôi
có limit chưa hết hạn, account được đánh dấu blocked (kể cả trước đó chỉ warning),
lưu SQLite và phát `account.limit`; không quét hoặc mở thêm transcript để dò
limit. Cache metadata được nâng phiên bản để kết quả cũ không che mất capture.
Text reset trong transcript cũ dùng timestamp của frame, dự phòng mtime, làm
đồng hồ sự kiện; không làm mới một hạn mức đã hết khi bridge restart.

Antigravity hiện trả `/info.backends[].usageLimit.supported=false`, reason
“Chưa hỗ trợ…”. Fixture initialize thật 1.5.25 có close, chưa chứng minh được
tắt mọi công cụ và xoá phiên tạm. Vì không có CLI để xác minh bổ sung, tóm tắt
Antigravity dùng bản cơ học với `summaryStatus=unsupported_antigravity_summary`.
Không thử một cờ ACP chưa có bằng chứng, không dùng account Claude thay thế.

## Limit account

`GET /accounts` trả mảng account Claude như trong `/info.backends[id=claude].accounts`.
`?auth=false` dùng cho health, không chờ đăng nhập. Cả hai endpoint giữ metadata
registry (`label`, `configDir`, `createdBy`, `hidden`, `isDefault`), trạng thái đăng
nhập khi đã probe, `sessionCount`, `busy` và `limit`, kể cả khi dùng cache hoặc
`GET /accounts?refresh=1`. Account ẩn chỉ hiện khi `?includeHidden=1`; ẩn/khôi phục
không xoá limit đã lưu. Mỗi account có:

```json
{"id":"account-id","limit":{"blocked":true,"until":"2030-01-01T00:00:00.000000Z","scope":"five_hour"}}
```

`allowed_warning` thêm `warning:true`, không dừng session và không tự mở một
account đang bị khoá. Khi hết `until`, timer hoặc lần đọc tiếp theo xoá limit.
Một lượt thành công không có warning cũng xoá limit cũ. Không có reset thì giữ
blocked đến khi chạy thành công. Trạng thái lưu trong SQLite qua restart.

Session gặp limit có `state=stopped`, `status=error` và
`error={code:"usage_limit",resetsAt:ISO|null,scope,message}`; error sống qua restart.
`message` là câu cố định, không chứa stderr hoặc hội thoại thô. SSE
`account.limit` chỉ phát khi giá trị đổi, `sessionId=null`,
`data={account,limit}`. SSE không replay: app tải lại accounts/info sau reconnect.
Gửi prompt thủ công vẫn được phép để người dùng thử lại sau khi đổi quota; timer
chỉ tự gửi khi account hết blocked.

## API gói bàn giao

```http
POST /sessions/{wireId}/handoff-packet[?refresh=1]
```

```json
{"target":{"backend":"claude","account":"destination-account","model":"haiku"},"reason":"limit","depth":"standard"}
```

`target.backend`: `claude|antigravity|opencode`. Account Claude mặc định là account
được bridge chọn; account phải tồn tại. Antigravity chưa hỗ trợ chọn nhiều
account; yêu cầu account trả 400. Model phải là chuỗi, không đưa credential vào
account/model. Mặc định depth là `standard` khi limit, `lite` khi manual.

Response gồm các trường bắt buộc `packetId,summary,continuationPrompt,repo,transcriptPath`
và các neo máy đọc được:

| Trường | Nguồn / ý nghĩa |
|---|---|
| `source`, `target`, `reason`, `depth` | ID/backend/account nguồn; đích chuẩn hoá |
| `goal` | Yêu cầu người dùng đầu tiên, nguyên văn tối đa 4000 ký tự sau ẩn secret |
| `currentRequest` | Tin người dùng cuối chưa xác minh hoàn tất; `null` khi lượt đã xong |
| `userTurns` | 5 tin người dùng gần nhất, mỗi tin tối đa 4000; thêm tin cũ có ràng buộc/đổi hướng; `isCurrent` đánh dấu yêu cầu đang dở |
| `constraints` | Câu trích nguyên văn theo heuristic, có `userTurnId` |
| `instructionPaths` | Chỉ đường dẫn CLAUDE.md/AGENTS.md ở repo/cwd và vùng file đã sửa; không chép nội dung |
| `inFlight` | Văn bản assistant cuối; tool calls cuối và mọi call chưa có kết quả, kể cả call cũ |
| `permissions` | Mode `interactive` và cờ autoAccess của nguồn; nguồn cũ không có metadata mặc định false |
| `summaryStatus`, `fallbackHandoff` | Trạng thái tóm tắt và có dùng bản cơ học hay không |
| `createdAt`, `expiresAt` | UTC, cache gói 10 phút |
| `budget` | Mục tiêu token, số ký tự thực đo, token chưa đo trả `null` |

`currentRequest` là heuristic dựa trên thứ tự user turn và trạng thái hoàn tất,
không phải lời tuyên bố của model. Không dùng mục tiêu cũ thay cho yêu cầu mới.
Các tin đổi hướng/ràng buộc cũ luôn được giữ. Heuristic có thể sót nên goal và
5 tin nguyên văn vẫn là nguồn sự thật. Khi chuyển tiếp nhiều lần, bridge giữ neo
người dùng từ gói trước, không coi prompt do bridge sinh là yêu cầu người dùng mới.

Tool có kết quả thật mang `status=completed|error`, `resultKnown=true`. Tool
thiếu kết quả mang `status=unknown`, `resultKnown=false` và thông báo “kết quả
không xác định”. Kết thúc/interrupt một lượt không biến tool thiếu kết quả thành
bằng chứng hoàn thành. Agent đích phải kiểm tra hiệu ứng thực tế trước khi lặp lại
commit, migration, deploy, xoá hoặc thao tác khác.

`repo={cwd,gitRoot,branch,head,dirtyFiles,diffStat,touchedFiles,capturedAt}` dùng git
chỉ đọc, mỗi lệnh timeout 2 giây; không chạy fsmonitor, external diff hay ghi index.
`dirtyFiles` là tối đa 200 dòng status --short; diffStat loại file bí mật và giới
hạn 200 file. HEAD/branch/gitRoot rỗng khi không có hoặc probe lỗi. touchedFiles
lấy từ edit/write/patch và shell đơn giản, không thực thi command để suy luận.
Đây là danh sách best effort, không phải chứng minh tất cả file do agent sửa.

Cache bền và gộp request đồng thời theo `(sourceId,target,depth)`. Dùng lại khi
chưa quá 600 giây và transcript nguồn chưa đổi: fingerprint bao gồm inode,
mtime nanosecond, size, recovery transcripts, message overlay và assistant đang
stream. `?refresh=1` luôn tạo gói mới. Nếu nguồn tiếp tục chạy trong lúc tóm tắt,
lần gọi sau sẽ thấy fingerprint đổi. Bước Pha 0 vẫn phải đối chiếu repo thật.

Nhật ký rút gọn đầy đủ theo từng message nằm ở `<bridge-state>/handoffs/{packetId}.txt`,
quyền 0600, thư mục 0700; state nằm trong repo nguồn bị từ chối. Chỉ giảm nhật ký
đưa cho model xuống 60000 ký tự. File tra cứu giữ toàn bộ các dòng đã rút gọn,
không cắt phần giữa. Timer dọn gói/file sau 7 ngày. Không đọc .env/key để lấy dữ
liệu: chỉ giữ tên; tool input/output thao tác trên file bí mật bị ẩn toàn bộ nội
dung. Key/token/Bearer/PEM/JSON secret và giá trị assignment env phổ biến được
ẩn **trước khi cắt, ghi file hoặc gửi LLM**. Không log prompt, transcript hay stderr.

## Tóm tắt đúng đích và tiến trình tạm

`lite` bỏ toàn bộ LLM. `standard` dùng Python port của `condenseTranscript`,
giữ đầu và đuôi khi quá 60000 ký tự. System/prompt tóm tắt có 9 mục:

1. Mục tiêu.
2. Đã hoàn thành (phải có bằng chứng file/lệnh/kết quả; thiếu ghi “(chưa xác minh)”).
3. Quyết định / quy ước đã chọn.
4. File đã tạo/sửa (và vai trò).
5. Vấn đề đang gặp (lỗi test, lỗi build… kèm thông điệp).
6. Việc còn lại (theo thứ tự nên làm).
7. Lệnh kiểm tra cần chạy.
8. Giả định / điểm chưa chắc.
9. Mục tiêu hiện tại (nguyên văn yêu cầu đang dở).

Claude được gọi với CLAUDE_CONFIG_DIR và credential của **account đích**, model
đã chọn (mặc định alias `haiku`, loại rẻ nhất Claude). Bridge dò `--help` của binary
hiện tại trước khi dùng cờ. Lệnh chính là `claude -p --output-format text
--max-turns 1 --tools '' --strict-mcp-config --mcp-config '{"mcpServers":{}}'
--setting-sources '' --session-id <helperUuid> --model <model>`.
Thêm `--no-session-persistence` khi có, tắt slash command/hook qua cờ được hỗ trợ.
Thiếu khả năng tắt công cụ/cô lập settings thì fallback. Không chạy trong cwd
repo; stdin truyền dữ liệu, đóng EOF. Cả dò help và lượt model chung hard timeout
120 giây. Luôn kill đúng process group do bridge tạo và reap PID; dọn project
transcript helper theo cwd riêng nếu CLI cũ không có no-session-persistence.
Helper ID được ẩn khỏi `/sessions` ngay từ trước launch, có metadata để dọn sau
restart. Không tạo runtime/session bridge cho lượt tóm tắt.

Opencode: bridge không gọi model; trả `summaryPending=true`,
`summaryStatus=pending_app`, `summaryRequest={system,prompt}` và token
`{{SUMMARY}}` ở khối Bản tóm tắt. Task 074 dùng TemporaryPromptRunner trên đúng
model đích, thay token rồi tạo phiên thật sạch. Khi bước app thất bại, app dùng
bản cơ học từ nhật ký, không chặn chuyển.

Lỗi, output rỗng, timeout hoặc limit của helper Claude đều trả gói dùng được;
summary là `fallbackHandoff` chứa đuôi nhật ký tối đa 20000 ký tự. Limit helper
cũng cập nhật account đích. Phiên thật không kế thừa context helper; app gửi đúng
continuationPrompt bằng đường prompt thường để tự tiếp tục.

## Hợp đồng continuationPrompt cho task 074

Dòng đầu **luôn** bắt đầu bằng:

```text
Bạn đang TIẾP TỤC công việc dở từ phiên trước (
```

Tiêu đề trong hằng `HANDOFF_SECTIONS`, đúng thứ tự, mỗi dòng bắt đầu `## `:

```text
Yêu cầu hiện tại
Ràng buộc
Mục tiêu ban đầu
5 tin gần nhất
Trạng thái dở dang
Trạng thái repo
Bản tóm tắt
```

Trước các khối là PHA 0 chỉ đọc: đọc yêu cầu/ràng buộc, đối chiếu git status/diff
--stat, kiểm tra thao tác chưa rõ kết quả, đọc chỉ dẫn dự án và viết “XÁC NHẬN
HIỂU” tối đa 12 dòng. Chỉ xem nội dung/diff liên quan tối đa khoảng 5 file đang dở,
không đọc nguyên file lớn; chỉ đọc transcript theo đoạn khi sai khác/mơ hồ.
PHA 1 tự làm tiếp đúng yêu cầu hiện tại. Mâu thuẫn tin bản nguyên văn/trạng thái
thật; mơ hồ có thể gây hành động khó hoàn tác thì hỏi; hết việc chỉ xác nhận rồi dừng.
App phải kế thừa auto access từ nguồn, không bật thêm. Bridge chỉ chạy chế độ
interactive hiện có; không thêm cờ bypass quyền. `POST /sessions` có thể lưu
`permissions:{permissionMode:"interactive",autoAccess:bool}` để app giữ chính sách;
cờ này không tự duyệt công cụ ở bridge.

## Tạo phiên thật và archive

`POST /sessions` thêm `handoffPacketId`. backend/account/model phải khớp gói,
cwd phải cùng nguồn (có thể bỏ directory để bridge lấy từ gói). Nguồn đổi hoặc
quá 10 phút trả 409 `packet_expired` trước lần tạo đầu. Hai dòng session và
handoff link commit cùng transaction; gọi lại trả đúng phiên đã tạo, kể cả qua
restart. Response session có `handoffFrom`, `handoffPacketId`, `permissions` và
neo gốc để bảo toàn mục tiêu khi chuyển tiếp nhiều lần. Không tự gửi prompt ở
endpoint create: task 074 gửi continuationPrompt bằng ID ổn định để chống trùng.
Trước lần tạo đầu, account Claude đích phải đang hiển thị và không đăng xuất,
giống tạo session thường: trả 409 `account_hidden` hoặc `account_busy` trước khi
ghi session/link. Sau khôi phục hoặc đăng xuất xong, thử lại cùng gói còn hạn
có thể tạo đúng một phiên đích; gọi lại link đã tạo vẫn dùng phiên cũ.

Bridge không tự archive nguồn trong các endpoint bàn giao/tạo phiên. App chỉ
gọi API archive của 066 sau khi đích xác nhận nhận được bàn giao. Opencode do app
tạo trực tiếp; bridge không tạo phiên OpenCode.

## Hẹn reset khi app đóng

`POST /sessions/{id}/resume-at {at:ISO có timezone,prompt}` tạo/thay một hẹn;
`DELETE /sessions/{id}/resume-at` huỷ. Một timer riêng trong daemon xử lý, SQLite
giữ at/prompt/ID/retries/state qua restart. Đến giờ kiểm tra limit của account
session; nếu còn blocked thì hẹn theo until mới (chưa biết reset thì +60 giây),
tối đa **3 lần hẹn lại**; lần đến hạn tiếp theo còn khoá phát
`session.resume_failed` và bỏ hẹn. Không còn khoá thì dùng đường prompt hiện có.

Prompt ID cố định cho mỗi hẹn và outbox được ghi trước stdin. Restart ở trạng
thái sending dùng cùng ID; đã nhận thì không thực thi lại. Giống API prompt cũ,
crash đúng giữa commit và gửi stdin có thể khiến giao nhận không xác định;
bridge ưu tiên không chạy trùng thao tác, không tuyên bố exactly-once hiệu ứng.
Lỗi gửi (busy, CLI không có, auth…) kết thúc hẹn và phát resume_failed. Huỷ và
giao nhận được tuần tự hoá bằng lock; huỷ sau giao nhận không hoàn tác prompt.

## Kiểm thử và số đo

`test_usage_limit.py`: capture thật five_hour/seven_day và projection text-only;
đưa nguyên frame qua stdout fake Claude → lỗi session, account blocked, SSE và
lưu qua restart. Âm tính auth/529/429/mạng; reset theo timezone bằng đồng hồ giả,
ưu tiên epoch, source terminal chỉ tái dùng hai vùng đọc 16 KiB, cache bền và
limit đã hết không khoá lại. Giữ kiểm tra account isolation/persistence/warning,
hẹn reset qua restart đúng ranh giới nhận prompt, thay/huỷ, retry tối đa 3 lần.

`test_handoff_packet.py`: 5 ca chống lệch, secret/file permission, raw native
transcript, expiry/mtime/overlay, request đồng thời/restart, đúng account/model,
opencode không gọi bridge LLM, helper treo/EOF/output rỗng/CLI cũ, PID con được
kill và không ảnh hưởng tiến trình khác, helper không xuất hiện trong sessions.

Không có CLI/model/tokenizer đích trong môi trường nên **chưa đo được token
thật** của tóm tắt, gói hoặc Pha 0 ở cả hai mức. `budget.*Tokens=null` có chủ ý;
không quy đổi số ký tự thành “token thực đo”. Mục tiêu lite ≤5000/standard ≤10000
token là ngân sách hướng dẫn; yêu cầu nguyên văn và ràng buộc phải giữ có thể
vượt ngân sách ở hội thoại dài. Không cắt mất ràng buộc để báo số đẹp. Cần chạy
smoke live với usage counters của model đích khi có CLI/account để hoàn tất
phần đo token. Capture limit review cung cấp đã được dùng làm kiểm thử hồi quy.
Smoke fake cuối task tạo ví dụ đã ẩn
secret và in số ký tự thực đo, tách rõ với số token chưa có.

### Kết quả thực thi trong worktree 073

- Review vòng 1: `scripts/verify.sh` **VERIFY: OK**; format 309 file không đổi,
  analyze không có lỗi; Flutter 1142 ca đạt, 2 skip; Python 235 ca chạy trong
  430,892 giây, OK với 4 skip. `test_usage_limit.py` riêng có 21 ca xanh; toàn
  task có 46 ca mới cho limit/handoff/resume. Không sửa app.
- Parser đã được kiểm thử với 3 fixture từ capture: five_hour, seven_day và
  projection text-only; 10 fixture tương thích mang nhãn synthetic. Test stdout
  xác nhận lỗi session/account/SSE và restart với epoch thật `1796212800` và
  `1796511600`. Test terminal chỉ mở transcript một lần, đọc `[16384,16384]`
  byte; tái dùng cache SQLite sau restart không đọc lại file.
- Đo lại `/sessions` với 10.000 transcript: cold 0,754 giây, warm 0,020 giây,
  restart 0,580 giây; giữ 800 metadata rows như trước.
- Smoke `python3 bridge/tests/handoff_packet_smoke.py`: xanh, chỉ tóm tắt một
  lần, tạo đúng một đích, prompt tiếp tục được nhận, nguồn chưa archive.
- Ví dụ đầy đủ đã ẩn secret:
  `bridge/tests/fixtures/handoff_example.json` (dữ liệu fake, không phải lượt live).

| Mức | Ký tự đầu vào tóm tắt | Ký tự summary | Ký tự continuationPrompt | Token tóm tắt / gói / Pha 0 |
|---|---:|---:|---:|---|
| lite | 0 | 0 | 3241 | chưa đo / chưa đo / chưa đo |
| standard | 1173 | 81 (fake) | 3322 | chưa đo / chưa đo / chưa đo |

Pha 0 chưa được một model thật thực thi trong smoke này. Những số trên chỉ là
số ký tự đo được của ví dụ; không chứng minh ngân sách token live.

### Review vòng 2 — hợp nhất 073/075/076 (2026-12-07)

- Giữ parser/fixture limit đã review, SQLite/SSE, packet, helper đúng đích,
  resume-at và handoff link của 073 cùng registry added/hidden/logout của 075.
  Metadata account dùng chung cho `/info` và `/accounts` mang cả `limit`, thông
  tin registry/đăng nhập, count và busy qua cold/cache/refresh, ẩn/khôi phục và
  restart. Limit hết hạn vẫn tự xoá trên đường đọc cache.
- Dispatch DELETE có cả ẩn account và huỷ resume-at. Tạo session thường và tạo
  lần đầu từ packet dùng chung kiểm tra account dưới bridge lock: account ẩn
  hoặc đang logout không ghi session/link; thử lại hợp lệ vẫn tạo đúng một đích.
- Thêm ba ca hồi quy trong `test_usage_limit.py`, `test_handoff_packet.py`,
  `test_accounts_registry.py`; mở rộng ca logout chậm để kiểm tra handoff trong
  lúc CLI đang đăng xuất, account khác vẫn tạo được session, và thử lại sau đó.
  Giữ các helper chờ điều kiện và assertion của 076.
- Lượt test liên quan chạy 61 ca trong 179,843 giây: 59 qua ngay; hai ca thiết
  lập test mới cần tách repo khỏi state và đặt scope limit đúng. Sau chỉnh thiết
  lập, chạy lại đúng hai ca đó xanh (5,135 giây). Không đổi fake hoặc nới assertion
  để bỏ qua lỗi sản phẩm. Log lượt đầu: `bridge/tests/073-review2-related.log`.
- Bản hợp nhất hiện tại: chạy `scripts/verify.sh` một lần, **VERIFY: OK**, mã thoát
  **0**. Dart format 313 file, không thay đổi; analyze không lỗi; Flutter 1184 ca
  đạt, 2 skip; Python 258 ca trong 395,768 giây, OK với 4 skip. Log đầy đủ ở
  `bridge/tests/073-review2-verify.log`, mã thoát ở
  `bridge/tests/073-review2-verify.status.log`. Không còn file unmerged; staged và
  unstaged diff đều qua `git diff --check`. `rc_bridge.py` đã được đánh dấu
  resolved; merge còn mở để script điều phối kết thúc. Các kết quả vòng 1 ở trên
  chỉ là lịch sử. Lượt verify này không tái hiện race ACP/auth đã ghi ở 076;
  review 073 không sửa các race đó.
- Capture limit thật và ví dụ packet đã ẩn secret vẫn ở các fixture nêu trên.
  Chưa đo thêm token thật, Pha 0 hoặc chuyển bằng model thật trong review này.
