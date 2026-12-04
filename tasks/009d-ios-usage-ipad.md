---
id: "009d"
title: Giao diện iOS (4/5) — tab Usage và bố cục iPad
phase: 5
depends: ["009b", "009c"]
---
## Làm (theo `docs/design/ios-ui-spec.md` mục 1d và mục 3)
- **Usage** (`Usage.dc.html`): tổng hợp từ `GET /session` từng server theo Hôm nay/7/30 ngày; thẻ tổng; biểu đồ cột tự vẽ; theo máy / theo model; "Nhập giá" cho model cost 0 không miễn phí.
- **iPad** (`iPad.dc.html`): ≥ 768px → 2 cột, tab thành segmented ở đầu cột trái, chọn session đổi chat bên phải không push route.

- **Sửa nhỏ từ review 009c**: app không có font `cupertino_icons` nên icon kính lúp mặc định của `CupertinoSearchTextField` (tab Chat, và mọi chỗ khác dùng widget này) hiện "?". Đặt `prefixIcon` bằng icon Material (`Icons.search`) — không thêm dependency. Rà `lib/` không còn `CupertinoIcons` nào.

## Lưu ý chụp ảnh
Chụp trên **iOS Simulator** theo cách 009b/009c (preview dữ liệu giả trong `test/features/**/ios_*_preview.dart`); **không** viết test ghi file hay đường dẫn tuyệt đối.

## Phạm vi file
`lib/features/usage/**` (mới), app shell/router cho iPad, test tương ứng. Logic tổng hợp Usage là hàm thuần có unit test.

## Test
Unit tổng hợp theo khoảng/máy/model + giá tự nhập. Widget iPad (`tester.view.physicalSize`): chọn lane đổi chat không push. Ảnh: `10-usage.png` (iPhone), `09-ipad.png` (iPad Pro 11") vào `.runs/009d/shots/`.

## Quy tắc chung
- Đọc trước: mục được chỉ định trong `docs/design/ios-ui-spec.md` + file thiết kế tương ứng trong `docs/design/ios/`. Không làm mục khác (đã chia cho task khác).
- **Không thêm dependency**. Không đổi API controller/logic dữ liệu ngoài phần được giao; mọi smoke tool trong `tool/` vẫn chạy.
- Task này được chia nhỏ để xong trong **một phiên (< 100 lượt model)**: làm gọn, theo `AGENTS.md` luật 4.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `flutter build ios --simulator --debug` thành công.
