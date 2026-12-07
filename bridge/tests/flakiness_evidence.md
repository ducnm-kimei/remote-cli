# Task 076 — chờ kết quả bất đồng bộ trong test bridge

## Phạm vi và cách sửa

Chỉ sửa `bridge/tests/`, không sửa sản phẩm hoặc thêm dependency. Helper dùng
`wait_for` với mặc định 20 giây, kiểm tra ngay ở lần đầu và thoát ngay khi đạt
điều kiện. Timeout ghi tên điều kiện; helper file ghi cả tên file. JSON đang ghi
dở được thử lại, JSONL cần newline cuối và đúng số hàng/giá trị. Lỗi I/O khác
như `PermissionError` vẫn được báo ngay. Có test riêng cho file chưa tồn tại,
ghi dở, dữ liệu cũ, deadline, giá trị rỗng và tích luỹ sự kiện qua nhiều lần poll.

| Vị trí đã sửa | Điều kiện chờ / khẳng định giữ lại |
| --- | --- |
| `test_antigravity.py` | Mọi `self.rows(...)` chuyển sang `wait_rows`: số invocation/prompt/permission reply đúng lượt, `session/load` hoặc `session/cancel` hiện diện. Chờ JSON replay permission, model `pro`, và cờ `agy-cancelled` có đúng native ID. Test credential chờ probe auth công bố `loggedIn=True`, đọc lại `/info` thay vì giữ snapshot unknown trong lúc probe chạy. |
| `test_antigravity.py` SSE | Tích luỹ frames đến `session.status=idle` hoặc `session.error` của đúng session, rồi giữ nguyên khẳng định delta, tool, permission và completion. |
| `test_bridge.py` | Chờ counter prompt, cờ `interrupted`, JSON permission và UUID của prompt recovery. Đọc trạng thái idle dưới bridge lock; chờ `permission.resolved` đúng request ID. |
| Hai test pipe reuse trong `test_bridge.py` và `test_antigravity.py` | Giữ `completion_protected=True` trong riêng bridge đang kiểm tra reuse để watcher 2 giây không đóng pipe giữa các bước; giữ nguyên `assertIs(process, ...)`. Completion/EOF vẫn được kiểm tra với watcher thật trong `CompletionPipeTest` và `AgyCompletionPipeTest`. |
| `test_images.py` | Chờ JSON ảnh có đúng caption, image-only hoặc MIME; đúng hai prompt; đếm prompt ACP theo từng lượt. |
| `test_multi_account.py` | Chờ JSON launch/auth đúng config và trạng thái `stopped` sau interrupt. Cache HTTP: cold mở 800 transcript, warm và restart mở 0; SQLite giữ 800 metadata rows. |
| `test_cleanup.py` | Disk page cold mở 100 transcript, warm/restart mở 0; mỗi page có 100 session, cursor và đúng 100 metadata rows. |
| `test_auto_archive.py` | Mỗi scan archive đúng 200 lần, số flag 200 rồi 400; không mở transcript và không tạo `claude_metadata`. |
| `test_headless.py` | Wrapper sống đến EOF do test gửi, thay `sleep(1.5)`; các worker được nhả bằng event trong `finally`, join và kiểm tra đã kết thúc. |
| `test_official_state.py`, `test_proc_start.py` | Tiến trình dùng để kiểm tra PID sống đến EOF, thay thời hạn sống 30 giây. |
| `test_official_state.py`, `test_session_completion.py` | Chờ event/start/join với budget rộng; vẫn kiểm tra common lock được lấy trong khi probe chưa được nhả và prompt chưa gửi khi close còn chờ. Completion pipe chờ đúng archived flag với mặc định 20 giây. |
| `fake_agy.py`, `test_login_status.py` | Fake TUI có banner đăng nhập/đăng xuất chờ signal từ probe thay vì thoát ngay sau print. Mô phỏng TUI thật và loại race giữa PTY poll và process exit; trường hợp renderer unknown vẫn thoát ngay nên không kéo dài test unknown. |

Các trần elapsed 1/3/5 giây được đổi thành 15 giây như lưới chống treo. Không
dùng `warm < cold` vì lịch CPU/I/O có thể đảo thứ tự: số lần mở file, giới hạn
metadata và số thao tác archive kiểm tra trực tiếp phần việc cần tránh. Các số
đo cold/warm/restart vẫn được in; ACP timeout vẫn kiểm tra `agy_timeout`, process
đã exit và reader đã dừng, và in thêm elapsed.

## Những chỗ đã rà và giữ nguyên

- Các kiểm tra không tồn tại file (`agy-prompts`, `agy-invocations`, injected
  path, `agy-interrupted`) sau HTTP từ chối hoặc sau khi process đã exit là
  khẳng định không thực thi/không signal. Chờ file xuất hiện sẽ đảo ý nghĩa.
- Đọc fixtures, transcript/job/registry do test tự ghi, và kiểm tra bytes/mtime
  sau archive/delete giữ nguyên: thao tác ghi và API ở cùng test đã hoàn tất
  đồng bộ. `test_credentials.py` đọc settings do lời gọi đồng bộ vừa ghi cũng
  thuộc trường hợp này. Không có fake opencode ghi file cần chờ; opencode được
  mô phỏng bằng process snapshot và gọi poll trực tiếp.
- Log bridge được tạo bởi logging handler đồng bộ khi khởi tạo/request;
  logging handler flush từng record. Các assertion còn lại kiểm tra không có
  secret/prompt sau turn đã kết thúc hoặc sau scan trực tiếp, nên giữ nguyên.
  Invocation log của fake agy được đổi sang chờ JSONL vì là file của child.
- `test_bridge.py` auth-error lấy bridge lock trước khi drain queue: cùng lock
  bao quanh `fail()` và emit nên không đọc giữa chừng. Chỗ này giữ nguyên.
- `test_session_completion.py` gọi `poll_completed_sessions()` đồng bộ rồi
  đọc queue: emit đã xảy ra trước khi hàm trả về, không cần poll thêm.
- SSE qua HTTP đọc tới `message.completed` đã là chờ theo điều kiện; giữ nguyên
  nội dung/order assertion và nới socket budget test fake từ 5 lên 20 giây.
- `assertLess` so thứ tự argument/method, kích thước/budget đọc, HTTP status,
  và PID start nằm giữa hai mốc tạo process giữ nguyên: đây không phải ngưỡng
  hiệu năng elapsed. `timeout <= 5` của official agy status là kiểm tra tham số
  cấu hình lệnh bằng mock, không đo thời gian chạy.
- Sleep 60 giây trong fake CLI chủ ý mô phỏng hang/wait để bridge timeout hoặc
  interrupt; test không ngủ chờ chúng. Smoke thật opt-in có deadline 90 giây
  và đọc SSE theo condition. Listener smoke poll health với backoff 50 ms.
  `headless_smoke.py` poll 3,1 giây để đi qua throttle refresh 3 giây/grace
  của sản phẩm, có điều kiện dừng và deadline; không được gọi trong verify.
  Download trong survey chờ `subprocess.run` hoàn tất trước khi đọc file.
  Capture stream/PTY chờ result hoặc URL hoàn chỉnh với deadline trước khi
  ghi fixture; không có mẫu fake child ghi file rồi test đọc ngay còn sót.

## Kiểm thử

Đang bổ sung kết quả của lượt đo trước sửa, test liên quan, 20 lần discover
dưới tải CPU, kiểm tra dọn process, và `scripts/verify.sh` cuối cùng.

**Blocker cho tiêu chí 0 lần đỏ:** ở bản cuối, lượt stress số 5 tự tái hiện
`test_acp_cancel_resolves_pending_permission_and_marks_tool_interrupted` timeout
sau 20 giây chờ `agy-permission-decisions.jsonl: 1 complete rows`. Đây là cùng
race đóng transport mất permission reply đã tái hiện bằng probe bên dưới,
không còn `FileNotFoundError` do đọc sớm. Lượt này chạy 197 test trong 370,349
giây; năm lượt đầu còn lại xanh (364–366 giây), load một phút lúc hoàn tất
khoảng 11,9–12,2. Không sửa sản phẩm hoặc bỏ assertion để ép kết quả xanh.
Tiếp tục đủ 20 lượt trên cùng bản để báo đúng tần suất.

Driver trong lượt cuối gọi `python3 -m unittest discover bridge/tests -v` đúng
20 lần qua `ThreadPoolExecutor(max_workers=6)`, đồng thời giữ bốn child
`python3 -c 'while True: pass'`. Mỗi lượt có log, return code, elapsed và load;
driver terminate/wait các child tải trong `finally`. Lệnh tương đương để tái
chạy từ root worktree (mọi log nằm trong `bridge/tests/`):

```sh
bash <<'SH'
load_pids=()
trap 'kill "${load_pids[@]}" || true; wait "${load_pids[@]}" || true' EXIT
trap 'exit 130' INT TERM
for index in {1..4}; do
  python3 -c 'while True: pass' &
  load_pids+=("$!")
done
status=0
seq 1 20 | xargs -P6 -I{} sh -c \
  'python3 -m unittest discover bridge/tests -v > bridge/tests/076-stress-{}.log 2>&1' || status=$?
exit "$status"
SH
```

Các vòng điều tra trước bản cuối:

- Mã cũ: 189 test trong 289,357 giây, 2 lỗi ở trần warm 1 giây của HTTP cache
  (2,227 giây) và đọc state ngay sau interrupt (`running` thay vì `stopped`).
- 97 test liên quan: xanh, 1 skip Linux; 8 test trọng điểm, 4 test permission/
  PID/account, và các test pipe reuse chạy riêng cũng xanh.
- Đợt đầu dưới tải phát hiện watcher completion 2 giây đóng pipe giữa các bước
  reuse; đã dừng các lượt chưa hoàn tất và cô lập watcher trong riêng hai test
  reuse trước khi chạy lại.
- Đợt sáu suite dưới tải trước sửa fake TUI: 5/6 xanh, 1 lỗi `KeyError: loggedIn`
  trong test truyền credential; mọi test cache và ba ca ban đầu đều xanh. Fake
  in banner rồi exit có thể rơi vào nhánh `select` chưa sẵn sàng, sau đó
  `process.poll()` thấy đã exit trước khi drain PTY. Fake mới ở lại bằng
  `signal.pause()` như TUI thật; 9 test auth/credential liên quan đã xanh.
- Sau sửa fake TUI vẫn có 2/6 lượt lỗi `loggedIn`, bốn lượt khác xanh. Điều tra
  xác nhận race cache auth trong sản phẩm (probe bên dưới), vì vậy test
  credential được đổi sang chờ kết quả đã công bố và bỏ snapshot `/info` unknown
  khi poll. Test này chạy riêng xanh. Chuỗi 20 lượt được bắt đầu lại sau sửa
  cuối cùng, với sáu suite đồng thời và bốn tiến trình CPU.

## Điểm cần xem xét ở sản phẩm

`inspect_session()` có cache 250 ms và overlay có handoff grace 7 giây.
Lượt đo mã cũ đã thấy `test_live_busy_waiting_finish_interrupt_and_error_states_are_durable`
đọc `running` ngay sau interrupt thay vì `stopped`. Test mới chờ state đúng,
vẫn kiểm tra nó được lưu sau restart. Đây là quan sát trạng thái cached; cần
task sản phẩm riêng nếu hợp đồng yêu cầu lookup phải phản ánh interrupt ngay.

Trong luồng ACP, `Bridge.interrupt()` gọi `finish()` trước `stop()`. `finish()`
đặt `turn_done` trong khi worker còn có thể đang chuẩn bị gửi permission reply;
`stop()` chờ event này rồi đóng transport, với EOF grace 0,2 giây. Đây là điểm
có thể mất reply, đã tái hiện bằng event điều khiển lịch worker, không sleep:

```sh
python3 bridge/tests/interrupt_race_probe.py
```

```json
{"cancelReceived": true, "httpStatus": 200, "permissionReplyRecorded": false, "processExited": true, "replyReachedSchedulingGate": true, "transportClosedBeforeWriterResumed": true, "workerExited": true}
```

Probe giữ worker ngay trước `client.write(permission reply)`, cho transport
đóng rồi mới nhả worker. Nó mô phỏng worker bị scheduler trì hoãn; không thay
đổi nội dung reply hay fake agy. Khi process đã exit, chờ lâu hơn không thể
tạo ra file quyết định. Đây là bằng chứng cho task sản phẩm riêng: cần đồng
bộ việc gửi reply/ACK với việc đóng transport; không dùng event đã được
`finish()` đặt sẵn làm bằng chứng worker đã gửi xong. Task 076 không sửa sản
phẩm. Test cancellation bình thường vẫn đợi đủ reply `cancelled` và native
cancel, không bỏ/đổi assertion này.

Race auth được tái hiện độc lập với tốc độ fake TUI:

```sh
python3 bridge/tests/interrupt_race_probe.py --auth
```

```json
{"cachedInfoHasLoggedIn": false, "completedAdapterLoggedIn": true, "httpStatus": 200, "inFlightInfoHasLoggedIn": false, "workerExited": true}
```

`AntigravityAdapter.login_status()` đặt `auth_at`/signature rồi gán
`logged_in=None` trước khi gọi probe, không có lock dành cho auth. Khi probe
bị giữ bằng event, reader thứ hai vào nhánh cache và trả `None`. `/info` giữ
snapshot thiếu `loggedIn` cả sau khi worker đầu đã công bố `True`. Probe thử
nghiệm chỉ chặn/nhả callback auth, không đổi giá trị thành công. Cần task sản
phẩm riêng để coalesce refresh auth và không cache trạng thái đang tính.
Test credential vẫn kiểm tra auth thật và môi trường của mọi child được mở;
poll chỉ chờ kết quả thật thay cho snapshot tạm.
