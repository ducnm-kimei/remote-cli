---
id: "140"
title: Bridge truy vết phiên Claude nào mở phiên nào, đóng cha thì đóng cả cây
phase: 5
depends: ["134"]
---
## Mục tiêu
Bridge tự biết phiên nào mở phiên nào (không dựa vào tên thư mục hay script dự án), trả `treeParentId` cho app (task 141), và giữ/đóng cây đúng cách. CLI khác Claude làm người mở: task 143.

## Dữ liệu đã đo (Claude Code 2.1.341)
Transcript có dòng:
```json
{"type":"derived-from","sessionId":"<X>","v":1,"sessions":[
 {"via":"launch","id":"<người mở>","type":"claude_code_session","started":"<phiên được khởi động>"},
 {"via":"fork","id":"<đời trước>","type":"claude_code_session"}]}
```
- `sessions` là **cả chuỗi nguồn gốc**, nhiều đời. Người mở của phiên X là mục `via` = `launch` (phiên `--bg`) hoặc `subprocess` (`claude -p` trong phiên khác) có `started` == X.
- `fork` (`--bg --resume`, **id mới**) và `compact` trỏ tới đời trước; mục cuối là đời liền trước. `compact` có thể trỏ chính nó.
- `id` có thể là `null`, `type` có thể là `unknown`: bỏ qua.
- Mở từ terminal thường: không có mục `launch` cho phiên đó.
- Dòng có thể nằm ngay đầu file (dòng 4-40) và lặp lại về sau.
- `claude -p --no-session-persistence` không có transcript; cây tiến trình hiện có đã cho đúng `parentSessionId` khi đang chạy.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/*`, `bridge/README.md`.

## Yêu cầu chi tiết
1. Đọc `derived-from` trong ngân sách đọc head/tail hiện có của danh sách phiên (không đọc cả file), nhớ kết quả theo chữ ký file, tăng `METADATA_VERSION` nếu cần. Chỉ lấy `via`, `id`, `started`.
2. Người mở có thể thuộc tài khoản khác: tìm đúng tài khoản theo id; không thấy hoặc thấy nhiều thì bỏ qua.
3. Ghi cạnh người mở → phiên mới vào sổ quan hệ bền (`SessionLinks`). Không đổi người mở đã ghi; không tự làm cha chính mình; không tạo vòng.
4. Phiên nối tiếp (`fork`/`compact`) cùng đời trước là **một nút**: con của id cũ hiện dưới phiên mới nhất của chuỗi.
5. Trường chỉ để hiển thị `treeParentId`, **luôn gửi** (`null` khi là gốc), lấy từ chuỗi trên, nếu không có thì `parentSessionId`. Có capability `sessionTree`.
6. Không đóng cha khi hậu duệ còn việc (đang chạy, chờ quyền/câu hỏi, còn tin trong hàng đợi, còn việc nền, không xác định được; tính cả cháu) trên mọi đường **tự động** (hoàn tất, hết hoạt động, bị thay thế, `bulk`, `handoff`). Phiên nối tiếp kế thừa bảo vệ này.
7. **Người dùng đóng cha (lưu trữ tay hoặc `force`) thì đóng cả cây**: hậu duệ trước, từ lá lên gốc, kể cả đang chạy, qua đường an toàn `force` sẵn có, rồi mới tới cha. Chỉ theo cạnh đã ghi. Con đóng lỗi thì vẫn đóng các con khác, giữ cha lại, trả danh sách lỗi. Đóng một con không ảnh hưởng cha và anh em. Handoff và đổi tên không phải đóng.
8. Phiên người dùng đã đóng được đánh dấu bằng file rỗng `<state>/closed/<nativeId>` (quyền 0600, thư mục 0700), xóa khi phiên được khôi phục. Script ngoài đọc dấu này để không mở lại.

## Tiêu chí nghiệm thu (kiểm tra được)
Fixture đúng định dạng trên: `launch` → con của leader; `subprocess` → con của task; chuỗi nhiều đời lấy đúng mục theo `started`; `fork` giữ các con dưới phiên mới; không có mục → gốc; `id` null và dòng hỏng không lỗi; bridge khởi động lại vẫn còn cạnh; đường tự động không đóng cha có con đang việc; đóng tay đóng cả 3 cấp, một con lỗi thì cha còn; dấu `closed` được tạo và xóa; danh sách vẫn trong ngân sách thời gian hiện có.

## Ngoài phạm vi
Giao diện (141), tên phiên (142), CLI khác làm người mở (143), đọc biến môi trường tiến trình, sửa script workflow.
