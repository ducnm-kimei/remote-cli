---
id: "129"
title: Account đang có phiên không thao tác được; account hết limit mà không thêm account mới
phase: 1
depends: ["122", "124"]
---
## Vấn đề
1. **Account đang có phiên thì bị khoá thao tác.** Người dùng không chuyển được account, không đổi được cấu hình/đăng nhập của account đó, hoặc không thao tác được với chính account khi còn phiên đang mở (phiên chạy, phiên chờ quyền, phiên ở terminal). Hiện chỉ có thông báo chung, người dùng không biết phải dừng phiên nào hay vì sao bị chặn. Liên quan đến chặn ở `handoff_policy.dart`/`handoff_controller.dart` và task 124 (đã xử lý một phần cho phiên terminal).
2. **Account hết limit và người dùng không muốn thêm account mới.** Khi account hiện tại chạm limit (`HandoffPolicy.isLimitError`, lỗi limit từ CLI), app chỉ báo lỗi. Người dùng muốn có lựa chọn dùng tiếp mà **không** phải đăng ký/thêm account mới: chuyển sang account đã có sẵn, chờ đến khi limit reset, hoặc dùng provider/model khác đã cấu hình.

## Yêu cầu
1. Với account có phiên đang mở, app hiện danh sách đúng các phiên đang chặn thao tác và lý do cụ thể (đang chạy lượt / chờ quyền hoặc câu hỏi / phiên terminal không qua rcc / phiên nền). Mỗi phiên có hành động phù hợp: "Dừng lượt", "Trả lời", "Đóng phiên" (đường đóng cưỡng bức của task 122, đã merge vào `origin/main` ở commit `37e8e5a`: `PATCH /sessions/{id}` với `force: true`, capability `forceArchive`, gọi từ `forceArchive()` trong `session_cleanup.dart`), hoặc "Mở phiên". Chỉ hiện "Đóng phiên" khi bridge có capability `forceArchive`. Không tự dừng hay đóng phiên nếu chưa có xác nhận.
2. Sau khi các phiên chặn đã được xử lý, thao tác với account (chuyển, đổi cấu hình) chạy bình thường mà không cần khởi động lại app.
3. Khi account chạm limit, màn hình/chat hiện rõ: account nào, limit gì, thời điểm reset nếu CLI cho biết. Không hiện thông báo lỗi chung chung.
4. Khi account chạm limit, đưa ra các lựa chọn, **không tự chọn thay người dùng**:
   - **Chuyển sang account đã có sẵn** (không thêm account mới) còn chưa chạm limit, qua handoff; nếu không có account nào khác thì mục này bị ẩn/vô hiệu kèm lý do.
   - **Chờ đến khi limit reset**: phiên giữ nguyên, app tự tiếp tục hoặc nhắc người dùng khi đến giờ reset (nếu biết giờ); người dùng có thể huỷ.
   - **Dùng provider/model khác đã cấu hình** (nếu có), không yêu cầu cấu hình mới.
   - Nén tại chỗ (đã có ở task 126) nếu lỗi là do context chứ không phải hạn mức tài khoản.
5. Không thêm account mới, không đăng nhập mới, không gọi mạng ngoài API hiện có. Không xoá lịch sử phiên.
6. Không đổi cách bridge ghi nhận ownership. Nếu server thiếu capability cần thiết thì giữ hành vi cũ và nói rõ nguyên nhân.

## Điểm bắt đầu
- Task 122 và 124 đã có trong `origin/main` (`37e8e5a`, `185159c`). Nhánh `fix/chat-reconnect-read-errors` hiện đứng sau `origin/main`, nên bắt đầu từ `origin/main` (hoặc rebase trước khi làm).
- `app/lib/features/handoff/handoff_policy.dart` (`isLimitError`, các kiểm tra chặn)
- `app/lib/features/handoff/handoff_controller.dart` (`_errors`, kiểm tra bận)
- `app/lib/features/handoff/handoff_service.dart`, `handoff_widgets.dart`
- `app/lib/features/lanes/session_cleanup.dart` (đường đóng phiên; nếu có)
- `bridge/rc_bridge.py` (thông báo lỗi `session_busy`, trạng thái limit nếu bridge có)
- Tìm trước bằng `grep -rn "isLimitError\|session_busy\|forceArchive" app/lib bridge/rc_bridge.py`.

## Tiêu chí nghiệm thu
- Account có phiên chặn → danh sách phiên và lý do hiện đúng; hành động "Dừng lượt"/"Đóng phiên" chỉ chạy sau xác nhận.
- Sau khi xử lý hết phiên chặn, chuyển account chạy được ngay không cần khởi động lại app.
- Account chạm limit → hiện account, loại limit, giờ reset (nếu có); các lựa chọn đúng theo mục Yêu cầu 4; không có lựa chọn nào tự kích hoạt.
- Không có account khác đã cấu hình → mục chuyển account bị ẩn/vô hiệu kèm lý do; không gợi ý thêm account mới.
- Lịch sử phiên không bị xoá trong mọi nhánh.

## Test
Dùng client giả và bridge giả. Ca: phiên đang chạy chặn chuyển → hiện danh sách, không tự dừng; đã dừng hết → chuyển được; limit + có account khác rảnh → hiện lựa chọn chuyển; limit + không có account khác → chỉ hiện chờ reset và model khác; chờ reset → phiên tiếp tục đúng giờ hoặc huỷ được; lỗi context (không phải limit) → không hiện nhánh limit.

## Ngoài phạm vi
- Thêm/đăng nhập account mới, OAuth mới, thay đổi cách tính limit của provider.
- Thay đổi daemon của Claude hay phiên nền của người dùng ngoài việc đọc trạng thái.
- Gửi thông báo đẩy từ xa (APNs/OneSignal).

## Phạm vi file
app/lib/features/handoff/*, app/lib/features/lanes/session_cleanup.dart, bridge/rc_bridge.py (chỉ phần trạng thái/lỗi), test tương ứng trong app/test/features/handoff/ và bridge/tests/
