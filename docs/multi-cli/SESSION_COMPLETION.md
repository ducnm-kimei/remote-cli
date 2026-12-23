# Hoàn tất và lưu trữ session trên macOS/Linux

## Chính sách hiện tại (114, 2026-12-08)

Danh sách chính và Lưu trữ dùng chung **50 phiên mới nhất mỗi account/backend trên
mỗi server**, chọn bằng `updatedAt` trước khi tách nhóm hoặc tìm kiếm. Phiên đang
chạy/chờ quyền hoặc câu trả lời luôn được thêm vào dù nằm ngoài 50. Không có nút
tải thêm trên danh sách. Bridge chỉ đọc transcript/turn của các phiên thuộc cửa
sổ này; Dọn dẹp dùng đường phân trang đầy đủ riêng và không bị giới hạn 50.

Bridge mặc định `auto_archive_minutes=5` / `--auto-archive-minutes 5`; app bật bộ
dọn im lặng OpenCode v1/v2. Mọi nguồn gốc (app, terminal, worker) và trạng thái
xong, dừng, nhàn rỗi đều được lưu trữ sau 5 phút im lặng. Running, quyền/câu hỏi,
cây phiên còn mở và phiên đang xem trong Chat tiếp tục được bảo vệ. Khôi phục thủ
công bắt đầu cửa sổ 5 phút mới, kể cả sau restart; hoạt động mới khôi phục phiên
đã tự lưu trữ. Không xoá transcript hoặc dữ liệu. Luồng hoàn tất tường minh bên
dưới giữ các kiểm tra thành công; quét im lặng không đòi kết quả thành công.

Lưu trữ hiện mọi phiên trong cửa sổ 50, kể cả đã lưu trữ hơn một giờ và kết quả
tìm kiếm. Danh sách nhiều dòng dùng dựng nội dung theo vùng cuộn.

Git worktree được gộp vào repo chính qua `git-common-dir`, kể cả worktree ngoài
repo. Bridge lưu ánh xạ trong SQLite và app nhớ metadata theo server để tiếp tục
gộp khi worktree đã xoá. Nhóm và nơi tạo phiên chỉ dùng repo, không hiện nhãn
Worktree; đọc/ghi phiên luôn dùng cwd gốc. OpenCode dùng cùng ánh xạ dự án.

## Cơ chế đã xác minh

Kiểm tra ngày 2026-12-06 trên HP Linux, Claude Code 2.1.337,
Antigravity 1.5.25, OpenCode 1.19.6:

| CLI | Bằng chứng kết thúc thành công | Đóng và lưu trữ |
| --- | --- | --- |
| Claude Code | Stream `result` không lỗi; với phiên ngoài bridge, transcript kết thúc lượt hoặc job `state=done`, không có `inFlight` | Runtime do bridge tạo nhận EOF trên stdin sau result, đợi thoát; bridge ghi cờ lưu trữ vào SQLite |
| Antigravity ACP | Phản hồi cho đúng `session/prompt` có `stopReason=end_turn`; tool đã kết thúc | Nếu server quảng bá capability `sessionCapabilities.close`, gọi `session/close`, rồi đóng transport; bridge ghi cờ lưu trữ |
| Antigravity stream JSON | Result `status=SUCCESS`, tool đã kết thúc | EOF/đóng runtime do bridge tạo, lưu cờ trong SQLite |
| OpenCode v1 | Server idle, assistant cuối đã completed, step-finish `stop`, không có yêu cầu/todo/agent con còn chạy | `PATCH /session/{id}` với `time.archived` |
| OpenCode v2 | Cùng quy tắc trên, qua adapter chuẩn hoá v2 | `PATCH /session/{id}` với `archived:true` |

Cowork không xoá hội thoại khi xong. `claude agents --json` không trả job done;
`claude agents --json --all` vẫn trả cùng job đó. Job mẫu
`s24-06-per-phase-sessions` giữ `state=done` và session UUID cũ.
`claude stop` giữ hội thoại; `claude rm` còn có thể xoá worktree nên không dùng
để dọn danh sách của app. `agy conversations clean` và OpenCode DELETE cũng
không được dùng thay lưu trữ.

## Chính sách chung của app

Bộ điều phối ở `lanes_controller.dart` dùng cùng một cổng điều kiện cho mọi
backend. Nó chạy sau batch sự kiện và khi đồng bộ snapshot, không cần marker,
prompt bổ sung hoặc lệnh archive từ workflow. Mỗi lượt xử lý tối đa bốn ứng viên.

Trong luồng hoàn tất, lỗi, huỷ, giới hạn token, message tool-only, idle đơn thuần,
todo chưa xong, quyền/câu hỏi hoặc agent con còn chạy đều giữ phiên khả dụng. Kiểm tra lại
outbox, ghim, handoff và trạng thái CLI ngay trước archive. Phiên được người dùng
khôi phục có mốc giữ lại; cùng kết quả cũ không bị archive ngay vì hoàn tất,
nhưng vẫn theo quy tắc im lặng N phút tính từ lúc khôi phục.

Bridge quảng bá capability `complete`. App gửi PATCH với `reason=completed`
và `expectedUpdatedAt`; bridge so phiên bản và trạng thái dưới khoá, đóng runtime
ngoài khoá, rồi kiểm tra lại trước khi lưu. Bridge cũ không quảng bá capability
này vẫn dùng hành vi cũ cho đến khi app tải bản bridge mới lên lúc kết nối.

OpenCode không có API archive compare-and-set. App kiểm tra quyền/câu hỏi/todo,
trạng thái và kết quả cuối trước PATCH; sau PATCH đọc lại ID tin cuối và trạng
thái. Có lượt mới chen vào hoặc không xác minh được thì khôi phục. Đây là bảo vệ
bù trừ; native API vẫn có một khoảng đua nhỏ giữa các lần đọc. TUI đang mở có
thể idle: process tương tác không tự biến trạng thái native idle thành busy;
process headless đang chạy vẫn chặn archive.

Gửi lượt mới vào phiên đã tự lưu trữ đưa nó về danh sách chính. Cờ archive do
hoàn tất không tự bị xoá vì rename, summary hoặc transcript flush cuối cùng;
bridge cần prompt mới hoặc bằng chứng lượt mới đang chạy. Archive thủ công
tiếp tục chỉ khôi phục bằng hành động Khôi phục/gửi tin của người dùng.

## OpenCode im lặng 5 phút

`opencode_idle_archive.dart` bổ sung chính sách riêng cho OpenCode v1/v2 khi app
đang kết nối server. Sau khi tải danh sách và mỗi khoảng một phút, bộ dọn xét tối
đa bốn phiên, luân phiên ứng viên và không chạy chồng các lượt kiểm tra. Ngắt kết
nối hoặc huỷ controller dừng timer và vô hiệu hoá các kiểm tra đang chờ.

Chỉ lưu trữ khi mọi phiên đã mở đều **đã lưu trữ/đóng**, rồi mốc mới nhất của hoạt động phiên và mọi agent con cháu, lần xem/
tương tác, lần khôi phục thủ công đã cách hiện tại **ít nhất 5 phút**. Lần xem
được ghi lúc mở, mỗi lượt quét khi còn xem và lúc rời phiên ở cả điện thoại và
iPad. `lastInteractedAt` và
`completionHoldAt` được lưu trong tuỳ chọn phiên, nên khởi động lại app không
làm mất thời gian giữ lại. Khôi phục không miễn lưu trữ vĩnh viễn.

Bộ dọn chỉ đọc metadata session/cây con, trạng thái server, quyền và câu hỏi;
không tải transcript hoặc todo để quyết định. Todo dở, kết quả lỗi/huỷ/dừng đều
có thể lưu trữ khi đã im lặng đủ lâu. Busy/retry, quyền/câu hỏi của bất kỳ agent
con cháu nào, ghim, đang xem, outbox chưa đọc được/còn tin hoặc đang bàn giao đều
chặn lưu trữ. Không đọc được trạng thái/quyền/câu hỏi/con, metadata thiếu hoặc
cây vượt giới hạn 64 phiên thì giữ nguyên để thử lại sau.

Ngay trước PATCH, đọc lại metadata và trạng thái cùng các bảo vệ cục bộ. Native
v1 dùng `time.archived`, v2 dùng `archived:true` qua client hiện có; server không
hỗ trợ archive được bỏ qua. Sau PATCH kiểm tra lại và khôi phục nếu có hoạt động
mới hoặc không xác minh được. Native API vẫn có khoảng đua nhỏ vì không hỗ trợ
compare-and-set. Bộ dọn không xoá hay abort phiên. Chính sách cây chung bên dưới
bổ sung cùng cổng bảo vệ cho hoàn tất 069 và bộ dọn Claude/Antigravity trên bridge.

## Cây chung và đóng từ lá lên gốc (086, 2026-12-07)

Không backend nào mặc định là cha. Một cạnh có dạng:

```json
{"opener":{"backend":"opencode","id":"ses_parent"},"opened":{"backend":"claude","id":"account:uuid"}}
```

Sổ chung nằm ở `~/.local/state/remote-cli/links/relations.sqlite3`. Kho này dùng
SQLite transaction để nhiều wrapper và bridge có thể ghi đồng thời. Mỗi phiên
được mở chỉ có một người mở, không đổi cạnh khi resume; cạnh tự trỏ, chu trình
hoặc thông tin người mở mâu thuẫn bị từ chối. ID Claude có scope tài khoản;
ID Antigravity giữ ID bridge/native, không trộn ID giữa các backend.

Mọi nhánh tự động đều qua cổng cây: quét im lặng bridge, hết hạn runtime, hoàn
tất bridge/app, OpenCode 085, dọn hàng loạt và PATCH lưu trữ nguồn bàn giao.
Transport OpenCode được bọc ngay khi tạo client, nên bàn giao dùng native client
cũng phải kiểm tra cây. Bàn giao chỉ được bỏ qua đúng phiên con trực tiếp đã
nhận tiếp quản; các nhánh anh em khác vẫn phải đóng. Thao tác lưu trữ đơn lẻ
của người dùng bỏ qua cổng cây, giữ các kiểm tra an toàn của chính phiên đó.

Phiên con idle, đã có câu trả lời cuối, retry hoặc đã dừng process **vẫn chưa
được coi là đóng** nếu chưa lưu trữ. Phiên lá theo chính sách hoàn tất/im lặng
hiện có; phiên có con chỉ được tự đóng sau khi toàn bộ hậu duệ đã đóng và qua
ít nhất 5 phút từ lúc con cuối đóng. Bộ dọn OpenCode có thể lưu trữ native agent
con vốn ẩn khỏi danh sách, đi từ dưới lên. Không dùng `parentID` cho worker thông
thường vì app dùng trường đó để ẩn native agent con.

Kho lưu cả mốc đóng, thời điểm nhả cây, quan hệ, PID lease và bảo vệ ghim/hiện
diện. Khởi động lại bridge/app không bỏ quan hệ hoặc rút ngắn 5 phút. Một con
được mở lại làm mất mốc nhả cũ. HTTP 404 đã xác minh của phiên từng thấy hoặc
native artifact đã bị xoá được tính là đóng; lỗi quyền, lỗi transport hoặc không
biết trạng thái giữ tổ tiên. Ghim được lưu bền; app gửi hiện diện/hàng đợi mỗi
phút và khi đổi lựa chọn, lease hiện diện giữ 5 phút. Việc này cũng ngăn bridge
tự hoàn tất con đang được giữ trong app rồi làm tổ tiên biến mất.

`GET /sessions/{id}` và `GET /sessions/{id}/messages` cập nhật `viewedAt` cho
chính sách im lặng, nhưng không tự chứng minh phiên đang được xem trong app.
Luồng hoàn tất dùng bảo vệ ghim/hiện diện rõ ràng từ `/session-links/protect`;
đọc metadata không thêm thời gian chờ cho phiên lá đã hoàn tất, kể cả sau retry
xác thực. Phiên có con vẫn phải chờ đóng hết cây và đủ 5 phút như trên.

### Bằng chứng quan hệ và đường ghi

- `rc_bridge.py --track-cli <claude|opencode|agy> -- ...` là wrapper dùng chung,
  không có quy tắc riêng theo cặp backend. Bridge đặt PATH chỉ cho process nó
  mở để các lệnh CLI trực tiếp và `nohup` đi qua wrapper. Không sửa shell/profile
  thật. `scripts/lib.sh` dùng cùng wrapper khi giao task; PID của script ngoài
  cùng giữ lease qua cả bước verify sau khi CLI đã thoát.
- Wrapper ghi file JSON atomic mode 0600 ngay khi mở việc, trước cả khi có ID
  con. Claude mới dùng `--session-id` UUID thật; OpenCode lấy `sessionID` từ
  JSON CLI; Antigravity lấy ID từ output có cấu trúc. Chưa có ID chắc chắn thì
  giữ opener bằng bản ghi launch chưa giải được, không đoán theo tên hay thời
  gian. PID phải khớp thời điểm khởi động, tránh PID tái dùng. PID wrapper sống
  vẫn giữ con ngay cả khi CLI đã trả result. Các file được nhập lại sau restart.
- OpenCode worker còn được PATCH `metadata.rcParent` khi có `--attach`; metadata
  không thay thế sổ chung. App ghi nhận `metadata.rcParent` ngay từ snapshot
  native, đọc `parentSessionId` và native `parentID`, rồi đồng bộ về sổ chung.
  Bản cache app chỉ lưu ID, directory và mốc nhả, không lưu transcript.
- `scripts/session-links-plugin.js` là mẫu hook `shell.env`: ghi đè
  `RC_OWNER_BACKEND=opencode`, `RC_OPENER=opencode:<sessionID>`, xoá biến Claude
  kế thừa. PATH wrapper lấy từ `RC_LINK_BIN`, kho lấy từ `RC_LINK_STATE`. Claude
  dùng `CLAUDE_CODE_SESSION_ID` của chính nó trong môi trường Claude; wrapper
  mới đặt lại backend chủ, tránh dùng nhầm opener của ông/bà.
- Cây process chỉ là dự phòng với ID CLI/registry đã xác minh. Không dùng phép
  ghép cwd/thời gian của bộ nhận diện live cũ để tạo cạnh. Native Claude subagent
  dùng đường dẫn UUID/subagents/agent-ID do CLI ghi, lưu quan hệ bền và đọc cửa
  sổ metadata cuối để biết agent đã đóng. Native OpenCode dùng `parentID` từ API.

API bridge có `GET /session-links` (snapshot cạnh), `POST /session-links/check`
(nhập cạnh/trạng thái đã xác thực và kiểm tra cả cây),
`POST /session-links/protect` (ghim/hiện diện). Không đọc được API này từ bridge
cũ thì app giữ ứng viên tự lưu trữ; người dùng vẫn lưu trữ thủ công được.

### API lưu trữ nguồn bàn giao

Sau khi đích đã nhận tiếp quản, gọi `PATCH /sessions/{sourceId}` với:

```json
{"archived":true,"reason":"handoff","takeover":{"backend":"claude","id":"account:uuid"}}
```

`takeover` là tham chiếu `{backend,id}`, được chuẩn hoá bằng `relation_key`
giống các API sổ quan hệ; UUID Claude chưa có scope dùng tài khoản mặc định.
Bridge chỉ bỏ qua nhánh của **đúng con trực tiếp đã có trong ledger**. PATCH
không tạo cạnh từ tham chiếu này. Con tiếp quản có thể còn chạy hoặc có hậu duệ;
mọi nhánh anh em và hậu duệ của chúng vẫn phải đóng, rồi im đủ 5 phút. Tham chiếu
đến cháu, chính nguồn hoặc phiên không phải con trực tiếp trả HTTP 409
`session_children_open`, kể cả nguồn chưa có cạnh nào. Tham chiếu sai cấu trúc
trả HTTP 400 `invalid_relationship`.

Ngoại lệ chỉ áp dụng cho `reason=handoff`; `bulk` và `completed` vẫn kiểm tra
toàn bộ cây dù body có `takeover`. Archive thủ công vẫn theo chính sách thủ công,
bỏ qua trường `takeover`. Mọi trường hợp đều giữ kiểm tra busy/quyền của nguồn;
handoff cũng giữ bảo vệ ghim/hiện diện của chính nguồn. Không truyền `takeover`
thì handoff kiểm tra toàn bộ cây như trước. Preflight có `takeover` không ghi mốc
nhả của toàn bộ cây; lần tự lưu trữ thông thường vẫn chờ 5 phút từ khi con cuối đóng.

### Khảo sát thật và giới hạn nhận diện

Thử trong worktree, HOME/XDG tạm và listener cổng riêng bằng
`python3 bridge/tests/session_links_probe.py`; không khởi động lại/cấu hình
server 4096, bridge 4097 hoặc shell thật:

- OpenCode 1.19.6: POST, PATCH và GET giữ `metadata.rcParent` (đã chạy thật).
  Binary cài trên máy không phục vụ `/api/session` v2; v2 được kiểm tra bằng
  fixture/transport test, **chưa xác nhận PATCH metadata trên server v2 thật**.
- Hook `shell.env` qua Bash tool đã được người điều phối xác nhận trên server
  riêng trong đặc tả task. Trong lần thực thi này, plugin `.mjs` không tự nạp;
  thử plugin `.js`/plugin cấu hình bằng file URI trong HOME sạch bị timeout ở
  khởi tạo session. Vì vậy **chưa xác nhận lại nạp plugin trên môi trường này**.
  `/session/.../shell` cũng không đủ làm bằng chứng cho đường Bash tool.
- Không cài mẫu plugin vào server chung đang chạy theo ràng buộc task. Các lệnh
  mới qua bridge/wrapper có ghi cạnh; **lệnh chạy trên server OpenCode chung
  chưa nạp hook, CLI gọi bằng đường dẫn tuyệt đối bỏ qua wrapper, terminal ngoài
  bridge không có env/hook, hoặc process đã thoát trước lần quan sát và không
  có metadata thì không bảo đảm nhận ra người mở**. Không tự dựng cạnh giả.
- Native Claude agent có artifact/quan hệ gốc được nhận diện; phiên bản CLI
  không ghi artifact hoặc agent lồng phẳng không công bố ID người mở riêng
  không cung cấp đủ bằng chứng để tái dựng đầy đủ từng tầng. Native Antigravity
  chưa có bằng chứng parent metadata/hook tương đương. `agy -p` thật vẫn chưa
  kiểm chứng do eligibility theo khảo sát người điều phối; wrapper sẽ giữ launch
  chưa giải được nếu CLI không xuất ID. Không coi đây là đã hỗ trợ mọi cách mở.

`test_session_links.py` kiểm tra cây trộn backend ba tầng, cùng CLI, nhiều con,
đúng thứ tự, 4:59/5:00, restart, PID tái dùng, launch qua **nohup thật** (PPID=1),
native Claude agent, API có xác thực, dọn hàng loạt/hoàn tất và manual bypass.
Các ca HTTP handoff kiểm tra scope Claude, cùng/khác backend, nhánh con tiếp quản,
anh em/cháu khác, ranh giới 4:59/5:00, ref không hợp lệ và bảo vệ của nguồn.
`session_tree_guard_test.dart` kiểm tra v1/v2, metadata worker không dùng
`parentID`, resume, mất trạng thái, con xoá, cây trộn CLI và cổng archive bàn giao.

## Phần chạy trên server và giới hạn tín hiệu

Bridge kiểm tra các phiên Claude/Antigravity đã biết bằng metadata mỗi khoảng
hai giây, chia lô 32 phiên và dùng chung một snapshot process cho cả lô.
Vì vậy phiên ngoài app vẫn được xử lý sau khi app ngắt kết nối. Việc phát hiện
session UUID hoàn toàn mới vẫn thuộc bộ quét project hiện có. OpenCode dùng
HTTP/SSE native khi app kết nối, không cần workflow gọi archive.
Bridge cũng báo khi process OpenCode đã thoát, để session headless không bị giữ
ở trạng thái running của snapshot cũ. App vẫn đọc kết quả native trước archive.

### `opencode run --standalone` (182, 2026-12-23)

Phiên chạy bằng `opencode run` không `--attach` dùng server riêng (cổng ngẫu
nhiên), nên server chung 4096 không có `busy/active` cho nó. Bridge khớp mỗi
tiến trình `opencode run` còn sống với phiên theo thứ tự bằng chứng:

1. `--session <id>` (hoặc `--session=<id>`) trong dòng lệnh.
2. Nếu không có: hàng `session_v2` trong `opencode.db` (mở chỉ đọc, giới hạn
   0,25 s, không giữ `Bridge.lock`, chỉ bảng `session_v2`, không đụng
   `message`/`part`) có `title` = `--title`, `directory` trùng cwd của tiến
   trình (so `realpath`) và `time_updated` sau giờ khởi động tiến trình.

Phiên khớp vào `process_live` với `liveKind="headless"` như đường 056, nên app
hiện "Đang chạy (workflow)" và `archive_protected`/`completion_protected`/im 5
phút giữ phiên tới khi tiến trình thoát; sau đó quy tắc hoàn tất 069 áp dụng như
cũ. Kết quả khớp được nhớ theo (pid, thời điểm khởi động); chưa khớp thì thử lại
sau 10 s. Tiến trình `--attach` (server chung) giữ nguyên hành vi cũ.

Không khớp được (không đoán, log `opencode.run_match <lý do>` kèm bộ đếm):
`ambiguous` (nhiều phiên cùng title/thư mục sau giờ khởi động), `no_cwd` (không
đọc được cwd), `unreadable` (không có/không mở được DB trong hạn), và
`unmatched` (chưa có hàng phù hợp, chỉ đếm không log). Title có khoảng trắng bị
`ps` làm mất ranh giới trích dẫn nên thường rơi vào `unmatched`.

Tiến trình do bridge sở hữu được đóng sau kết quả cuối. Terminal bên ngoài vẫn
do người dùng/CLI sở hữu; app có thể lưu trữ hội thoại đã hoàn tất trong lúc
terminal tương tác idle mà không ép dừng terminal. Job headless phải hết hoạt
động mới được lưu trữ. Với một CLI/version không cung cấp bằng chứng thành công,
bộ điều phối hoàn tất giữ phiên hiển thị; bộ dọn im lặng cũ là chính sách riêng.
Antigravity native `session/list` không được mặc nhiên coi là hoàn tất chỉ vì idle.

## Xác minh process trên hai hệ điều hành

- Linux: `procStart` dạng chuỗi số có thể là field 22 của `/proc/<pid>/stat`
  (clock ticks). So khớp với đúng PID và đúng tick, không đổi tick thành epoch.
  Tên process có dấu cách/dấu ngoặc vẫn được phân tích đúng.
- macOS và định dạng CLI cũ: hỗ trợ epoch giây/millisecond, ISO timestamp và
  chuỗi `lstart` UTC/local. Không có process hoặc thời điểm khởi động lệch thì
  bỏ tín hiệu; PID bị dùng lại không được coi là worker cũ.
- Quét nền chậm không ghi đè snapshot process mới hơn. Các reader metadata dùng
  khoá riêng; không giữ khoá SQLite trong lúc đóng pipe hoặc đợi process.

## Kiểm tra

`test_session_completion.py` dùng process/pipe/ACP giả thật trong thư mục tạm,
bao gồm hoàn tất → thoát process → archive → đọc lịch sử → gửi lượt tiếp theo,
cho cả Claude và Antigravity. Cùng suite chạy được trên macOS và Linux; ca procfs
thật chỉ chạy trên Linux. Không thay đổi session, transcript hay worktree thật.

`session_completion_test.dart` kiểm tra cùng vòng đời trên cả ba backend,
OpenCode v1/v2, native archive SSE, prompt chen giữa PATCH, lỗi xác minh sau
PATCH, khôi phục thủ công và agent cháu còn chạy.

`opencode_idle_archive_test.dart` dùng đồng hồ giả kiểm tra ranh giới 4:59/5:00,
todo dở/lỗi/huỷ, cây con và phân trang v2, các điều kiện chặn, lỗi đọc, kiểm tra
lại trước/sau PATCH, lô có giới hạn, ngắt/kết nối lại và khôi phục qua restart.

Kiểm thử Linux từ checkout hiện tại:

```sh
python3 bridge/tests/completion_smoke.py nguyenduc-kimei@100.127.166.37
```

Script chỉ chuyển source và fixture vào thư mục tạm, chạy test rồi tự dọn;
không triển khai hoặc khởi động lại bridge đang phục vụ người dùng.

## Lane sprint nối với leader (task 183)

Lane `…-s32-05` chạy qua runner (ppid=1, không có `OPENCODE_SESSION_ID`) không
có cạnh từ môi trường (181). Bridge suy ra cạnh theo bằng chứng thật: thư mục
lane khớp `_sprint_matches` với thư mục leader **và** đúng một phiên leader hoạt
động trong cửa sổ nhận diện của 181 ngay trước khi lane khởi động. Cạnh được ghi
vào sổ quan hệ (bền qua restart, hiện trong cây phiên) với dấu `inferred: sprint`;
cạnh thật luôn thắng và thay cạnh suy ra. Bridge tự nối khi quét tiến trình và
ngay trước `/session-links/check` của leader, nên lane còn chạy giữ leader, lane
đóng xong thì leader tính lại 5 phút (086).

Không suy cạnh khi: không có leader hoạt động, nhiều leader ứng viên, lane khác
sprint/dự án, hoặc phiên không thuộc quy ước sprint. App không hỏi được bridge
thì `session_tree_guard.dart` ném lỗi và không PATCH lưu trữ (đã có test).
Lưu trữ thủ công không bị ảnh hưởng.

## Task 185: leader, owner report and restore

- Every automatic OpenCode archive (idle 085, completion 069) goes through `SessionTreeGuard.allows` right before the PATCH. It now also refuses when the session or any descendant has a question/permission card, or a stored reply in `PendingReplyStore` that was not delivered.
- `POST /session-links/check` takes `directories` (session -> working directory). The bridge holds a session, and so every ancestor, with `reason: owner_report` when its own directory contains a regular file named `OWNER-REPORT.md` (existence only via `lstat`, never read, symlinks and other directories ignored, 5 s cache, outside `Bridge.lock`). Manual archive is not affected.
- A child that the bridge ledger recorded but the OpenCode store no longer has (404) counts as closed unless a live lane row exists for it.
- An OpenCode session archived by the app (flag `autoArchived`, never set by a manual archive) is un-archived when it is busy, has a server update newer than the one recorded at archive time, or has a working descendant. At most 3 failed tries (30 s apart), persisted with the flags, so it survives an app restart.
- Display edges from the bridge ledger are used even when the ledger reports `degraded`, and inferred (sprint) edges are ordinary edges.
