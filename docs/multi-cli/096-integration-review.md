# 096 — Tích hợp 091–095 và sửa lỗi gate

## Đầu vào và phạm vi

Cây `task/096` được điều phối chuẩn bị từ `origin/main`, đã merge 091–095
(HEAD khi bắt đầu: `32dd8e4`) và áp dụng các thay đổi chưa commit của 091–094.
Worker tiếp tục trực tiếp trên cây này. Không còn unmerged entry hoặc conflict
marker khi bắt đầu. Các phần cùng sửa bridge/models/handoff/rc_bridge đã được
kiểm tra qua test chung; không cần giải quyết lại conflict văn bản.

Các thay đổi được bàn giao vẫn giữ trong diff: discovery/account của 091,
bàn giao nguồn hết limit của 092, quyền thông báo OS/native/settings của 093,
áp dụng provider an toàn của 094 và metadata/cache/thứ tự response của 095.
Không thêm dependency. Mọi thao tác và log của worker nằm trong worktree 096.

## Lỗi và kết quả sửa

- **TTL auth:** trước sửa, `DiscoveryProbes.finish` ghi thời gian khi HTTP đọc
  future đã hoàn tất. Kết quả có thể được giao quá 30 giây sau khi probe xong.
  Worker nay trả cả kết quả và mốc monotonic lúc kết thúc; đọc hoặc giao kết quả
  không gia hạn TTL. Cache hết hạn bị từ chối kể cả `auth=false`.
- **Warm refresh:** auth đã xác minh còn TTL được giữ khi probe thay thế đang
  chờ; invalidate/signature mới vẫn loại bỏ ngay. Metadata capability được giữ
  đồng thời với `discoveryPending=true` cho probe chưa công bố. Live initialize
  mới hơn vẫn thắng profile cũ. Không chờ probe dưới khóa SQLite/session.
- **Connection forwarder:** lỗi socket trước accept, như reset khi thay SSE,
  được xử lý tại listener. Kênh đang mở và request sau vẫn dùng được. Test dùng
  listener có thể chèn lỗi để tái hiện xác định; log chỉ ghi mã sự kiện.
- **Bridge chat/golden:** fixture hiện cung cấp `completedAt`, `turnComplete`
  và `finish` theo hợp đồng 095. Test chat còn kiểm mốc completion gốc và ID
  response của lane; adapter không suy đoán completion từ giờ nhận sự kiện.
- **Bridge notification:** kiểm rằng preview Claude không phát sinh thêm lần
  đọc lịch sử OpenCode, sau các lookup snapshot có giới hạn lúc bootstrap.
- **Worktree snapshot:** kiểm chính xác bốn lookup response mới, đúng directory,
  cửa sổ 20 message và ngân sách tối đa tám; refresh giữ nguyên revision không
  đọc lại, session mới chỉ thêm lookup của nó. Vẫn kiểm tổng request, số trang,
  fallback directory và giới hạn đồng thời.
- **Multi-CLI:** fixture dùng response hoàn tất riêng cho comparator mới; giữ
  kiểm tra thứ tự, logo, ID trùng khác backend/server, filter và golden gốc.
- **Soft-denied tools:** `part.updated` nay chứa cả text tuyệt đối trước completion.
  Test lọc đúng `type=tool`, vẫn yêu cầu có tool và status cuối là `error`,
  không có interactive permission. Không thêm status giả cho text.

## File worker sửa thêm

- `bridge/rc_bridge.py`
- `bridge/tests/test_account_loading.py`
- `bridge/tests/test_antigravity.py`
- `app/lib/core/connection/connection_forwarder.dart`
- `app/test/core/connection/connection_forwarder_test.dart`
- `app/test/core/notify/bridge_notification_test.dart`
- `app/test/features/chat/bridge_chat_test.dart`
- `app/test/features/chat/bridge_chat_golden_test.dart`
- `app/test/features/lanes/worktree_sessions_test.dart`
- `app/test/features/lanes/multi_cli_screen_test.dart`
- `docs/multi-cli/096-integration-review.md`

Các file dirty khác đã có từ đầu vào của điều phối được giữ nguyên. Formatter
chạy trên toàn bộ file Dart thay đổi so với `origin/main`, kể cả file mới.

## Kiểm tra worker

Log lệnh và exit thật nằm trong `.runs/integration-096/`; mỗi log có file `.exit`
cùng tên. Không có helper khóa Flutter trong worktree được bàn giao; mọi lệnh
Flutter của worker chạy tuần tự, test dùng `--concurrency=1`.

| Kiểm tra | Kết quả | Log |
|---|---|---|
| Nhóm 6 file Flutter của gate 095 + regression accept socket | 45 pass, exit 0 | `flutter-gate-regressions-final.log` |
| 28 file Flutter liên quan 091–095 | 348 pass, exit 0 | `flutter-integration-related.log` |
| Auth/loading/TTL/response pagination và soft-denied tools | 23 pass, exit 0 | `python-account-response-final.log` |
| Account registry, auth/capability discovery và warm image refresh | 29 pass, exit 0 | `python-discovery-related-final.log` |
| `flutter analyze --no-pub` | Không có issue, exit 0 | `analyze-final.log` |
| Dart format ổn định | 80 file, 0 thay đổi, exit 0 | `format-stability.log` |

Test TTL/Event đã đỏ trước sửa cho kết quả chưa giao quá TTL và cache hết hạn;
test giữ auth đã xác minh trong warm refresh cũng đỏ trước sửa. Bốn test warm
capability phát hiện cờ pending bị mất sau đổi cache, được giữ đầy đủ assertion
và sửa ở production code. Golden không được cập nhật để che sai khác.

Tổng kiểm tra liên quan: **393 Flutter test và 52 Python test xanh**.
`git diff --check` xanh; không có unmerged entry hoặc conflict marker.

## Gate và giới hạn còn lại

Worker không chạy `scripts/verify.sh`, build hoặc deploy theo phân công 096.
Chưa có `verify.status=ok` cho cây tích hợp cuối; các kết quả trên chỉ xác nhận
test/analyze liên quan. Điều phối cần full verify cuối với status OK và exit 0
trước build iOS Release/deploy đã được cấp quyền.

Chỉ dùng fixture/fake, subprocess thử nghiệm và loopback. Chưa kiểm chứng HP/Mac
end-to-end, hai tài khoản thật hoặc quyền thông báo trên iPhone/Android thật;
native Swift/Kotlin chưa qua mobile build trong worker. Lịch sử thiếu bằng chứng
completion/timestamp vẫn dùng fallback ổn định của 095, không suy đoán từ mtime,
activity hoặc giờ nhận. Không commit, push, PR, merge hay thay đổi server thật.
