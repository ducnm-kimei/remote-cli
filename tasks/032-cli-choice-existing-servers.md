---
id: "032"
title: Server cũ cũng được hỏi chọn CLI; bỏ nhãn "sắp hỗ trợ điều khiển"; lối vào thêm CLI từ màn kết nối
phase: 6
depends: ["027", "031"]
---
## Bối cảnh (test máy thật 2026-12-05)
"tôi mới chỉ thấy mỗi opencode mà chưa thấy option của claude hay antigravity trong danh sách chọn CLI"

Nguyên nhân Claude đã xác định:
- `ServerProfile.fromJson` (`app/lib/features/servers/server_profile.dart` ~dòng 85): `hasSelectedBackends: json['hasSelectedBackends'] as bool? ?? true` → mọi server lưu trước task 027 bị coi là **đã chọn** (chỉ opencode) → `ConnectionManager` (~dòng 383) bỏ qua bước `CliSetupPhase.choosing`, người dùng không bao giờ thấy danh sách chọn CLI.
- `cliStatusLabel` (`app/lib/features/servers/cli_selection.dart`) vẫn hiện "Đã cài — sắp hỗ trợ điều khiển" cho Claude/Antigravity dù task 031 đã hỗ trợ điều khiển.
- Màn kết nối (khi đã `ready`) không có lối vào để thêm CLI; chỉ có trong Cài đặt → "CLI trên server", người dùng khó tìm.

## Yêu cầu
1. **Server cũ được hỏi một lần**: profile JSON không có khóa `hasSelectedBackends` → coi là chưa chọn (`false`), giữ `enabledBackends` hiện có (opencode) làm lựa chọn tích sẵn. Lần kết nối tiếp theo hiện bước "Chọn CLI" (đã phát hiện trạng thái từng CLI). Sau khi người dùng bấm "Tiếp tục" → lưu `hasSelectedBackends: true`, các lần sau tự kết nối như bình thường. Profile mới tạo vẫn như hiện tại.
2. **Nhãn trạng thái**: bỏ "sắp hỗ trợ điều khiển"; CLI đã cài hiện "Đã cài" + phiên bản, kèm trạng thái đăng nhập (đã/chưa đăng nhập) nếu có.
3. **Lối vào từ màn kết nối**: khi `ready`, dưới tóm tắt CLI có nút "Thêm/đổi CLI" mở cùng `CliSelection` (chế độ settings) — chọn thêm Claude/Antigravity → cài nếu thiếu → bước đăng nhập (029) hiện ngay trên màn đó.
4. Không làm hỏng: kết nối tự động lần 2 cho server đã chọn; test cũ xanh.

## Phạm vi file
`app/lib/features/servers/**`, `app/lib/core/connection/connection_manager.dart` (chỉ nếu cần cho mục 1/3), test tương ứng.

## Kiểm thử
- Unit: `ServerProfile.fromJson` không có khóa → `hasSelectedBackends == false`, `enabledBackends == {opencode}`; có khóa `true` → giữ nguyên.
- Widget/integration (fake SSH): profile cũ → kết nối → hiện `cli-selection` có 3 lựa chọn, opencode tích sẵn; chọn thêm Claude → lưu, lần kết nối sau không hỏi lại.
- `cliStatusLabel` cho Claude đã cài không chứa "sắp hỗ trợ".
- Màn kết nối `ready` có nút "Thêm/đổi CLI" mở được `CliSelection`.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo kết quả các test trên.
