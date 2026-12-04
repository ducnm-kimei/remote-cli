---
id: "014"
title: Thay icon app bằng logo mới (dấu nhắc >_ + sóng kết nối)
phase: 5
depends: []
---
## Bối cảnh
Người dùng chọn logo mẫu C (2026-12-04). File gốc đã có trong repo:
- `docs/design/logo/app-icon.svg` — bản vector gốc.
- `docs/design/logo/app-icon-1024.png` — 1024×1024, không alpha, đã sẵn sàng cho App Store/iOS.

## Yêu cầu
1. **iOS**: tạo lại toàn bộ ảnh trong `app/ios/Runner/Assets.xcassets/AppIcon.appiconset/` từ `app-icon-1024.png`, đúng tên file và kích thước mà `Contents.json` hiện tại khai báo (giữ nguyên `Contents.json` trừ khi cần sửa cho khớp). Ảnh **không có kênh alpha** (iOS từ chối icon có alpha). Dùng `sips` (có sẵn trên macOS) hoặc `magick`; không thêm dependency Dart (không dùng `flutter_launcher_icons`).
2. **Android** (nếu thư mục `app/android` tồn tại): tạo lại `mipmap-*/ic_launcher.png` cùng kích thước hiện có.
3. **Launch screen iOS**: nếu `LaunchImage` đang là ảnh mặc định của Flutter, thay bằng logo (bỏ nền gradient là chấp nhận được; nền launch screen dùng `#0B1B3A`).
4. Ghi script tái tạo vào `app/tool/gen_icons.sh` (bash, `set -euo pipefail`, qua shellcheck) để lần sau đổi logo chỉ cần chạy lại.

## Phạm vi file
`app/ios/Runner/Assets.xcassets/**`, `app/ios/Runner/Base.lproj/LaunchScreen.storyboard` (chỉ màu nền nếu cần), `app/android/app/src/main/res/mipmap-*/**`, `app/tool/gen_icons.sh`. **Không** sửa `Info.plist` hay code Dart (task 013 đang sửa song song).

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `flutter build ios --simulator --debug` thành công.
3. Mọi PNG trong AppIcon.appiconset đúng kích thước khai báo và không có alpha (in bảng kiểm bằng `sips -g pixelWidth -g hasAlpha`).
