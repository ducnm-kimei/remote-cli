---
id: "025"
title: Sửa sheet Session mới — chọn model không phản hồi/không đóng được, ô tin nhắn bị bàn phím che
phase: 5
depends: ["023"]
---
## Bối cảnh (test máy thật 2026-12-05, iPhone 14 Pro, server opencode v2.4.4)
1. Sheet "Session mới" → "Chọn model": hiện danh sách dài (v2 có rất nhiều model, vd 13+ model `opencode/*-free` + provider riêng), **bấm không phản hồi và không đóng được**.
2. Sheet "Session mới" → ô "TIN NHẮN ĐẦU TIÊN": khi gõ, ô nhập **bị bàn phím che**, không thấy nội dung.

Nguyên nhân Claude đã xác định trong `app/lib/features/lanes/global_lanes_screen.dart`:
- `_pickerSheet` (~dòng 1532) là `Material` phủ toàn màn hình (nền đen 25%) chứa `Column(mainAxisSize.min)` với **mọi** lựa chọn, **không cuộn**, không giới hạn chiều cao, không nút Huỷ → danh sách dài tràn màn hình (overflow), barrier của `showCupertinoModalPopup` bị `Material` che nên chạm ngoài không đóng, không còn chỗ nào để thoát.
- `_NewSessionSheet.build` (~dòng 1140): `Container(height: MediaQuery.sizeOf(context).height * .94)` cố định, nội dung không phản ứng với `MediaQuery.viewInsetsOf(context).bottom` → bàn phím che ô nhập.

## Yêu cầu
1. **Picker (model/agent và mọi picker dùng `_pickerSheet`)**:
   - Chiều cao tối đa ~70% màn hình; danh sách trong `ListView` cuộn được (dựng lười với danh sách dài); tiêu đề + nút **"Huỷ"** cố định ở đầu.
   - Đóng được bằng: nút Huỷ, chạm vùng tối ngoài sheet, vuốt xuống. Không bọc toàn màn hình bằng widget nuốt chạm.
   - Chạm một dòng → chọn và đóng ngay; dòng đang chọn có dấu ✓.
   - Danh sách > 12 mục: có ô tìm kiếm ở đầu (lọc theo tên và id, không phân biệt hoa thường). Nhóm theo provider (tiêu đề nhóm = providerID).
   - Tên dài: tên và id xuống dòng/ellipsis gọn, không đẩy nhau (id dưới tên, chữ nhỏ xám) — hiện ảnh chụp cho thấy hai cột chen nhau.
2. **Sheet Session mới với bàn phím**: nội dung sheet cuộn được và có padding dưới = `viewInsets.bottom`; khi ô tin nhắn được focus, tự cuộn để ô nhập và nút "Tạo" (ở header) vẫn thấy được; chạm ngoài ô nhập/kéo danh sách thì ẩn bàn phím. Không để sheet bị đẩy ra ngoài màn hình.
3. Rà các sheet/picker tương tự trong app (`features/chat/model_picker.dart`, các `showCupertinoModalPopup` khác trong `features/**`) — nếu cùng lỗi (không cuộn, không đóng được, bị bàn phím che) thì sửa theo cùng cách, dùng chung một widget sheet (vd `app/lib/ui/widgets/picker_sheet.dart`).

## Phạm vi file
`app/lib/features/lanes/**`, `app/lib/features/chat/model_picker.dart`, `app/lib/features/**` (chỉ các sheet/picker cùng lỗi), `app/lib/ui/**`, test tương ứng.

## Kiểm thử
- Widget test: picker với 60 model trên màn 390×844 → không overflow; cuộn tới model cuối và chọn được; Huỷ / chạm barrier / vuốt đóng được và trả `null`; tìm kiếm lọc đúng.
- Widget test: sheet Session mới với `viewInsets.bottom = 336` → ô `first-session-message` nằm hoàn toàn trên bàn phím (kiểm tra rect) và nhập được; không overflow.
- Test cũ của Session mới/lanes vẫn xanh.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo kèm golden/ảnh: picker 60 model (đầu danh sách + có tìm kiếm), sheet Session mới khi bàn phím mở.
