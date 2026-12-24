---
id: "156"
title: Bridge chấp nhận mật khẩu của từng thiết bị, không restart bridge vì 401 hay vì /info chậm
phase: 5
depends: []
---
## Mục tiêu
Nhiều thiết bị (iPhone, simulator, iPad, máy khác) dùng chung một bridge trên một server mà không giành nhau mật khẩu, không làm nhau bị 401 và không restart bridge (không cắt các lượt đang chạy). Một thiết bị nối lại hoặc `/info` chậm cũng không làm bridge restart.

## Đã thấy (11/12/2026, HP; cổng 4097; SSH qua Tailscale SSH)
- Mỗi thiết bị tự sinh mật khẩu bridge riêng, lưu cục bộ (`rc.bridge.password.<serverId>`), và gửi cho bridge qua stdin khi khởi động. Bridge chỉ giữ **một** mật khẩu trong bộ nhớ (`Bridge.password`, so bằng `hmac.compare_digest` ở `BridgeHandler`, `rc_bridge.py` ~14870).
- `ensureServer` (`app/lib/core/bridge/bootstrap.dart`) gọi `restartSafely()` khi `/info` trả 401, khi mã bridge đang chạy khác bản app, hoặc khi `/info` không trả lời trong 3 giây (`curl --max-time 3`) mà cổng vẫn có tiến trình nghe.
- Tái hiện thật: simulator nối lúc 10:30:48 → bridge restart 10:31:30 bằng mật khẩu của simulator → từ 10:31:31 iPhone nhận 401 liên tục (~50 lần/10 phút, mọi route) cho đến khi tắt. Lúc 11:30:15 iPhone nối lại: `/info` 401 → `bridge.stopped` 11:30:29 → `bridge.started` 11:30:31, các lượt đang chạy bị cắt (`claude_start_failed` 503 ở prompt đầu).
- Trong log, mỗi lần iPhone nối SSH (08:47, 09:39, 10:06, 10:21) cách 20–50 giây có một `bridge.started`; nhiều lần không có `bridge.stopped` trước đó (bị SIGKILL sau 15 giây chờ).

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`, `app/lib/core/bridge/` (nhất là `bootstrap.dart`, `rc_bridge_client.dart`), `app/test/`.

## Yêu cầu chi tiết
1. **Bridge chấp nhận một tập mật khẩu.** Bridge lưu trong thư mục trạng thái (`~/.local/state/remote-cli/`, mode 0600) một tệp các bản **băm có muối** (ví dụ HMAC-SHA256 với muối ngẫu nhiên của tệp) — **tuyệt đối không lưu chính mật khẩu** (macOS hiện cố ý không để mật khẩu trên đĩa). Tối đa 16 mục; thêm mục mới khi đầy thì bỏ mục dùng lâu nhất. Xác thực so băm của mật khẩu đến với từng mục bằng `hmac.compare_digest`, không lộ mục nào khớp qua thời gian đáng kể. Bridge đọc lại tệp khi thay đổi (kiểm `mtime`), không cần restart.
2. **Đăng ký mật khẩu không restart.** Thêm lệnh `rc_bridge.py --register-password` đọc mật khẩu từ dòng đầu stdin (cùng giới hạn độ dài như hiện nay), ghi băm vào tệp ở mục 1 một cách nguyên tử (ghi tệp tạm + đổi tên, khoá để hai lần đăng ký đồng thời không mất nhau). Không in mật khẩu ra stdout/stderr/log.
3. **Mật khẩu truyền lúc khởi động** (đường cũ qua stdin) cũng được thêm vào tập này, để app cũ chưa cập nhật vẫn xác thực được và không còn giành quyền với app mới.
4. **App (`ensureServer`)**:
   - Khi `/info` trả 401: chạy `--register-password` với mật khẩu của thiết bị (qua SSH, stdin), rồi thử lại `/info` tối đa 3 lần cách 300 ms. **Không restart.** Vẫn 401 thì báo lỗi rõ ràng (mã riêng), không restart.
   - Khi `/info` không trả lời (timeout/lỗi mạng) nhưng cổng có tiến trình nghe: chờ và thử lại đến hạn chung hiện có (20 giây), **không restart**, rồi báo `health_timeout` nếu vẫn không được.
   - Chỉ restart khi (a) bridge trả lời nhưng `scriptSha256` khác bản app mang theo (cập nhật mã), hoặc (b) người dùng chủ động (`forceRestart`), hoặc (c) không có tiến trình nghe để khởi động mới. Trường hợp (a) vẫn dùng đường dừng êm hiện có.
   - Đăng ký mật khẩu **trước** khi gọi các API khác khi bridge mới được khởi động.
5. **Cập nhật mã bridge (a) không làm hỏng thiết bị khác**: sau khi restart do cập nhật, tập băm vẫn còn (tệp ở mục 1), nên các thiết bị đã đăng ký xác thực ngay, không bị 401 hàng loạt.
6. Mật khẩu cũ của thiết bị đã đăng ký rồi không cần đăng ký lại ở các lần nối sau (kiểm bằng `/info`: 200 thì bỏ qua).
7. Bridge log mỗi lần xác thực thất bại có thêm bộ đếm theo phút (không ghi mật khẩu, không ghi băm), để phát hiện thiết bị lệch mật khẩu.
8. Không đổi API, định dạng dữ liệu khác, không đổi cách quản lý tài khoản Claude/Codex.

## Tiêu chí nghiệm thu (kiểm tra được)
Mỗi test mới đỏ trên code trước khi sửa, xanh sau khi sửa:
- Bridge nhận hai mật khẩu khác nhau (A qua stdin lúc khởi động, B qua `--register-password`): cả hai xác thực được (200), mật khẩu thứ ba bị 401. Tệp băm không chứa mật khẩu dạng rõ và có mode 0600.
- Hai tiến trình `--register-password` chạy đồng thời → cả hai mật khẩu đều còn trong tập.
- Đăng ký quá 16 mật khẩu → vẫn nhận mật khẩu mới nhất, bỏ mục cũ nhất; không lỗi.
- Restart bridge (dừng êm rồi khởi động bằng mật khẩu C) → A và B vẫn xác thực (băm giữ lại), không cần đăng ký lại.
- Trình dựng `ensureServer` (kết nối giả): `/info` 401 → gọi đăng ký rồi thử lại, **không** gọi dừng/khởi động bridge. `/info` timeout với cổng đang nghe → không dừng bridge. Khác `scriptSha256` → vẫn dừng êm và khởi động lại. Có `forceRestart` → restart.
- Hai "thiết bị" giả luân phiên nối 10 lần → bridge không restart lần nào; không có 401 kéo dài.
- Lỗi đăng ký (SSH lỗi) → báo lỗi, không restart.
- Log không chứa mật khẩu, băm hay `Authorization`.
- Test cũ chỉ được sửa ở chỗ trái với luật mới (ví dụ test mong đợi restart khi 401); liệt kê trong báo cáo.

## Ngoài phạm vi
Thay đổi giao thức xác thực (Basic), mã hoá đường truyền (đã qua SSH), quản lý nhiều bridge/cổng, task 155 (thăm dò `agy` chậm), hạn chờ 3 giây của lần kiểm tra `/info` khi xin kết nối (chỉ bỏ việc restart, không đổi hạn).
