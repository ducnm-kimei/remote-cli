---
id: "181"
title: Bridge tự ghi cạnh cha–con cho phiên mở qua `opencode run`/`claude -p` đã tách khỏi cây tiến trình (nohup), dựa vào id phiên trong môi trường tiến trình
phase: 6
depends: []
model: glm
---
## Yêu cầu người dùng (2026-12-23)
Phiên leader S32 (dự án spamkt, OpenCode `ses_d60e4ed6…`) đang có phiên con `cook2-S32-03` chạy, nhưng app hiện hai phiên ngang hàng, không có cây, và leader không được giữ khỏi tự lưu trữ. Task 086 đã yêu cầu cạnh "ai mở ai" cho mọi đường mở, kể cả qua nohup; trường hợp này chưa được nhận diện.

## Bằng chứng thật (máy Mac, 2026-12-23)
- `scripts/cook2-runner.sh S32-03 auto` (repo spamkt, ppid=1 vì nohup) → `opencode run --format json --auto --standalone --title cook2-S32-03 …` (pid 80224). Phiên con: `ses_d5e6394c…`, `parent_id` rỗng, `metadata` rỗng.
- Môi trường tiến trình 80224 có `OPENCODE_SESSION_ID=ses_d60e4ed6…` (đúng leader) và `CLAUDE_CODE_SESSION_ID=f3b585b0…` (phiên Claude không liên quan, kế thừa từ lúc runner khởi động). Không có `RC_OPENER`.
- `~/.local/state/remote-cli/links/relations.sqlite3`: không có cạnh nào chứa `ses_d60e4ed6` hay `ses_d5e6394c`. Log `sessions.auto_archive` ghi `child_unknown=2`.

## Yêu cầu
1. Khi quét tiến trình, với mỗi tiến trình CLI sống (`opencode run`, `opencode` serve do `run --standalone` sinh ra, `claude -p`, `claude --bg`, `codex exec`, `agy`) đã xác định được phiên của chính nó, đọc môi trường của tiến trình (chỉ các biến `OPENCODE_SESSION_ID`, `CLAUDE_CODE_SESSION_ID`, `RC_OPENER`; không đọc hay ghi log biến khác, nhất là secret) để tìm phiên mở nó, rồi ghi cạnh `opener → opened` vào sổ quan hệ chung (cùng đường ghi của task 086, không tạo sổ khác).
2. Khi có nhiều id ứng viên trong cùng môi trường (như ca trên: OpenCode + Claude), **không đoán theo thứ tự biến**. Chọn ứng viên mà bằng chứng độc lập xác nhận: phiên đó tồn tại, không phải chính phiên con, không tạo chu trình, và đã hoạt động (có tin nhắn/tool call) trong khoảng thời gian ngay trước giờ khởi động tiến trình con; phiên ứng viên có hoạt động gần giờ khởi động nhất thắng. Không có ứng viên nào được xác nhận thì không ghi cạnh và đếm vào `child_unknown` như hiện nay (giữ cha, không đoán).
3. Cạnh phải tồn tại ngay cả khi tiến trình con đã thoát trước lần quét sau: ghi bền ngay lần đầu thấy; không xoá khi tiến trình thoát (quy tắc đóng 086 vẫn tính con đã đóng).
4. Phiên con chỉ nhận cạnh một lần; resume phiên cũ không đổi người mở (086).
5. Không tốn thêm CPU đáng kể: chỉ đọc môi trường của tiến trình CLI chưa có cạnh, nhớ kết quả theo (pid, thời điểm khởi động), tuân thủ tinh thần task 116/169 (không quét lại toàn bộ mỗi chu kỳ).
6. Không đòi sửa repo spamkt. Ghi trong `bridge/README.md` hoặc `docs/multi-cli/SESSION_COMPLETION.md` rằng script giao việc nào đặt `RC_OPENER=<backend>:<id>` thì được ưu tiên làm bằng chứng mạnh nhất (khi id đó tồn tại và hợp lệ).

## Phạm vi
`bridge/rc_bridge.py` (phần quét tiến trình/quan hệ), `bridge/tests/**`, tài liệu nêu ở mục 6. Không sửa `app/`.

## Kiểm thử
- Môi trường có cả `OPENCODE_SESSION_ID` (đúng) và `CLAUDE_CODE_SESSION_ID` (lạc): ghi cạnh theo OpenCode; đảo hai phiên thì ghi theo Claude.
- Một ứng viên duy nhất hợp lệ → ghi cạnh; id không tồn tại, chính nó, hoặc tạo chu trình → không ghi.
- Qua nohup (ppid=1) vẫn ghi; con thoát rồi vẫn còn cạnh; restart bridge vẫn còn.
- Cha OpenCode bị giữ khi con đang chạy, và vào lưu trữ đúng sau con + 5 phút.
- Không log giá trị biến môi trường ngoài id phiên.
- Test không phụ thuộc biến `CLAUDE_*`/`RC_*` của phiên đang chạy test (xoá chúng trong fixture).

## Tiêu chí nghiệm thu
`scripts/verify.sh` xanh (so tên test lỗi với baseline `origin/main` nếu đỏ: nhiều test đã đỏ sẵn trên main). Báo cáo nêu rõ trường hợp nào không nhận diện được quan hệ.
