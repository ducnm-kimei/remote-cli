---
id: "189"
title: App — tin đã giao cũ không hiện lại thành bong bóng, lý do chờ đúng loại
phase: 6
depends: []
---

## Bối cảnh
Nhánh gốc là `integrate/170-on-175-182` (đã có task 174), worktree đã tạo sẵn. Chỉ sửa app Flutter; **không** sửa `bridge/`.

Người dùng báo trên iPhone: màn chat hiện 4 bong bóng "Đã giao" là các tin cũ, cùng 1 tin thật sự đang chờ. Tin chờ ghi "Đang chờ bạn phê duyệt quyền." dù không có yêu cầu quyền nào; phiên chỉ đang chờ người dùng trả lời.

## Lỗi 1: tin đã giao cũ hiện lại theo chu kỳ
Bridge giữ lại một số dòng `delivered`/`failed` làm lịch sử và trả về trong mọi lần `GET queue`. Trong `TerminalQueueController._runRefresh` (`app/lib/features/chat/terminal_queue_controller.dart`), mọi item `delivered` chưa có trong `deliveredAt` được đóng dấu `now`. Sau `deliveredBubbleLinger * 4` dấu bị xoá, lần refresh sau đóng dấu lại, nên bong bóng cũ hiện lại mãi; mở lại app cũng vậy.

Yêu cầu:
- Chỉ vẽ bong bóng "Đã giao" cho item mà controller này đã thấy ở trạng thái chưa giao (đang có trong `state.items`, kể cả item đang post hoặc khôi phục từ store) rồi chuyển sang `delivered`.
- Item `delivered` mà controller chưa từng giữ (lịch sử, mở màn hình lần đầu) không bao giờ được vẽ.
- Item đã hết hạn hoặc đã được thay bằng tin thật không bao giờ hiện lại ở các lần refresh sau.
- Bong bóng "Đã giao" phải biến mất sau `deliveredBubbleLinger` kể cả khi không còn item pending (không phụ thuộc việc polling có còn chạy hay không).

## Lỗi 2: mọi trạng thái chờ đều bị ghi là chờ quyền
`terminalQueueReason` trả "Đang chờ bạn phê duyệt quyền." khi `state.requests` không rỗng (kể cả `QuestionRequest`) hoặc `sessionState == waiting`.

Yêu cầu, theo thứ tự ưu tiên:
- Có `PermissionRequest` đang chờ: "Đang chờ bạn phê duyệt quyền."
- Không có quyền nhưng có `QuestionRequest`: "Đang chờ bạn trả lời câu hỏi."
- Không có request nào, `sessionState == waiting`: "Agent đang chờ bạn phản hồi."
- Các lý do do bridge gửi (`item.reason`) giữ nguyên.

## Lỗi 3: bong bóng "Chưa rõ" dù tin đã tới
Người dùng thấy "Chưa rõ · Không xác nhận được tin đã giao" trong khi bridge ghi `delivered` và transcript có tin đó sau 1 giây. Chưa xác định được app vào `unknown` bằng đường nào (POST lỗi phía client, khôi phục item `sending` từ store, hoặc đường khác); hãy tìm và ghi vào báo cáo.

Yêu cầu:
- Item `unknown` mà server trả cùng id ở trạng thái khác thì theo server.
- Item `unknown` mà tin user thật (cùng text, `createdAt` có giá trị và không sớm hơn item quá 10 giây) đã có trong transcript thì bỏ bong bóng và xoá khỏi store.
- Khi còn item `unknown`, app vẫn hỏi lại hàng đợi/transcript để tự đối soát. Không tự gửi lại.
- Test cho cả hai đường đối soát, và test tin trùng text nhưng cũ hơn thì không được xoá item `unknown`.

## Tiêu chí nghiệm thu
- Test controller tái hiện lỗi 1 **đỏ trước khi sửa**: snapshot chỉ có item `delivered` cũ, refresh lần đầu và sau hơn 32 giây đều không có bong bóng nào. Không dùng sleep thật (cho phép tiêm đồng hồ).
- Test: item `queued` → `delivered` hiện "Đã giao", hết `deliveredBubbleLinger` thì mất và không hiện lại ở các refresh sau.
- Test: khôi phục app (controller mới) với server còn lịch sử `delivered` thì không vẽ lịch sử.
- Test cho ba lý do chờ ở lỗi 2.
- Hành vi `failed`/`unknown`/hàng đợi cục bộ opencode không đổi.
- `flutter analyze` sạch; test trong `app/test/features/chat/` pass.
- Báo cáo ghi nguyên nhân, file đã sửa và kết quả test.
