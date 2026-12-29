---
id: "196"
title: "Không báo \"lane mới\" cho session cũ vừa được nạp khi kết nối"
phase: 6
depends: []
---
## Bối cảnh
Người dùng kết nối server xong thì nhận hơn 100 thông báo, gồm cả session đã đóng từ lâu.

Nguyên nhân (đọc code, chưa tái hiện trên máy): khi danh sách lane được nạp thêm (bridge sẵn sàng sau opencode; bridge vừa khởi động nên phát `session.created` cho mọi session nó quét thấy), session cũ chưa có trong state bị coi là lane mới:
- `app/lib/features/lanes/reconnect_snapshot_diff.dart` phát `session.created` cho mọi lane không có ở state trước;
- sự kiện `session.created` từ bridge (`lanes_controller.dart`) cũng đi qua `NotificationPolicy`.

`NotificationPolicy.evaluate` (`app/lib/core/notify/notification_policy.dart`) hiện không xét tuổi session.

## Phạm vi (chỉ sửa trong đây)
`app/lib/**`, `app/test/**`. Không sửa `bridge/**`, `app/ios/**`, `app/android/**`.

## Yêu cầu
1. Chỉ tạo thông báo `NotificationKind.created` khi `lane.createdAt` khác null **và** cách `context.now` không quá 5 phút (createdAt hơi ở tương lai do lệch giờ, trong 5 phút, vẫn tính). `createdAt` null (không tin cậy) thì không báo.
2. Kiểm tra `createdAt` đi đúng từ cả hai nguồn tới `Lane` cho session thật sự mới: opencode (`time.created`) và bridge (`BridgeSessionClient.normalizeSession`, `createdAtTrusted`). Nếu bị rơi ở đường nào thì sửa.
3. Rà các loại thông báo khác xem việc nạp session cũ (snapshot diff, sự kiện bridge sau khi bridge khởi động lại) còn sinh thông báo hàng loạt không (`idle`, `error`, `stale`). Chỉ sửa nếu chứng minh được bằng test; nếu không thì ghi vào báo cáo.
4. Không đổi việc lane hiện trong danh sách, và không đổi thông báo quyền/câu hỏi đang chờ.

## Tiêu chí nghiệm thu
1. Có test: state đã có snapshot, nạp thêm 100 session tạo từ nhiều ngày trước (cả qua snapshot diff lẫn sự kiện `session.created`), app ở nền: **0** thông báo.
2. Có test: session vừa tạo (createdAt trong 5 phút) vẫn có đúng một thông báo "Lane mới".
3. Có test: `createdAt` null thì không báo.
4. `cd app && flutter analyze` sạch và `flutter test` đạt.
5. Chỉ chạy `dart format` trên file bạn sửa; không format lại cả repo (repo có sẵn nhiều file lệch format, `scripts/verify.sh` đỏ vì vậy).
