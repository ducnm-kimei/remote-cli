# Remote CLI

Khung Flutter quản lý server SSH trên iPhone, iPad và Android. Hiện có thêm,
sửa, xoá và xem danh sách server; thao tác chạm vào server mở form sửa.

## Chạy và kiểm tra

Yêu cầu Flutter 3.47.5 / Dart 3.13.4. iOS dùng Swift Package Manager,
deployment target 17.0; Android yêu cầu API 26 trở lên.

```sh
flutter pub get
flutter run
dart format --output=none --set-exit-if-changed lib test
flutter analyze --no-pub
flutter test --no-pub
flutter build ios --simulator --debug
```

Từ thư mục gốc repo, chạy `scripts/verify.sh` để kiểm tra toàn bộ task.
`pubspec.lock` được lưu trong repo để cố định các phiên bản dependency.

## Lưu trữ

- `SecureStore` bọc `flutter_secure_storage`: Keychain trên iOS và kho mã hoá
  dùng Android Keystore trên Android. Android tắt Auto Backup. Dữ liệu iOS
  không đồng bộ iCloud và chỉ dùng trên thiết bị đã lưu.
- `servers.v1` là JSON array các `ServerProfile`, không chứa secret.
- `server.<id>.secret` chứa JSON riêng với `password` hoặc
  `privateKey` và `passphrase` tuỳ chọn.
- Sửa với secret trống giữ nguyên secret cũ. Đổi kiểu xác thực cần secret mới.
  Muốn đổi cụm mật khẩu của private key thì dán lại key cùng cụm mật khẩu mới.
- Repository là `AsyncNotifier`, tuần tự hoá các lần ghi và khôi phục secret
  khi ghi danh sách thất bại. UI chỉ cập nhật sau khi lưu thành công.

Test dùng `FakeSecureStore` trong bộ nhớ và các giá trị giả như
`test-password`; private key trong fixture không phải key hợp lệ để kết nối.
