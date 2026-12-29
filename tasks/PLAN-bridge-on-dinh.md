# Plan: bridge ổn định (lưu trữ phiên, mất kết nối, 409)

Lập ngày 09/12/2026. Trạng thái: **chờ người dùng duyệt**, chưa sửa code.

## Hiện trạng đã đo trên HP

| Quan sát | Mức chắc chắn |
|---|---|
| Tự lưu trữ không lưu được phiên nào từ 11:47 ngày 08/12 (89 lượt đều 0) | Đo được |
| `poll_completed_sessions` (vòng ~2 giây) và `inspect_session` đều gọi lại bước dò quan hệ cha–con | Đọc từ code |
| Bước dò ghi lại ~7.800 quan hệ, mỗi cái một giao dịch; trên bản sao mất 114 giây | Đo được |
| Bridge ghi đĩa 4,3 MB/giây dù đã khởi động 18 phút | Đo được |
| Cờ "chưa rõ quan hệ" bật trong lúc dò và khoá lưu trữ mọi phiên | Suy luận từ code và số đo |
| Mất kết nối và 409 do quét chậm | **Chưa chứng minh** |
| Codex trên HP là 0.174.0, bridge chỉ nhận giao thức 0.161.0 | Đo được |

## Việc cần làm, theo thứ tự

Mỗi task: một PR, `verify` xanh, merge vào `origin/main`, cài, đo lại trên HP.

### 116. Số đo và gỡ điểm nghẽn dò quan hệ (làm trước tiên)
Phạm vi: `bridge/rc_bridge.py`, `bridge/tests/`.

1. Ghi log: mỗi yêu cầu (phương thức, route không kèm ID, mã trả về, mã lỗi, thời gian); mỗi lượt quét (thời gian, số quan hệ mới); mỗi lượt tự lưu trữ (số đã lưu, số bị giữ theo từng lý do). Không ghi nội dung, đường dẫn dự án hay secret. Giới hạn kích thước log.
2. Dò quan hệ: đọc danh sách đã biết một lần, chỉ ghi quan hệ mới, trong một giao dịch.
3. Vòng 2 giây không dò toàn bộ nữa. Mở chat, gửi tin chỉ dò thư mục con của đúng phiên đó.
4. Giữ kết quả lượt trước trong khi dò lại. Chỉ khoá toàn bộ khi chưa có lượt dò thành công nào; project đọc lỗi chỉ khoá phiên của project đó.

Nghiệm thu (mục tiêu đề xuất):
- Test 8.000 quan hệ: lượt dò thứ hai không ghi dòng nào.
- HP: một lượt quét dưới 5 giây; lúc rảnh bridge ghi dưới 100 KB/giây.
- HP: phiên không có con, im lặng hơn 5 phút, vào Lưu trữ trong 10 phút.
- Phiên cha có phiên con đang chạy vẫn không bị lưu trữ (giữ hành vi hiện tại).

### 117. Dọn nốt phần lưu trữ
Làm theo log "lý do bị giữ" của 116.
- Sửa từng lý do giữ sai còn lại.
- Kiểm riêng đường lưu trữ OpenCode (do app thực hiện, có hỏi quan hệ qua bridge).

Nghiệm thu: trên HP, danh sách chính chỉ còn phiên đang chạy, đang chờ, vừa dùng, được ghim hoặc có lý do giữ đọc được trong log.

### 118. Mất kết nối và 409
Chỉ lập đặc tả sau 24 giờ có log của 116.
- Cần từ người dùng: nội dung thông báo 409 và thao tác lúc đó.
- Phân loại 409 và yêu cầu chậm theo log, rồi sửa đúng nguyên nhân. Ứng viên: gửi lại sau khi app hết giờ chờ; trạng thái "đang chạy" cũ; thông báo trong app khó hiểu.
- Kiểm kết nối Tailscale iPhone–HP đang đi qua trạm Hong Kong (việc mạng, không phải code).

Nghiệm thu: số lỗi đứt kết nối và 409 trong 24 giờ được so trước và sau; mỗi 409 còn lại có lý do đúng.

### 119. Codex
- Hỗ trợ giao thức Codex đang cài trên HP, hoặc báo rõ trong app là phiên bản chưa hỗ trợ.
- Tiến trình `codex` không rõ phiên (kể cả daemon) không được coi là đang giữ mọi phiên.

Cần xong trước 107 (quản lý tài khoản Codex).

### Sau đó
088 (giao diện hàng đợi), 107.

### Chỉ làm nếu số đo sau 117 vẫn xấu
Một bảng phiên duy nhất, quét tăng dần theo file thay đổi; app và tự lưu trữ cùng đọc bảng đó. Khối lượng lớn, cần đặc tả riêng.

## Việc phụ
Sửa các test chập chờn (`test_abort_resume`, `test_images`) để `verify` đáng tin. Nên làm cùng đợt 116.

## Rủi ro
- Dò thưa hơn: phiên con mới có thể được biết chậm. Vì vậy trước khi lưu trữ hoặc hoàn tất một phiên phải dò lại thư mục con của chính phiên đó.
- Cài bản mới sẽ khởi động lại bridge và có thể cắt lượt đang chạy từ app. Chỉ cài khi không có lượt dở.
- Hoàn tác: revert PR; 116 không đổi cấu trúc cơ sở dữ liệu.

## Cần người dùng quyết
1. Có giữ phiên cha ở danh sách chính khi phiên con còn chạy không? Mặc định của plan: **có**.
2. Hoãn 088 và 107 đến sau 118? Mặc định: **có**.
3. Codex (119) có cần ngay không?
