---
id: "176"
title: Tự theo phiên bản opencode sau khi opencode tự cập nhật
phase: 6
depends: []
model: glm
---

## Mục tiêu

opencode tự cập nhật file chạy trên server, nhưng `opencode serve` đang chạy vẫn là bản cũ cho tới khi khởi động lại. App đọc phiên bản từ **file chạy** (`opencode --version`) để chọn giao thức, nên nói giao thức mới với server bản cũ và báo "Phiên bản opencode không khớp giao thức", không tự gỡ được.

Sau task này: app và bridge chọn giao thức theo **server đang chạy**, phát hiện server cũ hơn file chạy, và tự khởi động lại server bằng bản mới khi an toàn. Người dùng không phải làm gì sau mỗi lần opencode cập nhật.

Hiện trạng đo trên Mac (2026-12-17):

- File chạy `~/.nvm/versions/node/v20.19.0/bin/opencode` là `v2.5.1` (tự cập nhật 10:59, gói đổi sang `@opencode/cli`).
- Server cổng 4096 (pid mở từ 15/12, do LaunchAgent `dev.remotecli.opencode` chạy với `KeepAlive`) trả `GET /global/health` = `{"healthy":true,"version":"1.19.6"}`.
- `app/lib/core/opencode/bootstrap.dart`: `detectVersion(binary)` quyết định `protocol`; lỗi HTML-thay-JSON ném `opencodeProtocolMismatch` ngay, không thử khởi động lại (`opencode_connection.dart` khoảng dòng 165, `bootstrap.dart` khoảng dòng 337).
- `v2StopCommand` chỉ `kill` tiến trình nghe cổng 4096; với LaunchAgent/systemd có `KeepAlive`, dịch vụ bật lại ngay `opencode serve` **không có** `OPENCODE_SERVER_PASSWORD`, tranh cổng với lệnh `v2StartCommand` của app.

## Yêu cầu chi tiết

1. **Giao thức theo server đang chạy.** Khi kết nối, thăm dò server cổng 4096 trước (v1 `GET /global/health`; v2 health qua `/api` như `OpencodeV2Client`) để biết phiên bản và giao thức thật. Client (`OpencodeV1Client`/`OpencodeV2Client`) chọn theo server đang chạy. Phiên bản file chạy chỉ dùng để quyết định khởi động lại và lệnh khởi động. Không còn trường hợp server bản cũ vẫn sống mà app báo lỗi lệch giao thức.
2. **Phát hiện server cũ.** Có hàm thuần so sánh `installed` (file chạy) và `running` (server) trả trạng thái: `current`, `stale` (khác phiên bản), `unknown` (không đọc được một trong hai). So sánh bằng `SemanticVersion` sẵn có.
3. **Tự khởi động lại khi an toàn.** Trạng thái `stale` và **không có** phiên bận, quyền đang chờ hay câu hỏi đang chờ trên server (đọc `session/status`, permission, question theo giao thức của server đang chạy) → khởi động lại server bằng file chạy mới, theo giao thức của bản mới, rồi kết nối lại. Mỗi lần kết nối tự khởi động lại tối đa một lần; thất bại thì giữ thông báo lỗi có chi tiết.
4. **Đang bận thì không cắt ngang.** `stale` mà có phiên bận: vẫn kết nối server cũ bằng giao thức của nó; hiện dải báo ở màn server và màn lanes: "opencode đã cập nhật <running> → <installed>, server vẫn chạy bản cũ", nút "Khởi động lại ngay" (xác nhận vì sẽ dừng phiên đang chạy) và tự khởi động lại khi server rảnh ở lần kiểm tra kế tiếp.
5. **Dịch vụ launchd/systemd.** Khi server do LaunchAgent `dev.remotecli.opencode` hoặc systemd user `opencode-remote.service` quản lý, dừng/khởi động qua trình quản lý dịch vụ (`launchctl kickstart -k`, `launchctl bootout`/`bootstrap`, `systemctl --user restart`), không `kill` để `KeepAlive` bật lại. Với v2, dịch vụ phải chạy có mật khẩu: lưu mật khẩu vào file quyền 0600 dưới `~/.local/state/remote-cli/` (không ghi vào plist/unit, không ghi log) và để dịch vụ đọc file đó lúc khởi động; cập nhật plist/unit khi chuyển từ v1 sang v2. Không còn tranh cổng giữa dịch vụ và lệnh khởi động của app.
6. **Bridge báo trạng thái.** `bridge/rc_bridge.py` (luôn chạy trên server) kiểm tra định kỳ, tối đa mỗi 5 phút và có cache, phiên bản file chạy opencode và phiên bản server `RC_OPENCODE_URL`; đưa vào phản hồi trạng thái/health sẵn có của bridge một khối `opencode: {installed, running, state}`. App qua relay (điện thoại) dùng khối này để hiện dải báo ở mục 4. Bridge không tự khởi động lại server trong task này.
7. **Bản mới hơn bản đã kiểm.** Thêm hằng `maxTestedOpencode` cạnh `minSupportedOpencode` (giá trị: bản v2 cao nhất test hiện phủ). File chạy mới hơn → vẫn thử bằng giao thức suy ra từ major; nếu vẫn lệch giao thức, thông báo nói rõ "opencode <x> mới hơn bản app đã kiểm (≤ <maxTested>), hãy cập nhật app" thay cho câu chung chung.
8. Thông báo lỗi `opencodeProtocolMismatch` còn lại (nếu có) phải nói cách gỡ và có nút "Khởi động lại opencode" ngay trên thông báo.
9. Không đổi cấu hình `autoupdate` của opencode, không tự cập nhật/hạ cấp opencode, không đụng cấu hình provider.

## Phạm vi file

`app/lib/core/opencode/`, `app/lib/core/connection/`, `app/lib/core/bridge/`, `app/lib/features/servers/`, `app/lib/features/lanes/` (chỉ dải báo), `app/test/`, `bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`, `docs/`. Không sửa `scripts/`, `VERSION`, `PLAN.md`.

## Tiêu chí nghiệm thu

1. Test hàm so sánh ở mục 2: cùng bản, khác bản (1.19.6 ↔ 2.5.1), prerelease, không đọc được.
2. Test bootstrap với executor giả:
   - file chạy 2.5.1, server 1.19.6, server rảnh, dịch vụ launchd → dừng/khởi động qua `launchctl`, không `kill` trần; sau đó kết nối bằng v2 có mật khẩu.
   - như trên nhưng có phiên bận → kết nối v1 tới server cũ, trạng thái `stale`, không khởi động lại.
   - server không do dịch vụ quản lý → dùng lệnh dừng/khởi động hiện có.
   - khởi động lại thất bại → lỗi có chi tiết, không lặp vô hạn.
3. Test mật khẩu v2 của dịch vụ: file 0600, mật khẩu không có trong plist/unit, lệnh hay log.
4. Test bridge: khối `opencode` đúng ba trạng thái; cache không gọi `opencode --version` quá một lần trong 5 phút; server không phản hồi → `unknown`, bridge vẫn trả health.
5. Test widget: dải báo hiện khi `stale` và có nút; xác nhận trước khi khởi động lại lúc có phiên bận.
6. `scripts/verify.sh` xanh.
7. Báo cáo ghi rõ phần chưa kiểm trên máy thật (Linux systemd, điện thoại qua relay).
