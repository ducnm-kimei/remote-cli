---
id: "070"
title: Kéo-làm-mới hiện lại chỉ báo và gom Dọn dẹp / Sửa / Session mới vào nút ⋮
phase: 6
depends: ["067"]
---
## Mục tiêu
Phản hồi từ bản build mới nhất (đã có task 067):
1. Kéo xuống làm mới danh sách session không còn thấy phản hồi gì.
2. "Dọn dẹp", "Sửa" và "＋ Session mới" vẫn là các nút rời; cần gom vào một nút ⋮ (ba chấm dọc) ở góc phải trên.

## Bối cảnh
- `GlobalLanesScreen` bọc `GroupedPage` (`CustomScrollView` + `CupertinoSliverNavigationBar`) trong `RefreshIndicator` của Material. Sau 067 đã bỏ hàng "Đang quét…", nên chỉ còn vòng của `RefreshIndicator`; vòng này nhiều khả năng bị thanh tiêu đề lớn che hoặc không hiện. Cần xác minh nguyên nhân thật trước khi sửa (viết widget test tái hiện), không đoán.
- Hướng ưu tiên: dùng `CupertinoSliverRefreshControl` trong sliver của `GroupedPage` (chỉ báo kiểu iOS, nằm dưới thanh tiêu đề), thay `RefreshIndicator`. Nếu xác minh được cách khác gọn hơn thì dùng, miễn là chỉ MỘT chỉ báo hiển thị (giữ tinh thần 067).
- Hiện `trailing` của `GroupedPage` trong `GlobalLanesScreen` có "Sửa" và "＋ Session mới"; nút "Dọn dẹp" (`cleanup-sessions`) nằm trong danh sách, chỉ hiện khi đang sửa hoặc đã lọc một server. `LanesScreen` (AppBar) có icon Dọn dẹp, Sửa server, Ngắt kết nối, và một `PopupMenuButton` Model & provider.

## Phạm vi
- `app/lib/features/lanes/global_lanes_screen.dart`
- `app/lib/ui/widgets/grouped_page.dart` (thêm tham số cho refresh control nếu cần; không phá các màn khác đang dùng)
- `app/lib/features/lanes/lanes_screen.dart` (chỉ phần AppBar actions)
- Test liên quan trong `app/test/`
- `tasks/070-*.md`: ghi kết quả kiểm tra cuối

## Yêu cầu chi tiết
1. Kéo xuống ở màn Chat (`GlobalLanesScreen`) hiển thị đúng một chỉ báo loading nhìn thấy được trong lúc `scanAndRefresh()` chạy, rồi biến mất khi xong hoặc lỗi. Giữ nguyên hành vi 067: chọn một server thì quét đúng server đó, Tất cả thì quét các server ready; chống quét chồng; danh sách cũ giữ nguyên trong lúc quét. Danh sách rỗng hoặc ngắn vẫn kéo được.
2. `LanesScreen` cũng phải kéo-làm-mới thấy được phản hồi (kiểm tra, sửa nếu cùng lỗi).
3. Màn Chat: thanh trên cùng chỉ còn một nút ⋮ (icon `more_vert`/tương đương, vùng chạm ≥ 44pt) ở góc phải. Menu chứa: "＋ Session mới" (vô hiệu khi `canCreate` sai), "Sửa"/"Xong" (đổi nhãn theo `_editing`), "Dọn dẹp" (mở `openCleanup` như cũ, theo `selectedFilter`). Bỏ các nút rời tương ứng, kể cả hàng "Dọn dẹp" trong danh sách. Giữ hành vi cũ của từng mục (clear `_selected` khi đổi chế độ sửa…).
4. `LanesScreen` (AppBar): gom "Dọn dẹp", "Sửa server", "Ngắt kết nối" vào cùng menu ⋮ với các mục Model & provider hiện có (dùng một `PopupMenuButton`, có thể chia nhóm bằng divider). Bỏ các IconButton rời.
5. Giữ `ValueKey` có ích cho test (`new-session`, `edit-sessions`, `cleanup-sessions`) ở các mục menu; thêm key `sessions-overflow-menu` cho nút ⋮.
6. Không đổi logic bridge, controller, archive, giao thức.

## Tiêu chí nghiệm thu
- Widget test: kéo xuống với `scanAndRefresh` giữ bằng Completer → có đúng một chỉ báo nhìn thấy (finder cụ thể), danh sách cũ còn, mỗi server liên quan nhận một lượt quét; sau khi hoàn tất/lỗi chỉ báo biến mất và kéo lại được. Test cả danh sách rỗng.
- Widget test: màn Chat không còn nút rời Sửa/＋ Session mới/Dọn dẹp; mở ⋮ thấy ba mục; chọn từng mục gọi đúng hành vi (mở sheet tạo session, bật/tắt chế độ sửa, mở cleanup); "Session mới" bị vô hiệu khi không tạo được.
- Widget test: `LanesScreen` có một ⋮ chứa Dọn dẹp, Sửa server, Ngắt kết nối, Model & provider…; không overflow ở màn 390pt.
- Các test cũ liên quan 066/067 vẫn xanh (cập nhật chỗ kỳ vọng nút cũ).
- `flutter analyze` và `scripts/verify.sh` xanh; sau đó `flutter build ios --simulator --debug` một lần, ghi kết quả.

## Ghi chú thực thi
- Bắt đầu từ `main` đã có 067. Chỉ làm trong worktree 070, đúng phạm vi. Không commit/push/merge.
- Checkout điều phối có thay đổi của task khác; không động vào đó.

## Ngoài phạm vi
- Không đổi thiết kế khác của danh sách, không thêm dependency, không cài lên thiết bị thật.
