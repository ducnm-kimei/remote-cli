---
id: "141"
title: App hiển thị cây phiên (leader → task → phase)
phase: 5
depends: ["140"]
---
## Mục tiêu
Danh sách phiên lồng nhau theo `treeParentId`, thay dòng "con của …":

```
⌄ Leader S10
  └ ⌄ Task S10-01
      └ Phase
```

## Hiện trạng
- `global_lanes_screen.dart` chia phiên thành ghim / đang hoạt động theo dự án / đã xong / lưu trữ, mỗi mục là danh sách phẳng; con chỉ có dòng "con của <tên>".
- `lane_reducer.dart` giữ cha cũ khi bản cập nhật không có trường cha.
- Id cha có nhiều dạng (`<id>`, `<backend>:<id>`); dùng `laneRelationId` để so.

## Phạm vi (file/thư mục được phép sửa)
`app/lib/features/lanes/*`, `app/lib/core/bridge/*`, `app/lib/core/agents/*`, test tương ứng.

## Yêu cầu chi tiết
1. Đọc `treeParentId` (giá trị `null` phải xóa cha cũ). Server không có capability `sessionTree` thì dùng `parentSessionId` như hiện nay.
2. Phần dựng cây là hàm thuần, tách file riêng: nhận danh sách phiên, trả cây; chịu được cha vắng mặt, vòng lặp, id nhiều dạng.
3. Con nằm ngay dưới cha, thụt lề, đường nối `└`; đủ 3 cấp, cấp sâu hơn giữ nguyên mức thụt.
4. Phiên có con có chevron thu gọn/mở; mặc định mở; nhớ trạng thái đã thu gọn.
5. Cả cây nằm trong một mục và một nhóm dự án theo gốc: còn bất kỳ phiên nào đang hoạt động thì cây ở mục hoạt động; ghim gốc thì cả cây lên mục ghim.
6. Đang thu gọn: cha hiện số con và nổi bật nếu có con chờ người dùng hoặc bị lỗi.
7. Phiên đã xong trong cây gom thành một dòng "đã xong (N)" dưới cha, bấm để mở. Phiên đã lưu trữ không hiện trong cây.
8. Cha không có trong danh sách (lưu trữ, bị lọc, chưa tải) thì con hiện ở gốc kèm "con của …"; không được biến mất. Đang tìm kiếm thì hiện cả tổ tiên của phiên khớp.
9. Phiên phase không lưu transcript: hiện "Đang chạy (workflow)", mở ra thì báo "Phiên này không lưu nội dung" thay vì màn trống hoặc lỗi; khi nó biến mất trong lúc đang xem thì quay về danh sách, không báo lỗi.
10. Đóng một phiên con không ảnh hưởng cha và anh em (đóng cha: xem yêu cầu 12).
11. iPhone và iPad cùng hành vi.

12. Đóng/lưu trữ cha là đóng cả cây con. Một hộp xác nhận nêu số phiên sẽ đóng và số đang chạy/chờ bạn; không có con thì giữ như hiện nay. Báo rõ phiên nào đóng không được. Dọn dẹp tự động/hàng loạt không đóng cha khi còn con đang có việc. Việc đóng cả cây do bridge làm (task 140), app chỉ gọi một lần và làm mới danh sách.

## Tiêu chí nghiệm thu (kiểm tra được)
Unit test hàm dựng cây; widget test cây 3 cấp, thu gọn/mở, con cần chú ý khi thu gọn, cha vắng mặt, xóa cha khi `null`, server cũ; golden cho cây 3 cấp.

## Ngoài phạm vi
Kéo thả đổi cha, sửa quan hệ bằng tay.
