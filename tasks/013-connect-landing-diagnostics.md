---
id: "013"
title: Kết nối xong vào thẳng chat (lane đang chạy hoặc phiên mới) + hiện lỗi kết nối chi tiết
phase: 5
depends: ["009d"]
---
## Bối cảnh (test máy thật 2026-12-04, iPhone 14 Pro, iOS 27, qua Tailscale)
- Người dùng thêm server Mac (`nguyenduc@100.104.220.44:22`, mật khẩu) → dòng server chỉ hiện chấm cam, **không có lý do lỗi**; phía Mac thấy kết nối SSH tới rồi ngắt. App không ghi lỗi gốc nào (mọi lỗi bị gộp thành câu chung trong `dartssh_connector.dart`), nên không chẩn đoán được.
- Người dùng: "lúc đầu kết nối vào app phải tự mở 1 phiên opencode cho tôi để tôi thao tác trực tiếp chứ hoặc phải tìm các lane đang chạy để hiển thị sẵn chứ".
- Console app có lỗi: `BGTaskSchedulerErrorDomain Code=3 Unrecognized Identifier=com.pravera.flutter_foreground_task.refresh`.

## Yêu cầu

### 1. Sau khi kết nối thành công → vào thẳng chỗ làm việc
- Kết nối xong (lần đầu hoặc chạm vào server ở tab Connect) → **tự chuyển sang tab Chat, lọc sẵn server đó** (cơ chế lọc của 009c).
- Nếu server **có session** (không tính session tạm/lưu trữ): hiện danh sách; nếu có đúng **một** session đang chạy hoặc đang chờ bạn → mở thẳng session đó.
- Nếu server **chưa có session nào**: tự tạo **một phiên mới** ở project mặc định rồi mở chat, ô nhập được focus sẵn. Project mặc định = project dùng gần nhất trên server đó (nhớ phía app), không có thì project đầu tiên của `GET /project`, không có nữa thì thư mục home của user SSH. Không gửi tin nào — chỉ tạo session rỗng.
- Màn kết nối (danh sách bước) chỉ hiện khi đang kết nối hoặc lỗi; thành công thì tự rời đi (vẫn mở lại được từ ⋯ của server).

### 2. Lỗi kết nối phải nhìn thấy và chẩn đoán được
- Dòng server ở tab Connect: khi lỗi → chữ đỏ ngắn dưới tên ("Sai mật khẩu", "Không tới được 100.104.220.44:22", "Không tìm thấy opencode", "opencode không phản hồi"…) và chạm vào mở màn kết nối có bước bị ✗.
- Màn kết nối: dưới bước lỗi hiện **chi tiết kỹ thuật thu gọn** ("Chi tiết ▾"): kiểu lỗi gốc + thông điệp (vd. `SSHAuthFailError: All authentication methods failed`, `SocketException: Connection refused (errno 61)`, exit code + stderr rút gọn của lệnh tìm/khởi động opencode), có nút **Sao chép**. **Không bao giờ** chứa mật khẩu/private key/token (chạy qua bộ che secret của task 010).
- `ConnectionFailure` mang thêm `step` và `detail` (lỗi gốc đã che). Không gộp mất lỗi gốc nữa.
- Ghi log có cấu trúc (`dart:developer` `log()` với name `rc.connect`) cho từng bước: bắt đầu/kết thúc/lỗi, thời gian — để `devicectl --console` / Console.app đọc được. Không log secret.
- Kiểm tra hỗ trợ **keyboard-interactive**: macOS sshd (UsePAM yes) có thể đòi `keyboard-interactive` thay vì `password`. Nếu dartssh2 hỗ trợ `onUserInfoRequest`, trả mật khẩu cho prompt kiểu "Password:" — để đăng nhập mật khẩu chạy được với mọi cấu hình sshd. Test với fake.

### 3. Sửa cấu hình nền iOS
- Thêm `BGTaskSchedulerPermittedIdentifiers` chứa `com.pravera.flutter_foreground_task.refresh` vào `ios/Runner/Info.plist` (và `UIBackgroundModes` `fetch`/`processing` nếu plugin yêu cầu — đọc README của `flutter_foreground_task` bản đang dùng). Không thêm dependency.

## Phạm vi file
`lib/core/ssh/**`, `lib/core/connection/**`, `lib/features/servers/**` (connection_screen, server_list_screen), chỗ điều hướng trong `lib/router.dart`/`lib/ui/shell/**`, `lib/features/lanes/**` (chỉ phần mở/tạo session sau kết nối), `ios/Runner/Info.plist`, test tương ứng.

## Test
- Unit: ánh xạ lỗi → (step, thông điệp ngắn, detail đã che) cho: sai mật khẩu, keyboard-interactive, refused, timeout, DNS, host key từ chối, không tìm thấy opencode (exit 127), opencode không healthy. Detail không chứa secret.
- Widget: dòng server lỗi hiện chữ đỏ; màn kết nối hiện "Chi tiết" + Sao chép; kết nối xong → tab Chat lọc server; 0 session → tạo phiên mới và mở chat (fake client nhận đúng `POST /session` với directory đã chọn); 1 session đang chờ → mở thẳng.
- **Smoke thật**: `tool/ssh_smoke.dart` (RC_SSH_*) thêm chế độ đăng nhập mật khẩu nếu có `RC_SSH_PASSWORD` (không bắt buộc, không in mật khẩu); in các bước kèm thời gian.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `flutter build ios --simulator --debug` thành công.
3. Ảnh Simulator: màn kết nối có bước lỗi + Chi tiết mở; tab Chat ngay sau kết nối (vào `.runs/013/shots/`, không commit, không test ghi file).
