---
id: "009e"
title: Giao diện iOS (5/5) — agent tự báo tiến độ từng bước (trong chat, danh sách, thông báo)
phase: 5
depends: ["009b", "009c"]
---
## Làm
Toàn bộ **mục 1e** của `docs/design/ios-ui-spec.md`: `todo.updated` + `GET /session/{id}/todo`, lời dặn `system` cho agent (công tắc Cài đặt), thẻ tiến độ + checklist + dòng hệ thống trong chat, `3/7 · <bước>` trong danh sách session, thông báo `progress` cập nhật tại chỗ, không âm thanh, gộp 5s, thay bằng ✅ khi xong.

## Lưu ý
- Danh sách session (009c) đã hiển thị trường `activity` của lane (preview dùng dữ liệu giả `3/7 · Viết test`) — điền trường này từ `todo.updated` thật.
- Chụp ảnh trên **iOS Simulator** theo cách 009b/009c (preview dữ liệu giả); **không** viết test ghi file hay đường dẫn tuyệt đối.

## Phạm vi file
`lib/core/opencode/**` (model todo, sự kiện), `lib/features/progress/**` (mới, logic thuần), chỗ hiển thị trong chat và danh sách session, `lib/core/notify/**` (kiểu `progress`), Cài đặt, test tương ứng, `tool/progress_smoke.dart`.

## Test
Như mục 1e (unit, widget, smoke thật). Ảnh `13-progress.png` vào `.runs/009e/shots/`.

## Quy tắc chung
- Đọc trước: mục được chỉ định trong `docs/design/ios-ui-spec.md` + file thiết kế tương ứng trong `docs/design/ios/`. Không làm mục khác (đã chia cho task khác).
- **Không thêm dependency**. Không đổi API controller/logic dữ liệu ngoài phần được giao; mọi smoke tool trong `tool/` vẫn chạy.
- Task này được chia nhỏ để xong trong **một phiên (< 100 lượt model)**: làm gọn, theo `AGENTS.md` luật 4.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `flutter build ios --simulator --debug` thành công.
3. `tool/progress_smoke.dart` OK (in chuỗi `todo.updated` thật).
