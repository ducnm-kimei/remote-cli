---
id: "009a"
title: Giao diện iOS (1/5) — theme, widget dùng chung, thanh tab, màn Servers + Cài đặt
phase: 5
depends: ["011"]
---
## Mục tiêu
Nền móng giao diện iOS cho các task 009b–009e dùng lại.

## Làm (theo `docs/design/ios-ui-spec.md`)
- **Mục 1**: `lib/ui/theme/` (token màu sáng/tối, cỡ chữ) + widget dùng chung `GroupedSection`, `GroupedRow`, `StatusDot`, `Pill`, `PrimaryButton`, `SecondaryButton` (`lib/ui/widgets/`). Đặt tên/API ổn định — task sau sẽ dùng.
- **Mục 1b**: `CupertinoTabScaffold`/`StatefulShellRoute` 3 tab Connect · Chat · Usage. Tab Chat tạm thời hiển thị màn lane hiện có của server đang chọn (009c sẽ làm lại); tab Usage là màn giữ chỗ "Đang làm" (009d). Badge tab Chat = số session đang chờ bạn. Deep link thông báo → tab Chat → mở session. Chat mở đè, ẩn thanh tab.
- **Mục 2**: chỉ màn **Servers** (`Main.dc.html`) và **Cài đặt** (`Settings.dc.html`), và câu chữ thông báo (`Notification.dc.html`).

## Phạm vi file
`lib/ui/**` (mới), `lib/router.dart`, `lib/main.dart`/app shell, `lib/features/servers/server_list_screen.dart`, `lib/features/settings/settings_screen.dart`, chuỗi hiển thị trong `lib/core/notify/` (không đổi cơ chế), test tương ứng.

## Test
Widget: theme sáng/tối; chuyển tab giữ trạng thái; badge; deep link sang tab Chat; màn Servers/Cài đặt có các phần tử chính. Ảnh chụp Simulator iPhone 16 Pro: `01-connect.png`, `08-settings.png` vào `.runs/009a/shots/` (không commit).

## Quy tắc chung
- Đọc trước: mục được chỉ định trong `docs/design/ios-ui-spec.md` + file thiết kế tương ứng trong `docs/design/ios/`. Không làm mục khác (đã chia cho task khác).
- **Không thêm dependency**. Không đổi API controller/logic dữ liệu ngoài phần được giao; mọi smoke tool trong `tool/` vẫn chạy.
- Task này được chia nhỏ để xong trong **một phiên (< 100 lượt model)**: làm gọn, theo `AGENTS.md` luật 4.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `flutter build ios --simulator --debug` thành công.
