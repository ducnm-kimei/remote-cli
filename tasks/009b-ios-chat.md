---
id: "009b"
title: Giao diện iOS (2/5) — màn chat, thẻ câu hỏi/xin quyền, chọn model, đăng nhập mã thiết bị
phase: 5
depends: ["009a"]
---
## Làm (theo `docs/design/ios-ui-spec.md` mục 2, dùng widget của 009a)
- **Chat** (`Chat.dc.html`): thanh tiêu đề 2 dòng + 3 nút có chữ (model ▾, Agent ▾, đồng hồ context của 011); bong bóng người dùng; trả lời agent không bong bóng; tool call một dòng tiếng Việt (Đọc/Sửa/Chạy/Tìm); ô nhập + nút gửi ↔ ⏹.
- **Thẻ câu hỏi / xin quyền** (`Chat.dc.html`, `Permission.dc.html`), giữ hành vi chạm-là-gửi; **bảng tên quyền thân thiện**; ẩn token/chi phí khi đang chạy và khi cost = 0.
- **Chọn model** (`Models.dc.html`) dạng sheet; **Đăng nhập mã thiết bị** (`Login.dc.html`).

## Phạm vi file
`lib/features/chat/**`, `lib/features/onboarding/**` (chỉ lớp trình bày), test tương ứng. Không sửa `lib/features/lanes/**` (009c).

## Test
Widget: phần tử chính sáng/tối; chạm thẻ gửi đúng giá trị; bảng tên quyền (id lạ hiện nguyên); ẩn token khi đang chạy/cost 0. Ảnh: `03-chat.png`, `04-permission.png`, `06-models.png`, `07-login.png` vào `.runs/009b/shots/`.

## Quy tắc chung
- Đọc trước: mục được chỉ định trong `docs/design/ios-ui-spec.md` + file thiết kế tương ứng trong `docs/design/ios/`. Không làm mục khác (đã chia cho task khác).
- **Không thêm dependency**. Không đổi API controller/logic dữ liệu ngoài phần được giao; mọi smoke tool trong `tool/` vẫn chạy.
- Task này được chia nhỏ để xong trong **một phiên (< 100 lượt model)**: làm gọn, theo `AGENTS.md` luật 4.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `flutter build ios --simulator --debug` thành công.
