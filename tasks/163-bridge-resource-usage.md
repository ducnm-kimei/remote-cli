---
id: "163"
title: Bridge không chiếm tài nguyên khi rảnh: cắt vòng request lặp, archive tăng dần, publisher/live-watch có ngân sách
phase: 5
depends: ["158"]
---

> Trạng thái: **ĐÃ CHỐT phạm vi, CHƯA CHẠY — chờ lệnh của người dùng.** Phạm vi (B): bridge + app polling tối thiểu. Watchdog bật (mặc định 30 phút, env `RC_CLI_STUCK_SECONDS`). Metrics nhẹ trong `/info` bật. Thẻ processing trong chat giữ nguyên. Chạy ở worktree riêng sau khi task 162 merge (hoặc khi người dùng yêu cầu).

## Mục tiêu

Bridge chỉ tốn tài nguyên khi thực sự có việc. Khi app đã nối mà không có lượt chat nào chạy: CPU trung bình ≤ 2% (đo trên tiến trình bridge, không tính app/CLI con), request đọc chi tiết phiên p95 < 100ms, không còn vòng request lặp, thread ổn định. Giữ nguyên realtime và độ trễ danh sách của 154–161.

## Bằng chứng (đo 12/12/2026, bridge cài sẵn = build `bf0456f`, đã có phần lớn 158)

Log `~/.local/state/remote-cli/bridge.log`, cửa sổ 05:06–10:49 (5h43m, gần như không có lượt chat chạy):

| Mục | Số lần | CPU | Ghi chú |
|---|---|---|---|
| `GET /sessions/:id` 200 | 860 | **40 phút** (TB 2,8s; p95 7,4s) | App poll phiên đang mở ~24s/lần. Handler chạy `inspect_session` → `process_snapshot()` (`ps`), `ClaudeSignals.snapshot`, quét transcript, `discover_session_children`, rồi mới trả row. Cache chỉ 0,25s. |
| `PATCH /sessions/:id` 409 | 792 | **11 phút** (TB 844ms) | App thử gửi/stop một phiên "busy" mỗi ~26s và bị 409; phiên busy vì con `claude -p` (pid 62550) treo **9h18m**. |
| `GET /info` 401 | 889 | 33s | App giữ auth cũ, retry ~23s/lần, không re-register dứt điểm. |
| `GET /info` 200 | 62 | 245s (TB 4s, p95 12s) | Nghẽn lock với scan/inspect. |
| `GET /accounts` 200 | 44 | 215s (p95 **29,5s**) | Nghẽn lock; không phải bản thân handler đắt. |
| `refresh_snapshot` | 25 | **23,6 phút** | Trong đó `archive_ms` = **21,3 phút** (mỗi lượt 15–50s) — auto-archive quét toàn bộ session mỗi ~5 phút. |
| CPU tổng bridge | — | 7h39m/16h40 (≈27,5%); burst 44–93% | 21–23 thread; sample thấy nhiều thread trong `sqlite`+`read`+`json`. |

Suy ra các nguồn đốt CPU (theo mức độ):

1. **Vòng request của app vào một phiên treo**: `GET /sessions/:id` + `PATCH /sessions/:id` (409) lặp mỗi ~25s, mỗi lần lại `ps` + scan registry/transcript → ~15% CPU liên tục.
2. **Auto-archive toàn bộ** trong `refresh_snapshot` (~7% CPU + giữ lock, làm /info,/accounts chậm).
3. **`worker_publisher` chạy gần như liên tục**: `worker_watch` không có TTL; `messages()` thêm **mọi session đã xem**; khi `len(watched) > WORKER_PARENT_LIMIT (20)` hoặc cursor ≠ 0 thì tự `request_worker_publish()` ngay → vòng 0,3s/lượt, mỗi lượt tính lại `worker_cards` (SQLite relations + transcript + JSON) cho 20 phiên, dù không có gì đổi. Đây là phần CPU nền còn lại.
4. **`LiveSessionWatcher` 1,5s/lượt**: `stat` tới 4096 file × nhiều backend (Claude projects, registry, codex depth 3, opencode) + dir; churn I/O/CPU liên tục.
5. 21–23 thread khi chỉ có 1 client (nhiều khả năng mỗi kênh SSE/keep-alive một thread); cần đặt trần và timeout.

## Phạm vi được phép sửa

`bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`, và **phần app tối thiểu** `app/lib/features/chat/`, `app/lib/features/lanes/`, `app/test/` cho polling/backoff/401 (nếu tách task thì để task riêng).

## Yêu cầu

1. **Đo trước/sau** bằng: `top -l`/`sample`, đếm thread 20s, đếm request lặp trong log, số `ps`/`lsof` con, thời gian `refresh_snapshot`/`archive_ms`, p50/p95 các route. Ghi số vào báo cáo; không log nội dung chat/prompt/đường dẫn đầy đủ.
2. **Cắt vòng request lặp**:
   - `GET /sessions/:id` trả từ snapshot/cache có TTL (1–2s), **không** chạy `process_snapshot`/registry/transcript mỗi GET; chỉ `inspect_session` khi `refresh=1` hoặc dữ liệu quá cũ. Mục tiêu p95 < 100ms.
   - App: ưu tiên sự kiện `session.updated`/SSE thay vì poll; poll thưa (30–60s), dừng khi app nền; **409 session_busy thì không retry** (chờ sự kiện hoặc người dùng bấm); 401 thì re-register một lần rồi backoff, không lặp vô hạn.
   - Watchdog phiên treo: runtime không có output/last_used quá hạn hoặc con `-p` mồ côi sau khởi động → đánh dấu `failed/stopped`, dừng con, xoá busy để app hết 409. Không log prompt.
3. **Auto-archive tăng dần**: chỉ xét session có metadata thay đổi; xử lý tối đa N mục/≤2s mỗi lượt, lưu cursor, phần còn lại lượt sau; tách khỏi đường request; mục tiêu mỗi lượt ≤2s và ≤1% CPU trung bình.
4. **Publisher có ngân sách**:
   - `worker_watch` có TTL (10 phút không có hoạt động thì bỏ), trần ≤20; **parent đang có worker ẩn được ưu tiên và không bị đẩy khỏi trần**.
   - Chốt phương án thận trọng cho thẻ processing: `messages()` **vẫn "touch" phiên vừa mở chat** (để thẻ tươi như hiện nay) nhưng touch có TTL 10 phút; khi mở chat có worker ẩn, bridge refresh ngay **một lượt có ngân sách**. Không đụng đường gửi tin (`POST /sessions/:id/prompt`, queue, interrupt không phụ thuộc `worker_watch`).
   - **Không bỏ thẻ tiến trình (processing card) trong chat**: giữ nguyên việc hiện/ẩn thẻ `workerTask`, logo CLI, trạng thái, `%`, thẻ "+K", chạm mở phiên con và cập nhật tại chỗ. Tối ưu chỉ đổi **tần suất tính lại** (chỉ khi có worker thật/thay đổi) và thêm TTL cho watch; khi mở một chat có worker ẩn, bridge chủ động refresh một lượt có ngân sách để thẻ hiện ngay (không chờ tick 5s).
   - Không re-arm ngay khi cursor ≠ 0; lượt kế tiếp sau delay tối thiểu hoặc gộp đủ vòng; bỏ qua parent không đổi (fingerprint relations + trạng thái worker). Idle chỉ còn tick 5s.
5. **Live watcher thích nghi**: 1,5s khi vừa có thay đổi, giãn 10–30s khi yên; so mtime thư mục trước khi `stat` file; giảm MAX; không quét codex depth-3 toàn bộ mỗi 1,5s.
6. **Giảm nghẽn lock/thread**: coalesce định kỳ `/info`, `/accounts`, `/sessions`; không giữ `Bridge.lock` khi IO; đặt trần thread, timeout kênh SSE rảnh; thêm số đo per-loop (publisher, watcher, scan/archive) vào log chẩn đoán.
7. Không đổi giao thức, không đổi hành vi nghiệp vụ 154–161; app cũ vẫn dùng được.

## Tiêu chí nghiệm thu (đo được)

- App nối, không có agent chạy, 5 phút: bridge **CPU trung bình ≤2%**; **không còn** `GET /sessions/:id` >1s lặp lại; p95 detail <100ms; `/info` p95 <500ms; thread ổn định (±2), không tăng; ≤1 lần `ps`/`lsof` mỗi phút.
- Sau khi watchdog chạy: hết chuỗi `PATCH 409`; 401 không lặp quá 1 lần/phút.
- `refresh_snapshot` mỗi lượt <3s, `archive_ms` ≤2s; 1 phiên agent chạy: CPU ≤10% (không tính CLI con); 4 phiên nền ≤15%.
- 10k session: list vẫn <2s; worker cards vẫn cập nhật khi có worker thật; realtime không đổi.
- Có test đơn vị cho: TTL/prune watch, publisher không re-arm vô hạn, archive cursor/budget, watchdog con treo, cache detail; test bridge hiện có xanh; không sửa hành vi app ngoài polling/backoff/401.

## Ngoài phạm vi

Đổi UI/giao thức; task 162 (Codex compatibility); tối ưu máy (simulator/InstantView).
