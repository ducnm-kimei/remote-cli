---
id: "146"
title: Tiến trình con không lưu phiên (mọi CLI) hiện thành một dòng "đang xử lý nền" trong phiên cha
phase: 5
depends: ["140", "141", "143"]
---
## Mục tiêu
Phase/tiến trình con chạy một lần (`claude -p`, `codex exec`, `opencode run`, `agy -p`) mà không có phiên đọc được thì **không vào danh sách phiên** (bấm vào là trống). Phiên cha (leader/task của **mọi CLI**) hiện **một dòng tạm** "Đang xử lý nền…" khi còn tiến trình con; xong thì dòng ẩn đi và chat tiếp tục như bình thường với kết quả cha nhận được (người dùng chốt, 2026-12-10: không cần tên, không cần biết khi nào xong, áp dụng mọi CLI).

## Đã đo
- Claude: `claude -p --no-session-persistence` không có transcript, vẫn có `sessions/<pid>.json` (`entrypoint: sdk-cli`, `status: busy`) khi đang chạy, xong thì mất.
- OpenCode 1.19.6 trên Mac: `opencode run --pure` ở thư mục dữ liệu mặc định (kiểu leader/task) **hiện** ở server chung; chạy với `XDG_DATA_HOME` riêng (kiểu phase của workflow) **không hiện**.
- Codex có `--ephemeral`; Antigravity `agy -p`. Cha của tiến trình con lấy từ cây tiến trình hoặc cạnh của task 140/143 (đã đo đúng cho 4 CLI).
- Kết quả của phase đã nằm trong chat của phiên cha khi cha gọi phase bằng công cụ (Bash): task này **không** tự tạo thêm nội dung kết quả. Chưa kiểm trên workflow thật cách cha nhận kết quả phase; worker ghi lại điều quan sát được vào báo cáo.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `app/lib/`, `app/test/`.

## Yêu cầu chi tiết
1. Bridge: tiến trình con trực tiếp hoặc cháu của một phiên, chạy `claude -p`, `codex exec`, `opencode run` hoặc `agy -p/--print` mà **không có phiên đọc được** (Claude: không transcript; Codex: không rollout; OpenCode: không có trên server chung; Antigravity: không có hội thoại) thì không vào danh sách phiên, không phát `session.created`. Có phiên đọc được thì vẫn là phiên bình thường. Không xác định được cha thì hiện ở danh sách như hiện nay.
2. Phiên cha có trường `backgroundWork`: `{count, since}` (`count` 0 khi không có), luôn gửi, cập nhật qua `session.updated` của cha khi count đổi. Không gửi tên, đối số hay prompt của tiến trình con.
3. Tiến trình con đang chạy vẫn tính "con còn việc" cho bảo vệ không đóng cha (task 140); người dùng đóng cha thì dừng nó như phiên con thường.
4. App: khi `backgroundWork.count > 0`, màn chat của cha hiện một dòng tạm cuối chat "Đang xử lý nền…" (nhiều thì kèm số) và hàng danh sách có chỉ báo nhỏ; khi về 0 thì dòng biến mất, không để lại tin nào trong chat. Không thêm phiên vào danh sách.
5. Bỏ mục "Phiên này không lưu nội dung" của task 141 nếu đã làm.
6. Lỗi đọc `/proc`/`ps` không làm hỏng danh sách phiên.

## Tiêu chí nghiệm thu (kiểm tra được)
Test bridge cho **từng CLI** (4): tiến trình con giả không có phiên đọc được → không vào danh sách, `backgroundWork.count == 1` ở cha; xong → 0 và có `session.updated`; có phiên đọc được → vẫn là phiên; không cha → vẫn hiện; hai tiến trình → count 2; một CLI làm cha của CLI khác (OpenCode task gọi `claude -p`). Test app: dòng hiện/ẩn theo count, không còn tin sau khi ẩn.

## Ngoài phạm vi
Sửa script workflow (không cần thêm cờ nào), hiện tên hay nội dung tiến trình con, phiên trong server dùng chung.
