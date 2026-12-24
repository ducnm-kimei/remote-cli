---
id: "150"
title: Thông báo tác vụ nền không hiện thành tin của người dùng và không làm lượt chat bị coi là đã xong
phase: 5
depends: ["147", "148"]
---
## Mục tiêu
Resume một phiên Claude có tác vụ nền bị dừng dở thì tin người dùng vừa gửi vẫn được trả lời trên app, công cụ vẫn xin quyền được, và khối `<task-notification>` không hiện như tin của người dùng.

## Đã thấy (10/12/2026, `main` a68eeee)
- Bridge tắt tiến trình CLI khi phiên rảnh, lệnh nền của phiên chết theo. Lần gửi tin sau, CLI chèn một bản ghi `type: "user"`, `origin.kind: "task-notification"` ngay trước tin thật (transcript cách nhau 28 ms, chung một API request).
- App hiện bản ghi đó thành bong bóng của người dùng, rồi im, dù transcript có câu trả lời của Claude.
- Trong lượt đó, mọi yêu cầu quyền bị từ chối "Session không còn hoạt động." (`approve`: runtime không có hoặc không `busy`).

**Chưa kiểm chứng (suy luận):** CLI phát thêm một `result` trên stream-json cho phần thông báo, `consume` gọi `finish()` nên runtime thành `idle` khi lượt thật chưa chạy. Phải ghi lại stream-json thật (resume một phiên có lệnh nền đã bị kill) để xác nhận hoặc bác bỏ trước khi sửa, và nêu kết quả trong báo cáo.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`.

## Yêu cầu chi tiết
1. Bản ghi thông báo tác vụ (`origin.kind == "task-notification"`) không thành tin của người dùng: lịch sử, sự kiện realtime, tên phiên, mốc tin người dùng cuối. Tin người dùng tự gõ có chứa chuỗi `<task-notification>` vẫn giữ nguyên.
2. Lượt do bridge gửi chỉ kết thúc khi `result` của chính nó về. Runtime còn `busy` thì quyền và nội dung trả lời đi như bình thường.
3. Lỗi thật của CLI và tiến trình thoát giữa chừng vẫn kết thúc lượt như hiện nay; không để phiên kẹt `busy`.
4. Không log nội dung thông báo hay hội thoại.

## Tiêu chí nghiệm thu (kiểm tra được)
Mỗi test mới phải đỏ trên code trước khi sửa và xanh sau khi sửa:
- CLI giả phát đúng chuỗi stream-json đã ghi được: sau phần thông báo, runtime vẫn `busy`, yêu cầu quyền được tạo, câu trả lời được phát ra, lượt kết thúc đúng một lần.
- Transcript có bản ghi thông báo → danh sách tin không chứa nó; tin người dùng thật ngay sau vẫn có.
- Các test hiện có của bridge vẫn đạt.

## Ngoài phạm vi
Giữ tiến trình CLI sống khi còn lệnh nền (luật dọn phiên rảnh), app, refactor.
