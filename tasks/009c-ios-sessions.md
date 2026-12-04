---
id: "009c"
title: Giao diện iOS (3/5) — tab Chat quản lý session trên từng máy
phase: 5
depends: ["009a"]
---
## Làm (theo `docs/design/ios-ui-spec.md` mục 1c + phần "Tab Chat" của mục 2)
- Gộp session mọi server đang kết nối, nhóm theo máy, lọc segmented, tìm kiếm, "cần bạn" lên đầu (`Lanes.dc.html`).
- Thao tác: đổi tên, ghim, tóm tắt & tiếp tục (gọi cơ chế 011), lưu trữ (xác minh `time.archived` trên opencode 1.19.6, không có thì ẩn phía app), xoá, chọn nhiều (`SessionActions.dc.html`).
- Session mới: sheet chọn máy/project/model/agent/tin đầu (`NewSession.dc.html`).
- Thay màn giữ chỗ của tab Chat (009a) bằng màn này. Chạm server ở tab Connect → tab Chat lọc sẵn máy đó.

## Phạm vi file
`lib/features/lanes/**` (hoặc `lib/features/sessions/**` mới), client opencode (thêm `PATCH`/`DELETE /session` nếu chưa có), chỗ nối tab trong `lib/router.dart`, test tương ứng. Không sửa `lib/features/chat/**` (009b).

## Test
Widget với fake client: nhóm/lọc/tìm; đổi tên/lưu trữ/xoá/chọn nhiều gọi đúng API; session mới tạo rồi mở chat. Ảnh: `02-chat-tab.png`, `11-session-actions.png`, `12-new-session.png` vào `.runs/009c/shots/`.

## Quy tắc chung
- Đọc trước: mục được chỉ định trong `docs/design/ios-ui-spec.md` + file thiết kế tương ứng trong `docs/design/ios/`. Không làm mục khác (đã chia cho task khác).
- **Không thêm dependency**. Không đổi API controller/logic dữ liệu ngoài phần được giao; mọi smoke tool trong `tool/` vẫn chạy.
- Task này được chia nhỏ để xong trong **một phiên (< 100 lượt model)**: làm gọn, theo `AGENTS.md` luật 4.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `flutter build ios --simulator --debug` thành công.
