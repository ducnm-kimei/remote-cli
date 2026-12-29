---
id: "169"
title: Bridge ăn CPU khi rảnh do mỗi lần `session()` lại chạy `ps`+`lsof`; duyệt cây quan hệ (supersede/auto-archive) gọi hàng loạt; bridge cũ còn poll hoàn tất mỗi 2s
phase: 5
depends: ["163"]
---

> Trạng thái: **Người dùng đã yêu cầu triển khai ngày 13/12/2026; điều phối đang mở worker riêng.** Bổ sung cho 163 (đã merge ở `80448f4`): 163 xử lý vòng request của app, auto-archive tăng dần, publisher và watcher; 169 xử lý phần còn lại mà 163 chưa chạm tới và làm bằng chứng đo thật.

## Mục tiêu

Bridge đã nối app mà không có lượt chat chạy: CPU tiến trình bridge ≤ 2% (không tính CLI con), không còn chuỗi `ps`/`lsof` lặp lại do duyệt quan hệ phiên, `bridge.live_watch` p95 < 500ms, `Bridge.lock` không bị giữ vài giây liên tục.

## Bằng chứng (đo 13/12/2026)

### A. Server vctech (Linux, 7 phiên, không CLI con, chỉ có health probe `GET /info` 401)
- Bridge cũ (trước `80448f4`): 18,8% CPU. Đo `/proc/PID/task/*/stat` 60s: luồng `_reap` **17,4%**, các luồng khác ≤1,1%.
- Nguyên nhân: `_reap` gọi `poll_completed_sessions()` **mỗi 2s không điều kiện**; mỗi lượt gọi `process_snapshot()` (`ps` toàn máy), `claude_signals.snapshot`, `_process_signals` và đọc tới 32 phiên.
- Sau khi nâng lên build hiện tại (v1.5.4, sha256 `d896dd57…69ae`): bridge ~0,6% CPU, `_reap` 0,0%. **Lưu ý**: sau restart `completion_watch` trống nên chưa chứng minh được riêng phần throttle; cần đo lại khi app đã xem phiên trên build mới.

### B. Mac (build hiện tại, 8 lõi; bridge pid 88884 ~22–85% CPU, 26 thread)
- Dump stack bằng `kill -USR1` (faulthandler có sẵn trong bridge): 6 bản dump, 129 stack luồng; phần đang chạy (không tính chờ) nằm ở **`inspect_session → process_snapshot` (parse từng dòng `ps` bằng `shlex`) và `process_open_files` (fork `lsof`)**, được gọi từ `session()` theo ba đường:
  1. `LiveSessionWatcher._tick → _supersede → supersede_sessions → _supersede_has_children → relation_check_result → check → relation_closed → session() → inspect_session` (4 mẫu).
  2. `_scan_tick → _archive_tick → auto_archive → relation_hold_detail → check → relation_closed → session() → inspect_session` (2 mẫu).
  3. `deliver → session() → inspect_session` (3 mẫu).
- `bridge.live_watch` trung bình 5,9s/lượt (708/921 lượt >1s), lặp ~10,5s/lần khớp `SUPERSEDE_TICK_SECONDS=10`; tick này giữ `Bridge.lock`, làm các request khác chờ.
- Cache `inspect_session` chỉ 0,25s nên mỗi `session()` trong vòng duyệt cây đều chạy lại `ps` + `lsof`.

### Kết luận nguyên nhân
Duyệt quan hệ phiên (`relation_closed`) dùng `session()` đầy đủ, và `session()` luôn `inspect_session()` (ps + lsof + signals). Với N phiên trong cây/danh sách, mỗi chu kỳ 10s (supersede) và 5 phút (auto-archive) sinh ra N lần `ps`+`lsof` thay vì dùng một snapshot chung. Trên bridge cũ, `_reap` thêm một vòng poll 2s.

## Phạm vi được phép sửa

`bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`. Không đổi giao thức, không đổi app.

## Yêu cầu

1. **Đo trước/sau** trên máy thật: `/proc/PID/task` hoặc `ps -M` + `kill -USR1` (có sẵn), `bridge.live_watch duration_ms`, số lần `ps`/`lsof` con trong 60s (đếm bằng `ps -axo ppid,command`), CPU trung bình 5 phút khi app nối và không có agent chạy. Ghi số vào báo cáo; không log nội dung chat/prompt/đường dẫn đầy đủ.
2. **`relation_closed` / `_supersede_has_children` / `relation_hold_detail` không gọi `session()` đầy đủ**: dùng bản đọc nhẹ (hàng đã lưu + snapshot process dùng chung của tick, `signals_at`), không `inspect_session`, không `ps`, không `lsof` cho từng phiên. Một tick supersede/auto-archive chỉ lấy tối đa **1 snapshot process** (không lấy lại nếu `signals_at` dưới 15s).
3. **`process_snapshot()` rẻ hơn**: không `shlex` từng dòng khi không cần; chỉ parse đầy đủ các tiến trình có tên CLI đã biết (claude/codex/opencode/agy); cache tổng của `process_snapshot` ≥ 2–5s dùng chung giữa mọi đường gọi; `lsof` chỉ cho pid cần và có cache theo pid+start time.
4. **Giữ `Bridge.lock` ngắn**: `supersede_sessions` không `json.loads` toàn bộ bảng `sessions` mỗi 10s; chỉ xét phần thay đổi (cursor/fingerprint) và không gọi `live_rcc_sessions()` (socket) khi không có terminal rcc. Không I/O (ps, lsof, socket, SQLite quan hệ) khi đang giữ `Bridge.lock`.
5. **Watcher thích nghi** (nếu 163 chưa đủ): khi có listener nhưng không có thay đổi, giãn tick đầy đủ (≥10s); supersede chạy thưa hơn (≥60s khi không có phiên đổi).
6. **Bridge cũ**: ghi vào README rằng bản trước `80448f4` poll hoàn tất mỗi 2s và phải nâng cấp; thêm log chẩn đoán một dòng cho mỗi vòng `_reap` chậm (>1s) với tên bước.
7. Không đổi hành vi nghiệp vụ 154–168 (cây phiên, auto-archive, force-close, supersede vẫn cho kết quả như cũ).

## Tiêu chí nghiệm thu (đo được)

- Mac, app nối, không agent chạy, 5 phút: bridge **CPU trung bình ≤ 2%**; `bridge.live_watch` p95 < 500ms và không có lượt > 2s; ≤ 1 lần `ps` và ≤ 1 lần `lsof` mỗi phút từ đường nền.
- Dump `kill -USR1` 30 lần/30s: không còn stack nền nào ở `process_snapshot`/`process_open_files` từ `supersede_sessions` hoặc `auto_archive`.
- Linux (vctech): sau khi app xem vài phiên, `_reap` ≤ 1% CPU (đo `/proc/PID/task`).
- Test đơn vị: `relation_closed` không gọi `inspect_session`/`process_snapshot` (mock đếm); một tick supersede với 500 phiên giả chỉ gọi `process_snapshot` ≤ 1 lần; cache `process_snapshot` có TTL; bridge test hiện có xanh, không nới test.

## Ngoài phạm vi

App Flutter, giao thức, task 162 (Codex), tối ưu máy (simulator, Xcode).

## Chỉ dẫn lượt triển khai hiện tại

- Chỉ sửa trong worktree của task; không đọc/sửa checkout khác, không lấy secret hoặc nội dung hội thoại thật. Không commit/push/merge/deploy, không restart bridge thật hay gửi signal cho dịch vụ ngoài worktree. Không SSH sang server thật khi chưa được điều phối cấp thao tác cụ thể.
- Một worker khác đang sửa verify 166–168: tập trung bridge và test Python, KHÔNG chạy Flutter hoặc scripts/verify.sh. Điều phối sẽ chạy verify gộp một lần sau review, tránh trùng bộ kiểm tra. Không nâng quyền nếu sandbox chặn.
- Được dựng bridge/fixture biệt lập trong worktree để đo hiệu năng. Các tiêu chí máy thật cần app idle 5 phút/Mac/Linux chỉ đánh dấu đạt khi có số đo thật; nếu chưa đo được ghi rõ chưa nghiệm thu, không suy ra từ unit test.
- Viết báo cáo trong worktree (ví dụ docs/task-169-report.md): nguyên nhân/sửa đổi, test lệnh và exit code, số đo thực có, tiêu chí còn chờ; kết thúc bằng Báo cáo theo AGENTS.md. Không nhờ worker thực hiện điều phối.
