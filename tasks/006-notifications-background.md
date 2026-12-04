---
id: "006"
title: Thông báo + giữ kết nối khi chạy nền + trả lời ngay trên thông báo
phase: 4
depends: ["005"]
---
## Mục tiêu
Khi app ở nền hoặc màn hình khoá, người dùng vẫn nhận thông báo từ mọi lane của mọi server đang kết nối: **lane mới mở, agent xong, agent xin quyền, agent hỏi, lỗi**. Bấm thông báo → mở đúng lane. Quyền/câu hỏi đơn giản trả lời được **ngay trên thông báo** (chạm là gửi, không cần mở app). (PLAN.md mục 4.5.)

## Phạm vi
- `app/` (toàn bộ, gồm `ios/Runner/Info.plist`, `ios/Runner.xcodeproj` capabilities, `android/app/src/main/AndroidManifest.xml`).
- Dependency được phép thêm: `flutter_local_notifications`, `geolocator`, `flutter_foreground_task` (Android). Không thêm gì khác.
- Máy này **không có Android SDK** → phần Android chỉ cần cấu hình + code đúng, không bắt buộc build được; ghi rõ trong báo cáo.

## Yêu cầu chi tiết

### 1. Quyết định thông báo — logic thuần `NotificationPolicy` (unit test kỹ)
Đầu vào: sự kiện SSE + trạng thái lane trước/sau (dùng lại reducer của task 004/005) + ngữ cảnh (app foreground? lane đang mở?). Đầu ra: `NotificationIntent?` gồm `kind, serverId, sessionId, title, body, actions`.

| Sự kiện | Điều kiện | Nội dung |
|---|---|---|
| `session.created` | không phải session con (`parentID` null) | 🆕 `<project>` · "Lane mới: <tiêu đề>" |
| lane chuyển busy → idle | — | ✅ `<tiêu đề lane>` · đoạn đầu (≤ 140 ký tự) text cuối của assistant (lấy qua API messages nếu cần) |
| `permission.asked` | — | ⚠️ "Xin quyền: <mô tả thân thiện>" (vd. `bash` → "Chạy lệnh", `edit` → "Sửa file", `external_directory` → "Truy cập thư mục ngoài project"; kèm lệnh/đường dẫn) |
| `question.asked` | — | ❓ `<header>` · `<question>` |
| `session.error` | — | ❌ `<tiêu đề lane>` · thông điệp lỗi |

- Chống spam: tối đa 1 thông báo kiểu `idle`/`created` mỗi lane mỗi 10s; `permission`/`question`/`error` luôn báo. Thông báo của cùng lane dùng cùng `threadIdentifier` (iOS) / group (Android).
- **App ở foreground**: không bắn thông báo hệ thống; hiện banner trong app (tự ẩn 4s, chạm để mở lane) — trừ khi người dùng đang mở đúng lane đó thì không hiện gì.
- Cài đặt (màn hình **Cài đặt** mới, nút ⚙︎ ở danh sách server): bật/tắt từng loại thông báo; công tắc "Giữ kết nối khi chạy nền". Lưu bằng secure store hiện có (key `settings.v1`).

### 2. Nút trả lời trên thông báo (chạm là gửi)
- Permission: 3 action `Từ chối` / `Lần này` / `Luôn cho phép` → `POST /permission/{id}/reply` với `reject|once|always`.
- Question: nếu request có **đúng 1 câu**, `multiple` false và ≤ 3 options → mỗi option là một action (title = label), chạm → `POST /question/{id}/reply` `{answers: [[label]]}`. Trường hợp khác → không có action, chạm thông báo để mở lane.
- iOS: action **không** dùng option foreground (không mở app). Xử lý:
  - `onDidReceiveBackgroundNotificationResponse` (isolate nền) gửi phản hồi sang isolate chính qua `IsolateNameServer` (port đặt tên `rc.notification.actions`); isolate chính (đang sống nhờ chạy nền) gọi API bằng kết nối hiện có.
  - Không có port (app đã bị huỷ) → lưu hành động vào hàng đợi (secure store key `pending_actions.v1`), thực hiện khi app mở lại và kết nối xong; nếu request đã hết hạn (404) thì bỏ qua và báo nhẹ trong app.
- Thành công → thông báo đó tự gỡ; thất bại → thông báo mới "Không gửi được — mở app để trả lời".

### 3. Mở đúng lane
- Payload thông báo: JSON `{serverId, sessionId}`. Chạm (kể cả khi app được khởi động từ thông báo — `getNotificationAppLaunchDetails`) → đảm bảo kết nối server (dùng `ConnectionManager`) → `go('/servers/<id>/lanes/<sessionId>')`.

### 4. Giữ kết nối khi chạy nền — `BackgroundKeeper`
- iOS: `geolocator` với `AppleSettings(accuracy: LocationAccuracy.reduced (hoặc thấp nhất khả dụng), distanceFilter lớn, pauseLocationUpdatesAutomatically: false, allowBackgroundLocationUpdates: true, showBackgroundLocationIndicator: true, activityType: ActivityType.other)`. Bật khi: công tắc bật **và** có ít nhất một kết nối ready; tắt khi không còn kết nối.
  - Info.plist: `UIBackgroundModes` = `location`, `remote-notification` không cần; `NSLocationWhenInUseUsageDescription`, `NSLocationAlwaysAndWhenInUseUsageDescription` (tiếng Việt, giải thích: "Dùng để giữ kết nối tới server khi app chạy nền, không lưu hay gửi vị trí của bạn").
  - Luồng xin quyền: When In Use → Always; nếu bị từ chối hiện hướng dẫn mở Cài đặt.
  - **Không lưu, không gửi, không hiển thị vị trí** — stream vị trí chỉ để giữ app sống; bỏ qua giá trị.
- Android: `flutter_foreground_task` thông báo cố định "Đang giữ kết nối tới N server"; khai báo quyền `POST_NOTIFICATIONS`, `FOREGROUND_SERVICE`, `FOREGROUND_SERVICE_DATA_SYNC`, service type `dataSync`.
- Xin quyền thông báo lần đầu khi người dùng kết nối server đầu tiên (không xin lúc mở app).
- SSH keepalive (đã có 15s) giữ nguyên.

### 5. Test
- Unit: `NotificationPolicy` (từng dòng bảng trên, foreground/lane đang mở, chống spam), mô tả quyền thân thiện, chọn action cho question, encode/decode payload, hàng đợi hành động chờ.
- Widget: màn hình Cài đặt; banner trong app.
- **Smoke thật** `tool/notify_smoke.dart` (không cần UI/notification plugin): SSH → tunnel → SSE; tạo session `smoke-notify-<ts>` → gửi prompt `Chỉ trả lời: ok` → in ra các `NotificationIntent` mà policy sinh ra (phải có `created` và `idle`) → xoá session.

## Môi trường test
Như các task trước (`RC_SSH_*`, key `~/.ssh/remote_cli_test_ed25519`, opencode 4096 — không dừng; chỉ xoá session do smoke tạo). **Không** trả lời hay xoá các session khác đang có trên server (có 2 lane demo đang chờ trả lời — để nguyên).

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `notify_smoke.dart` in được intent `created` và `idle` (ghi output vào báo cáo).
3. `flutter build ios --simulator --debug` thành công.
4. Báo cáo liệt kê các bước test tay trên iPhone thật (người dùng sẽ làm): cấp quyền, khoá máy, nhận từng loại thông báo, bấm action.

## Ngoài phạm vi
- Push APNs/FCM. Reconnect nâng cao khi đổi mạng (task 007). Tự cài opencode (task 008).
