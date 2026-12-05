---
id: "033"
title: Thêm CLI ngay trong sheet Session mới (chọn → cài → đăng nhập → tạo session)
phase: 6
depends: ["027", "029", "031"]
---
## Bối cảnh (người dùng 2026-12-05)
"nếu như tôi không chọn từ đầu không connect từ đầu thì không thêm lúc dùng thêm session được à"

Hiện tại `_NewSessionSheet` (`app/lib/features/lanes/global_lanes_screen.dart`, `_readyBackends` ~dòng 1689) chỉ cho chọn CLI thuộc `profile.enabledBackends ∩ controllableBackendsProvider`. CLI chưa bật cho server thì không hiện, người dùng phải vào Cài đặt → "CLI trên server". Màn Chat (`_newSession`) còn ẩn hẳn nút tạo khi không server nào có backend sẵn sàng.

## Yêu cầu
1. **Sheet Session mới hiện đủ 3 CLI** (opencode, Claude Code, Antigravity) cho server đang chọn, mỗi dòng có logo + trạng thái:
   - sẵn sàng → chọn được như hiện nay;
   - chưa bật / chưa cài → nhãn "Thêm" ; chưa đăng nhập → "Đăng nhập"; đang cài/đăng nhập → tiến trình; lỗi → thông báo + "Thử lại".
2. **Chọn CLI chưa sẵn sàng** → ngay trong sheet (không rời sheet, không mất model/tin nhắn đầu đã nhập):
   - thêm CLI vào `enabledBackends` của server (dùng lại `ConnectionManager.selectBackends(serverId, enabled ∪ {id})`, không làm rớt CLI đang dùng / không ngắt session đang chạy);
   - cài nếu thiếu (dùng luồng cài của 027, hiện log rút gọn);
   - chưa đăng nhập → hiện bước đăng nhập của 029 (dùng lại widget/controller `CliLoginSteps`/`cliAuthProvider` cho đúng một backend) trong sheet;
   - xong → CLI chuyển sẵn sàng, được chọn, nút "Tạo" bật lại.
3. Server chưa kết nối SSH → dòng CLI chưa sẵn sàng hiện "Cần kết nối server" + nút kết nối (dùng luồng kết nối hiện có), không treo.
4. Nút "Session mới" ở màn Chat hiện khi có ít nhất một server đã kết nối SSH (kể cả chưa có backend sẵn sàng), để vào được sheet và thêm CLI.
5. Sheet vẫn đúng yêu cầu task 025 (cuộn, không bị bàn phím che, picker đóng được).

## Phạm vi file
`app/lib/features/lanes/**`, `app/lib/features/servers/cli_selection.dart`, `app/lib/features/servers/cli_login_steps.dart` (chỉ tách/tái sử dụng), `app/lib/core/agents/**` và `app/lib/core/connection/connection_manager.dart` chỉ khi cần API thêm một backend; test tương ứng. Task 032 đang sửa `features/servers/**` và `server_profile.dart` — giữ thay đổi ở đó tối thiểu.

## Kiểm thử
- Widget (fake connection): server bật chỉ opencode → sheet hiện Claude "Thêm" → bấm → `selectBackends` nhận `{opencode, claude}`; giả lập cài xong + chưa đăng nhập → hiện bước đăng nhập; giả lập đăng nhập xong → Claude được chọn, "Tạo" bật; tin nhắn đầu đã nhập vẫn còn.
- Thêm CLI không đóng opencode client/session đang mở.
- Server chưa SSH → "Cần kết nối server".
- Test cũ của Session mới/lanes xanh.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo mô tả luồng và kết quả test.
