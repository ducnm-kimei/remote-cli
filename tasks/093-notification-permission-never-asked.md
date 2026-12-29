---
id: "093"
title: App không xin được quyền thông báo nên không bao giờ có thông báo
phase: 6
depends: []
---

## Mục tiêu

Người dùng (2026-12-08, iPhone, bản 1.0.0 (90)) không nhận thông báo. Cài đặt iOS của app có Location "Always" nhưng **không có mục Notifications**: iOS chưa từng nhận yêu cầu xin quyền.

## Hiện trạng

`app/lib/core/notify/notification_coordinator.dart` `_onServerReady` chỉ gọi `requestPermission()` khi `!notificationPermissionRequested`, và lưu cờ **trước** khi gọi. Cờ nằm trong secure storage (Keychain, còn nguyên khi gỡ/cài lại app). Không kiểm tra quyền thật, không có nút xin lại. Đây là giả thuyết mạnh, chưa đọc được cờ trên máy thật.

## Phạm vi

`app/lib/core/notify/**`, `app/lib/features/settings/**`, native iOS/Android chỉ khi cần đọc trạng thái quyền, test Dart và fake tương ứng. Không sửa `app/lib/features/handoff/**`, `chat/**`, bridge client/bridge (task 091, 092 đang chạy).

## Yêu cầu

1. Test đỏ trước: cờ đã bật nhưng OS chưa cấp quyền thì app vẫn xin.
2. Quyết định xin quyền theo trạng thái thật của OS, không theo cờ đã lưu. Xin tối đa một lần mỗi lần mở app, khi có server sẵn sàng và app ở foreground; nhiều server cùng sẵn sàng không gọi trùng. Lỗi hoặc lúc không foreground thì thử lại ở lần sau.
3. Xin quyền thông báo không bị hộp thoại định vị làm mất (tuần tự, không chạy chồng).
4. Cài đặt → "Thông báo": hiện trạng thái quyền thật; chưa cấp thì có nút "Bật thông báo" (gọi xin quyền; đã bị từ chối thì mở Cài đặt iOS). Cập nhật lại khi quay về app.
5. Không đổi chính sách loại thông báo/chống spam.

## Tiêu chí nghiệm thu

- Test các ca: chưa hỏi, cờ cũ + chưa có quyền, đã cấp, bị từ chối, request lỗi, nhiều server.
- `scripts/verify.sh` xanh; `flutter build ios --simulator --debug` thành công.
- Báo rõ chưa kiểm trên iPhone thật.
