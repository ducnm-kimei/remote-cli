---
id: "193"
title: "Sửa 8 test màn Cài đặt đỏ do tràn dòng ở grouped_row"
phase: 0
depends: []
---
## Mục tiêu
8 test trong `app/test/features/settings` đang đỏ sẵn (trước task 191/192) vì một dòng trong `grouped_row.dart` tràn ở bề rộng 390. Đây là lỗi giao diện thật trên điện thoại hẹp.

- `notification_permission_settings_test.dart`: 5 test.
- `settings_screen_test.dart`: 3 test.

## Phạm vi
- `app/lib/ui/**` (grouped_row.dart), `app/lib/features/settings/**`, `app/test/features/settings/**`, `app/test/ui/**`

## Yêu cầu
1. Xác nhận nguyên nhân gốc, sửa ở code app để dòng co/xuống dòng đúng; không né bằng cách nới viewport test.
2. Không làm xấu các màn khác dùng cùng widget; golden đổi thì nêu rõ khác gì.
3. Test mới của task 192 đang dùng viewport 600 để tránh lỗi này: đưa về 390.

## Tiêu chí nghiệm thu
- Toàn bộ `flutter test test/features/settings` xanh ở viewport mặc định.
- Có test bề rộng 320 và cỡ chữ lớn không tràn.
- `flutter analyze` sạch.

## Ngoài phạm vi
- Test chat (task 190).
