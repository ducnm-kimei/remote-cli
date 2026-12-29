---
id: "100"
title: Thông báo "chưa được cấp quyền" chỉ hiện một lần, không lặp mỗi lần mở app
phase: 6
depends: []
---

## Mục tiêu

Người dùng đã từ chối quyền thông báo thì hiện mỗi lần mở app, khi server sẵn sàng, đều thấy lại lời nhắc. Chỉ nhắc khi lần đó app thực sự vừa hỏi quyền và bị từ chối.

## Phạm vi

`app/lib/core/notify`, `app/lib/features/settings`, test tương ứng trong `app/test`.

## Điểm bắt đầu

- `app/lib/core/notify/notification_permission.dart` khoảng dòng 82: `requestAutomatically`.
- `app/lib/core/notify/notification_coordinator.dart` khoảng dòng 200–260: nơi gọi và hiện lời nhắc.
- `app/lib/features/settings/app_settings.dart`, `settings_controller.dart` dòng 90: cờ `notificationPermissionRequested`.
- Test: `app/test/core/notify/notification_coordinator_test.dart` (file dài, grep trước).

## Tiêu chí nghiệm thu

- Quyền đã bị từ chối từ trước: mở lại app không hiện lời nhắc.
- Lần hỏi đầu tiên bị từ chối: vẫn nhắc một lần.
- Trạng thái quyền thật của hệ điều hành và màn cài đặt (093) không đổi; có test cho hai trường hợp trên; `scripts/verify.sh` xanh.

## Ngoài phạm vi

Chính sách thông báo khác.
