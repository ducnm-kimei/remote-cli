---
id: "117"
title: Giảm độ trễ yêu cầu rc-bridge khi có hàng nghìn quan hệ phiên
phase: 1
depends: ["116"]
---
## Số đo trên server thật sau task 116 (~7.800 cạnh, ~9.200 nút, 4 tài khoản, ~430 transcript)
Trong 6 phút: 153 yêu cầu lỗi hoặc chậm >= 1s; 89 cái > 3s; 29 cái > 10s (app hết giờ ở 10s).

| route | trung bình | lớn nhất |
|---|---|---|
| `/sessions` | 4,5s | 15s |
| `/sessions/:id` | 10,5s | 37s |
| `/session-links/protect` | 10,2s | 50s |
| `/session-links/check` | 9,4s | 16s |
| `/info` | 6,2s | 22s |

Một lần `GET /session-links` trả 500: `OperationalError` (database is locked) sau 10s. Một lượt `refresh_snapshot` mất 11–13s.

## Nghi vấn (phải đo để xác nhận trước khi sửa)
- `SessionLinks.check` đọc toàn bộ `edges`, `nodes`, `leases`, `launches` mỗi lần gọi, và được gọi cho từng phiên.
- `merge_native_children` (gọi từ `discover_session_children` trong `relation_protected`) đọc toàn bộ `edges` và `native_children`, giữ `BEGIN IMMEDIATE` cả khi không có gì mới.
- `Bridge.lock` bị giữ trong lúc đọc đĩa/SQLite quan hệ, nên mọi yêu cầu xếp hàng sau.
- `/session-links/protect` mở một giao dịch riêng cho từng mục.
- `import_files` chạy trong mỗi `check`.

## Yêu cầu
1. Viết benchmark/test tái hiện quy mô trên (8.000 cạnh, 4 tài khoản, vài trăm phiên, nhiều yêu cầu đồng thời) và ghi số trước/sau vào báo cáo.
2. Chỉ đọc phần cần của đồ thị quan hệ (theo chỉ mục), không đọc cả bảng; đường không có gì mới không xin khoá ghi; gộp giao dịch khi ghi nhiều mục.
3. Không giữ `Bridge.lock` trong lúc quét thư mục hoặc chờ khoá SQLite của quan hệ. Cân nhắc `journal_mode=WAL` cho `relations.sqlite3` (hook/wrapper tiến trình khác cũng ghi file này; phải còn tương thích).
4. Ghi lý do chi tiết khi một phiên bị giữ vì quan hệ (chỉ đếm theo loại: con đang chạy, con chưa rõ, con chưa lưu trữ, còn trong 5 phút chờ, project không đọc được).
5. Subagent gốc của Claude bị ngắt giữa chừng không được giữ phiên cha mãi: nếu phiên cha **không có tiến trình sống** và transcript của subagent không đổi quá 30 phút thì coi là đã đóng. Phiên cha còn tiến trình sống thì giữ nguyên hành vi.

## Mục tiêu nghiệm thu (trong benchmark)
`/sessions/:id`, `/session-links/check`, `/session-links/protect` p95 < 1s khi có 8 yêu cầu đồng thời; không có `database is locked`; mọi quy tắc an toàn hiện có (phiên cha còn con đang chạy không bị lưu trữ) vẫn có test và vẫn đạt.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/`. Task khác đang sửa phần Codex trong cùng file: **không đụng code Codex**.
Không chạy `scripts/verify.sh` (script tự chạy sau khi bạn xong).
