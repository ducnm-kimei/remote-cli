---
id: "195"
title: "iOS: đổi bundle ID và team sang KIMEI để phát hành TestFlight"
phase: 6
depends: []
---
## Bối cảnh
App iOS sẽ phát hành qua TestFlight dưới team `QD7698TVHB` với bundle ID `vn.kimei.remotecli.app` (đã đăng ký trên Apple Developer). Task này chỉ đổi cấu hình ký; **chưa** làm push notification.

## Phạm vi (chỉ sửa trong đây)
`app/ios/**`

Không sửa `app/lib/**`, `app/android/**`, `bridge/**`.

## Yêu cầu
1. `app/ios/Runner.xcodeproj/project.pbxproj`:
   - Runner: `PRODUCT_BUNDLE_IDENTIFIER = vn.kimei.remotecli.app` (mọi configuration).
   - RemoteCliWidgets: `vn.kimei.remotecli.app.RemoteCliWidgets`.
   - RunnerTests: `vn.kimei.remotecli.app.RunnerTests`.
   - `DEVELOPMENT_TEAM = QD7698TVHB`, `CODE_SIGN_STYLE = Automatic` cho cả ba target.
2. Phiên bản widget phải trùng app chính để App Store Connect nhận: `CFBundleShortVersionString` và `CFBundleVersion` của extension lấy theo `FLUTTER_BUILD_NAME` / `FLUTTER_BUILD_NUMBER` (tức theo `pubspec.yaml`), kể cả khi build bằng `--build-number`. Nếu target widget chưa thấy các biến này thì gắn xcconfig của Flutter cho nó hoặc dùng cách tương đương.
3. Rà `app/ios` xem còn chỗ nào phụ thuộc bundle ID cũ lúc chạy (Info.plist, Swift, background task identifier). Đổi chỗ nào bắt buộc phải khớp bundle ID. **Giữ nguyên** URL scheme `remotecli`, tên MethodChannel và identifier `com.pravera.flutter_foreground_task.refresh`.

## Tiêu chí nghiệm thu
1. `cd app && flutter build ios --simulator --debug` thành công.
2. Không còn `dev.remotecli.remoteCli` trong `project.pbxproj`.
3. Báo cáo ghi: các file đã sửa, và `CFBundleShortVersionString`/`CFBundleVersion` của cả app lẫn `.appex` đọc từ bản simulator vừa build (phải giống nhau).

## Ngoài phạm vi
Push APNs, entitlements `aps-environment`, đổi ID Android, đổi tên hiển thị hay icon. Không chạy lệnh archive/upload, không dùng `-allowProvisioningUpdates`.
