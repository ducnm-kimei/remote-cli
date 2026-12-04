---
id: "002"
title: Khung app Flutter + quản lý server (danh sách, form, lưu Keychain)
phase: 1
depends: []
---
## Mục tiêu
Tạo project Flutter trong `app/` với kiến trúc theo PLAN.md (mục 6, 7) và tính năng đầu tiên: thêm / sửa / xoá / xem danh sách server SSH, lưu an toàn. Chưa kết nối SSH (task sau).

## Phạm vi (chỉ được tạo/sửa)
- `app/` (toàn bộ)
- Không sửa file nào ngoài `app/`.

## Yêu cầu chi tiết

### Project
- `flutter create --org dev.remotecli --project-name remote_cli --platforms ios,android app`
- iOS deployment target 17.0 (Podfile nếu có + project.pbxproj); Android minSdk 26.
- Dependency được phép: `flutter_riverpod`, `go_router`, `flutter_secure_storage`, `uuid`; dev: `flutter_lints`, `mocktail` (nếu cần). Không thêm gì khác.
- Bỏ code counter mẫu và test mẫu.
- Commit `pubspec.lock`.

### Cấu trúc
```
app/lib/
  main.dart                 # ProviderScope + MaterialApp.router, theme sáng/tối theo hệ thống, Material 3
  router.dart               # go_router: /  (danh sách server), /servers/new, /servers/:id/edit
  core/storage/secure_store.dart        # interface SecureStore {read, write, delete} + impl FlutterSecureStorage
  features/servers/
    server_profile.dart     # model + toJson/fromJson (viết tay, không codegen)
    server_repository.dart  # CRUD, Riverpod provider
    server_list_screen.dart
    server_form_screen.dart
```

### Model `ServerProfile`
`id` (uuid), `name`, `host`, `port` (mặc định 22), `username`, `authType` (`password` | `privateKey`), `hostKeyFingerprint` (nullable — dùng ở task SSH), `createdAt`.
- **Secret** (mật khẩu hoặc private key PEM + passphrase tuỳ chọn) KHÔNG nằm trong model; lưu riêng trong secure storage với key `server.<id>.secret` (JSON `{password?, privateKey?, passphrase?}`).
- Danh sách profile (không secret) lưu trong secure storage key `servers.v1` dạng JSON array.

### Repository
- `list()`, `get(id)`, `save(profile, secret?)` (secret null = giữ secret cũ khi sửa), `delete(id)` (xoá cả secret), `readSecret(id)`.
- Expose bằng Riverpod (`AsyncNotifier`) để UI tự cập nhật.

### UI (chuỗi tiếng Việt)
- **Danh sách server**: AppBar "Servers", nút ＋; empty state "Chưa có server nào — bấm ＋ để thêm"; mỗi dòng: tên, `user@host:port`; vuốt để xoá có xác nhận (dialog trong app, không dùng dialog hệ thống); chạm để sửa (tạm thời — task sau sẽ chuyển sang mở kết nối).
- **Form server**: tên, host, port, username, chọn kiểu xác thực (SegmentedButton), mật khẩu (ẩn/hiện) hoặc private key (ô nhiều dòng để dán PEM) + passphrase tuỳ chọn.
  - Validate: tên & host & username bắt buộc; port 1–65535; private key phải bắt đầu bằng `-----BEGIN` khi chọn privateKey; khi tạo mới bắt buộc có secret, khi sửa để trống = giữ cũ.
  - Nút Lưu → quay về danh sách.
- Layout dùng được trên iPhone và iPad (form giới hạn chiều rộng ~560pt, căn giữa).

### Test
- Unit: `ServerProfile` toJson/fromJson khứ hồi; repository với `FakeSecureStore` (in-memory): save/list/update giữ secret cũ/delete xoá secret.
- Widget: form hiện lỗi validate khi trống; port 70000 bị báo lỗi; lưu hợp lệ gọi repository.
- Widget: danh sách hiện empty state và hiện item sau khi thêm.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh (dart format, flutter analyze không cảnh báo, flutter test).
2. `cd app && flutter build ios --simulator --debug` thành công (ghi thời gian build vào báo cáo).
3. Không có secret thật trong code/test (dùng giá trị giả rõ ràng như `test-password`).

## Ngoài phạm vi
- SSH, tunnel, opencode API, thông báo, chạy nền.
- Không chạy app trên thiết bị thật.
