---
id: "192"
title: "App: công tắc bỏ qua quyền theo server"
phase: 0
depends: []
---
## Mục tiêu
Người dùng bật/tắt "Bỏ qua quyền" cho từng server ngay trong app. Bridge (task 191, làm song song) lo phần thực thi.

## Phạm vi (file/thư mục được phép sửa)
- `app/lib/**`, `app/test/**`

## Yêu cầu chi tiết

### Hợp đồng API của bridge
- `GET /info` có `"bypassPermissions": <bool>`; thiếu trường = bridge cũ, không hỗ trợ.
- `POST /bypass-permissions` body `{"enabled": <bool>}` → `{"enabled": <bool>}`.

### Yêu cầu
1. `BridgeInfo` đọc trường trên (null khi thiếu); `RcBridgeClient` thêm hàm đặt công tắc. Kiểm tra định tuyến đường dẫn trong `dual_ssh_connection.dart` để request mới đi đúng bridge.
2. Màn Cài đặt: công tắc "Bỏ qua quyền" theo server đang chọn (cùng kiểu chọn server như các cài đặt theo server hiện có), phụ đề: "Claude, OpenCode, Antigravity, Codex và phiên con không hỏi xin quyền".
3. Bật phải qua hộp xác nhận: "Agent sẽ chạy lệnh, sửa/xoá file, merge trên server mà không hỏi. Codex chạy không sandbox. Luật duyệt và Auto merge không còn tác dụng." Tắt không cần xác nhận.
4. Bridge cũ/chưa kết nối: công tắc bị vô hiệu, ghi "Cần cập nhật bridge" hoặc "Chưa kết nối". Lỗi khi đặt: giữ giá trị cũ, hiện thông báo lỗi.
5. Khi server đang bật: chỗ điều khiển Auto access / Auto merge trong chat (`session_automation_controls.dart`) hiện một dòng "Đang bỏ qua quyền (cài đặt server)" thay cho hai công tắc đó.
6. Trạng thái luôn lấy từ bridge (`/info`), không lưu bản sao cục bộ làm nguồn sự thật; làm mới khi mở màn Cài đặt và sau khi đặt.

## Tiêu chí nghiệm thu (kiểm tra được)
- Test model (có/thiếu trường), client (đúng method/path/body), màn Cài đặt (bật có xác nhận, huỷ thì không gửi, bridge cũ thì vô hiệu), controls trong chat.
- `flutter analyze` sạch; test liên quan xanh; `scripts/verify.sh` không đỏ thêm so với `origin/main`.

## Ngoài phạm vi
- Mọi thay đổi trong `bridge/`.
- Server chỉ chạy OpenCode không có bridge.
