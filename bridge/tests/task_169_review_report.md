# Task 169 — vòng sửa review

Giữ các thay đổi của lượt đầu. Chỉ sửa bridge/test/tài liệu trong worktree 169;
không commit/push/deploy, không truy cập dịch vụ thật. Báo cáo gốc và số đo fixture
trước đó ở `task_169_report.md`; vòng này không chạy lại benchmark 5 phút hoặc 75 module.

## 1. PID reuse và tuổi cache — đã tái hiện, đã sửa

Regression ban đầu: snapshot có PID 123/birth A=100, lease mới của cùng PID có
birth B=200 và PID vẫn tồn tại. `held`, `member_held`, `check` đều bỏ bảo vệ;
supersede một generation cũ thực sự archive nhầm dù đang có live lease mới.

Sửa:
- Context quan hệ giữ nguyên snapshot và `signals_at` của tick qua callback lồng
  nhau. `process_started` không dùng snapshot không available, không biết tuổi,
  tuổi >15s hoặc timestamp tương lai như bằng chứng birth-time hiện tại.
- `lease_process_started` coi cached mismatch là unknown, kể cả snapshot còn trẻ:
  cache có thể được lấy trước lease mới. Các đường lease/launch, supersede và
  transcriptless-child đều dùng quy tắc này. Caller dùng kiểm tra tồn tại PID và
  giữ bảo vệ khi PID sống hoặc không quan sát được; không chạy thêm ps theo node.
- PID thực sự không còn có thể giải phóng lease. Direct lstart không qua cache
  giữ nguyên hành vi xác minh PID reuse trước đây.
- Supersede không làm mới `signals_at` để hợp thức hóa snapshot cũ; unknown/future
  timestamp cũng bị loại ở chốt đầu tick. Chọn phương án hold/skip bảo thủ thay vì
  thêm collector. Test đếm **0 snapshot/tick**, vẫn đáp ứng giới hạn ≤1.

Test cụ thể:
- `test_cached_pid_reuse_keeps_live_leases_and_launches_protected`: snapshot trẻ,
  cũ, unavailable, không biết tuổi; held/member/check và launch đều được bảo vệ.
- `test_supersede_old_generation_retains_new_live_lease_on_reused_pid`.
- `test_auto_archive_holds_live_lease_with_stale_unknown_or_reused_snapshot`.
- `test_cached_mismatch_for_a_gone_pid_can_release_the_lease`.

**Điểm chứng minh đã đúng trước sửa:** supersede đã skip khi `signals_at` >15s
và không đổi timestamp. Test `test_stale_signals_skip_supersede_without_refreshing_their_age`
đã xanh ở lần tái hiện ban đầu; sau đó bổ sung unknown/future. Test cũ
`SessionLinksTest.test_nohup_file_lease_survives_restart_and_reused_pid_is_not_alive`
vẫn xanh, chứng minh direct uncached PID reuse không bị đổi thành giữ lease vô điều kiện.

Đánh đổi có chủ ý: mismatch trong cache khi PID còn sống có thể làm chậm archive
cho tới khi có quan sát phù hợp hoặc PID kết thúc; không dùng mismatch cũ để bỏ bảo vệ.

## 2. waitingFor cũ sau completion — đã tái hiện, đã sửa

Regression ban đầu: persisted child đang waiting/turnEnded=false, có waitingFor,
unfinishedTodos và error cũ. Native metadata mới hơn đã finished/idle/turnEnded=true,
không còn transient nhưng `relation_closed` vẫn trả false.

Sửa đồng bộ nhóm state/status/updatedAt/turnEnded/waitingFor/unfinishedTodos/error
khi nhận metadata mới hơn, xóa field absent thay vì chỉ update field còn xuất hiện.
Áp dụng cả native Claude và metadata Antigravity mới hơn. Metadata native cũ hơn
không được xóa wait mới đã lưu. Pending request, signal/process và runtime thật
vẫn có ưu tiên bảo vệ; ngay cả native lookup lỗi/404 cũng không che pending/runtime
busy hoặc process đang được theo dõi.

Test `test_newer_completion_clears_absent_transients_but_real_work_still_holds`:
finished + archived đóng được; transient cũ biến mất; pending hoặc runtime busy
vẫn giữ; bỏ công việc thật thì đóng được; native metadata cũ hơn không xóa wait.
Test Antigravity cũng kiểm tra waiting → finished bằng native snapshot mới hơn.

## 3. Native/cache miss Codex và các backend — đã tái hiện, đã sửa

Regression ban đầu: child Codex seen nhưng chưa có local row bị trả closed=true,
không hề gọi native API. Lookup unavailable cũng bị nhầm thành closure. Đã sửa:
- Canonical ledger key `codex:<uuid>` được đổi đúng sang `cdx:<uuid>` trước lookup.
- Gọi `thread/read` với `includeTurns=false` ngoài Bridge.lock; không gọi full
  session/ownership inspection/normalize/response metadata/history.
- Native active chặn closure kể cả local row/flag đã archived. Chỉ native 404
  `session_not_found` mới được áp dụng quy tắc seen; các lỗi khác là unknown.
- Thiếu native archive boolean là unknown, không mượn local archived cũ làm chứng
  minh. Native 404 không bỏ qua pending/runtime/process thật.
- Antigravity cache miss trả unknown, đọc native/status snapshot có sẵn để không
  che native active; không khởi chạy discovery CLI từ callback.
- Bổ sung lock ngắn cho truy vấn terminal_queue của resolver, tuân thủ SQLite
  shared-connection lock; native RPC và SQLite quan hệ vẫn nằm ngoài Bridge.lock.

Test unit: `test_seen_codex_native_only_and_cached_archive_need_current_metadata`,
`test_codex_native_missing_and_unavailable_are_distinct`,
`test_codex_archive_without_native_archive_evidence_is_unknown`,
`test_antigravity_cache_miss_is_unknown_and_native_active_beats_archived`.

Test RPC thật với **fake Codex cô lập**, không dịch vụ/model thật:
`CodexSessionsTest.test_relation_reads_native_metadata_without_history_or_local_cache_assumptions`.
Kiểm tra native-only child, cached archived → native active, native 404 với seen
true/false; audit xác nhận đúng 4 thread/read không turn history, không resume,
không turn/start; không tạo local row chỉ để duyệt quan hệ, không inspect/snapshot.

**Điểm chứng minh không có lỗi cache-miss tương tự:** OpenCode vốn đã GET native
metadata thay vì đọc local row. Test mới
`test_opencode_already_uses_native_metadata_not_the_local_cache` chứng minh native
unarchived trả false, native 404 chỉ closed khi seen, lỗi truy cập trả unknown.
Không sửa nhánh HTTP OpenCode. Claude UUID thiếu transcript vẫn đi qua chứng minh
transcriptless riêng; test 149 và các bảo vệ của nó tiếp tục xanh.

## Lệnh đã chạy và exit code thật

Mọi lệnh test dưới dùng prefix:
`TMPDIR="$PWD/bridge" PYTHONPATH=bridge/tests python3 -m unittest`.

1. `-v test_relation_cache_regressions` trước sửa: **exit 1**, 7 test, 10 failure
   kể cả subtest; cả ba vấn đề tái hiện, chốt stale signals ban đầu xanh.
2. `-v test_relation_cache_regressions test_idle_process_budget` sau sửa đầu:
   **exit 0**, 14 test, 8,114s.
3. `-v test_relation_cache_regressions test_codex_sessions.CodexSessionsTest.test_relation_reads_native_metadata_without_history_or_local_cache_assumptions`:
   **exit 1**, 10 test, 2 failure. Fixture SQL lock phát hiện terminal_queue.rows
   truy vấn ngoài Bridge.lock, dẫn đến unknown; đã sửa code, giữ nguyên assertion.
4. Lượt liên quan lease/relation/Codex/archive:

```sh
TMPDIR="$PWD/bridge" PYTHONPATH=bridge/tests python3 -m unittest \
  test_idle_process_budget test_relation_cache_regressions test_session_links \
  test_archive_subagents test_superseded test_superseded_lineage test_auto_archive \
  test_codex_sessions.CodexSessionsTest.test_relation_reads_native_metadata_without_history_or_local_cache_assumptions \
  test_codex_sessions.CodexSessionsTest.test_pending_approval_blocks_idle_archive_even_after_the_idle_window \
  test_codex_sessions.CodexSessionsTest.test_inactive_archive_obeys_view_restore_pending_terminal_and_dry_run_guards
```

**Exit 0, 151 test, 132,464s.** Sau đó bổ sung guard pending/runtime khi native 404
và completion transient Antigravity; đã kiểm tra lại chọn lọc trên code cuối:

```sh
TMPDIR="$PWD/bridge" PYTHONPATH=bridge/tests python3 -m unittest \
  test_idle_process_budget test_relation_cache_regressions \
  test_codex_sessions.CodexSessionsTest.test_relation_reads_native_metadata_without_history_or_local_cache_assumptions \
  test_codex_sessions.CodexSessionsTest.test_pending_approval_blocks_idle_archive_even_after_the_idle_window \
  test_codex_sessions.CodexSessionsTest.test_inactive_archive_obeys_view_restore_pending_terminal_and_dry_run_guards \
  test_session_links.SessionLinksTest.test_nohup_file_lease_survives_restart_and_reused_pid_is_not_alive \
  test_session_links.BridgeTreeTest.test_completion_does_not_skip_unarchived_idle_child_and_unknown_is_held \
  test_session_links.BridgeTreeTest.test_handoff_archive_uses_existing_direct_child_across_backends_and_scopes \
  test_session_links.BridgeTreeTest.test_generated_parent_waits_until_child_archives_then_five_minutes_across_restart \
  test_archive_subagents.ArchiveSubagentTest.test_transcriptless_child_stays_unknown_when_proof_is_incomplete \
  test_archive_subagents.ArchiveSubagentTest.test_resolved_transcriptless_child_keeps_its_original_quiet_start \
  test_auto_archive.AutoArchiveTest.test_agy_native_active_busy_waiting_and_process_protection
```

**Exit 0, 28 test, 20,624s.** Bộ regression mới có 11 test; budget có 7 test.
Không nới assertion/timeout của test cũ. `git diff --check`: **exit 0**.

## Còn chờ

`scripts/verify.sh`/Flutter không chạy theo chỉ dẫn cụ thể trong review; không có
kết quả verify mới để đánh dấu xanh. Không chạy lại toàn bộ 75 module hoặc
benchmark 5 phút. Các tiêu chí app thật Mac/Linux, CPU/thread, sampling ps/lsof,
p95 trên workload thật và giữ lock trên dịch vụ thật **vẫn chưa nghiệm thu**.
Không dùng số đo fixture lượt trước để nâng trạng thái nghiệm thu máy thật.
