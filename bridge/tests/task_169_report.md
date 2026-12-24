# Task 169 — báo cáo triển khai

## Phạm vi và kết luận

Đã sửa bridge, tài liệu và test Python trong worktree 169. Chọn đặt báo cáo
ở `bridge/tests/` để giữ đúng phạm vi file được phép sửa.

Đã loại bỏ probe process theo từng phiên khỏi duyệt quan hệ; bằng chứng fixture
cho thấy 20 lần `ps` giảm còn 0. **Chưa nghiệm thu hiệu năng trên app thật/Mac và
Linux vctech.** Fixture có listener không được coi là app đã nối.

Không chạy Flutter/`scripts/verify.sh` theo chỉ dẫn riêng của lượt triển khai này.
Không commit, deploy, restart/signal dịch vụ thật hoặc SSH tới server thật.

## Nguyên nhân và sửa đổi

- `relation_closed` trước đây gọi `session → inspect_session`, lặp lại `ps` và
  khám phá cwd/open files cho mỗi con trong cây. Nay dùng `relation_session`:
  metadata đã lưu/native metadata, cờ archive, runtime và signal/process đã quan sát.
- Supersede, auto-archive và callback quan hệ chia sẻ context process của tick;
  xác minh lease/launch không chạy `ps` theo PID trong từng callback. Những đường
  này không gọi `process_snapshot` để duyệt từng phiên. Supersede vẫn giữ điều
  kiện fail-closed của bản 163: `signals_at` không quá 15 giây.
- Khi cần chứng minh transcriptless child thực sự vắng mặt, vẫn hoàn thành scan
  metadata như trước, nhưng bỏ process/environment/open-file/worker discovery và
  không đánh dấu signal process cũ thành mới. Test 149 về scan hoàn tất giữ nguyên.
- `process_snapshot` có TTL 5s dùng chung, single-flight, cache cả lỗi; chỉ shell
  parse command có executable/script CLI đã biết. PID đã chết bị loại khỏi cache
  bằng kiểm tra tồn tại, không chờ hết TTL. Khởi tạo Bridge mới bỏ snapshot của
  lifetime trước để giữ đúng phát hiện CLI khi nhúng nhiều instance trong test.
- Cwd/open files cache 5s theo PID + birth time + access mode; không lấy thêm
  snapshot chỉ để tạo key cache. Không cache PID không biết birth time.
- Supersede tái sử dụng JSON không đổi qua generation/fingerprint; không decode
  toàn bảng mỗi tick, decode phần đổi ngoài `Bridge.lock`. Relation ledger,
  preflight và ghi observation của supersede/auto-archive nằm ngoài lock. Có test
  bắt lỗi nếu supersede mở connection quan hệ khi đang giữ lock.
- Chỉ vào `live_rcc_sessions` nếu registry có terminal; socket không bị probe khi
  không có rcc. Metadata terminal chỉ đọc một lần cho mỗi pass.
- Listener không giữ watcher ở nhịp nhanh: tick đầy đủ idle 10–30s, supersede idle
  tối thiểu 60s. Fingerprint directory/file nhẹ vẫn kiểm tra giữa các tick để file
  mới/ghi thêm được xử lý sớm; các test realtime cũ không tăng timeout.
- Log mọi full `bridge.live_watch` tick để đo percentile. Mỗi vòng reaper >1s có
  đúng một dòng tổng thời gian và tên bước; test chẩn đoán không đưa session data
  vào dòng log. README yêu cầu nâng cấp bản trước `80448f4` có poll vô điều kiện 2s.

## Đo thực tế đã thực hiện trong fixture

Fixture chạy trên máy macOS hiện tại, dùng dữ liệu tự tạo trong worktree.
Không đọc environment/open files/worker của CLI thật: những đường discovery này
được thay bằng kết quả rỗng. Collector `ps` thật vẫn chạy và được đếm chính xác tại
`subprocess.run`; output argv không được in/lưu. Đây là đo hồi quy có kiểm soát,
không phải baseline idle của bridge sản xuất.

### Đọc quan hệ 20 phiên — cùng lệnh trước/sau

`python3 bridge/tests/idle_probe_benchmark.py --sessions 20` (exit 0).

| Chỉ số | Trước sửa | Sau sửa (lượt đầu) |
|---|---:|---:|
| Tổng wall time | 5,422s | 0,042s |
| CPU time tiến trình Python | 3,757s | 0,020s |
| p95 đọc một quan hệ | 291,700ms | 3,458ms |
| `ps` từ collector | 20 | 0 |
| `lsof` | 0 | 0 |

`lsof` đã bị cô lập khỏi host nên không suy ra mức giảm lsof trên dữ liệu thật.
Lượt cuối cùng cùng fixture: 0,080s wall / 0,023s CPU / p95 7,064ms / ps=0 / lsof=0.
Lần thử baseline 500 phiên đầu tiên chạm timeout 120s, không dùng làm số đo hoàn tất.

### Idle với listener tổng hợp và completion watch đã có phiên

Lệnh cuối: `TMPDIR="$PWD/bridge" python3 bridge/tests/idle_probe_benchmark.py --sessions 20 --idle-seconds 300`
(exit 0). Script yêu cầu 300 nhịp ngủ một giây; thời gian wall thực đo 333,703s.

| Chỉ số | Kết quả thực đo |
|---|---:|
| Listener tổng hợp | Có |
| Phiên còn trong completion_watch | 20 |
| CPU trung bình toàn tiến trình fixture, không cộng CPU subprocess | **0,374%** |
| `ps` collector trong 60 nhịp đầu | 1 |
| `lsof` trong 60 nhịp đầu | 0 |
| `ps` collector toàn khoảng đo | 6 |
| `lsof` toàn khoảng đo | 0 |
| Full live_watch samples | 13 |
| live_watch p95 | **1,1ms** |
| live_watch max | **6,1ms** |
| SIGUSR1 dump, chỉ gửi tới chính fixture | 30 / khoảng 30 nhịp đầu |
| Dòng stack ở process_snapshot/process_open_files trong các dump | 0 |

CPU tính bằng chênh lệch `time.process_time()` / `time.monotonic()` của tiến trình
fixture; không phải đo thread bằng `ps -M` hoặc `/proc`. Số subprocess lấy từ
instrumentation collector, không phải sampling `ps -axo ppid,command`. Không có
baseline 5 phút trước sửa. Một lượt 90 nhịp phụ: wall 95,738s, CPU 1,133%, ps=1,
lsof=0, p95 1,1ms, max 5,1ms, 30 dump không có stack ở hai hàm probe.

## Kiểm tra và exit code

- `python3 -m unittest discover -s bridge/tests -p 'test_archive_subagents.py'`:
  exit **0**, 35 test; giữ các chứng minh transcriptless/quiet-window hiện có.
- Nhóm supersede/auto-archive/headless/session-links/resource/scale đầu tiên:
  tìm thấy hồi quy stale PID và quiet-window; đã sửa implementation, không nới
  assertion. Ba test hồi quy đó chạy lại: exit **0**, 3 test.
- `PYTHONPATH=bridge/tests python3 -m unittest -v test_live_sessions test_official_state.OfficialStateTest.test_alive_idle_busy_dead_and_reused_pid_across_accounts test_tree_owners test_tree_realtime test_recovery_lanes test_idle_process_budget`:
  exit **0**, 45 test (trước khi thêm test log reap thứ bảy).
- Test mới: TTL/concurrent single-flight; chỉ parse CLI; open-file cache birth
  time/access mode/expiry; relation không gọi full session/inspect/snapshot/lsof;
  supersede 500 phiên không probe và không mở ledger trong Bridge.lock; JSON
  không đổi không bị decode lại; supersede idle 60s; một dòng slow-reap có tên bước.
- Lượt discovery đủ: **978 test / 75 module** ở trạng thái cuối.
- Ba lượt chạy chung một process chạm giới hạn công cụ 600s, 1200s và 2400s
  (timeout, không phải lượt xanh); không lấy chúng làm bằng chứng toàn suite xanh.
- Đã chạy **toàn bộ 75 module trong process riêng**, tối đa 4 process đồng thời,
  timeout mỗi module 240s: 72 module xanh; 3 module đỏ do `AF_UNIX path too long`
  khi bắt buộc đặt TMPDIR trong worktree dài. Sau đó sửa riêng fixture: HOME tương
  đối với cwd riêng trong test subprocess, prefix/state ngắn hơn cho worker test;
  giữ nguyên assertion và timeout. Cả 3 module đã chạy lại xanh sau sửa. Bốn test
  smoke/platform được skip theo điều kiện gốc (AGY thật, listener thật, Claude thật,
  Linux procfs). Có ResourceWarning từ một số test subprocess có sẵn.
- Lệnh nhóm kiểm tra lại fixture:
  `TMPDIR="$PWD/bridge" PYTHONPATH=bridge/tests python3 -m unittest -v test_device_passwords test_fault_stack test_worker_cards test_idle_process_budget`:
  lượt đầu exit **1**, 51 test, còn một subprocess concurrent registration chưa
  nhận cwd riêng. Đã bổ sung cwd; `TMPDIR="$PWD/bridge" PYTHONPATH=bridge/tests python3 -m unittest test_device_passwords`:
  exit **0**, 5 test. Các module còn lại của nhóm đã xanh, gồm 7 test mới.
- Chạy lại nguyên nhóm cuối cùng sau sửa cwd:
  `TMPDIR="$PWD/bridge" PYTHONPATH=bridge/tests python3 -m unittest test_device_passwords test_fault_stack test_worker_cards test_idle_process_budget`:
  exit **0**, **51 test**, 60,822s. Như vậy cả ba module fixture từng đỏ và bộ test
  mới đều xanh trong cùng một lượt cuối.
- `git diff --check`: exit **0**.
- `scripts/verify.sh`, Flutter, iOS smoke/build: **không chạy**, theo chỉ dẫn riêng
  tránh trùng worker; cổng verify gộp chưa được nghiệm thu trong lượt này.

Lượt toàn module dùng `unittest.defaultTestLoader.discover('bridge/tests',
pattern='test_*.py')` lấy tên module từ case; từng module được chạy bằng
`[sys.executable, '-m', 'unittest', module]` trong subprocess với `PYTHONPATH=bridge/tests`,
`TMPDIR` trỏ tới `bridge/`, qua `ThreadPoolExecutor(max_workers=4)`.

## Tiêu chí còn chờ nghiệm thu

| Tiêu chí | Trạng thái |
|---|---|
| Relation_closed không inspect/snapshot; supersede 500 phiên ≤1 snapshot | Đạt unit test (0 lần) |
| Snapshot TTL, selected PID/birth-time lsof cache | Đạt unit test |
| Giữ hành vi cây/archive/force-close/supersede | Các module hồi quy hiện có xanh qua chạy tách module |
| Mac app thật idle 5 phút CPU ≤2% | **Chưa đo** |
| Mac app thật live_watch p95 <500ms, max ≤2s | **Chưa đo**; chỉ có fixture |
| Background thật ≤1 ps và ≤1 lsof/phút bằng sampling ps -axo | **Chưa đo** |
| 30 dump/30s bridge thật không còn stack nền ở probe từ supersede/archive | **Chưa đo**; fixture có 30 dump sạch |
| Linux vctech sau app xem vài phiên, reap ≤1% bằng /proc/PID/task | **Chưa đo**, không SSH/restart dịch vụ thật |
| Bridge.lock trên workload thật không bị giữ vài giây | **Chưa đo**; test ledger ngoài lock đạt |
| Verify gộp | Chưa chạy theo chỉ dẫn lượt này |

Không nâng các kết quả fixture thành nghiệm thu máy thật. Không thêm dependency.
