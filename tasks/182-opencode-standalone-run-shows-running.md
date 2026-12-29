---
id: "182"
title: Phiên OpenCode do `opencode run --standalone` còn chạy không được hiện "Vừa xong" / "0 đang chạy"
phase: 6
depends: []
model: glm
---
## Yêu cầu người dùng (2026-12-23)
Trên app, dự án spamkt ghi "0 đang chạy" và `cook2-S32-03` hiện "Vừa xong", trong khi tiến trình của nó còn sống.

## Bằng chứng thật (máy Mac, 2026-12-23 ~14:50)
- `opencode run --format json --auto -m openai/gpt-6-luna --agent build --standalone --title cook2-S32-03 …` (pid 80224, chạy 1 giờ 14 phút) kèm `opencode serve --stdio --port 0` (pid 80236) và con cháu. Phiên `ses_d5e6394c…` trong `session_v2` được cập nhật lúc 14:49:45, `time_archived` rỗng.
- Phiên `--standalone` chạy server riêng (cổng ngẫu nhiên), không nằm trên server chung 4096 mà bridge/app hỏi trạng thái, nên không có `busy/active`; app rơi về "Vừa xong". Task 056 (headless live status) và 085 chỉ phủ phiên có server chung hoặc tiến trình headless đã khớp id.
- Hậu quả dây chuyền: phiên cha không thấy con đang chạy (cùng lỗi cạnh ở task 181), và các quy tắc im 5 phút/hoàn tất 069 coi phiên con là đã xong.

## Yêu cầu
1. Bridge khớp mỗi tiến trình `opencode run` còn sống với phiên của nó, theo bằng chứng thật theo thứ tự: tham số `--session <id>` trong dòng lệnh; nếu không có, hàng `session_v2` có `title` = `--title`, cùng `directory` với cwd của tiến trình, tạo/cập nhật sau giờ khởi động tiến trình (xét cả khi nhiều ứng viên: chọn bản ghi duy nhất khớp, không đoán khi mơ hồ). Phiên khớp được ghi vào `process_live` với `liveKind="headless"` như đường 056, nên `archive_protected`/`completion_protected`/danh sách app dùng chung.
2. Phiên đó hiện trạng thái đang chạy (không "Vừa xong") cho tới khi tiến trình thoát; thoát xong chuyển sang hoàn tất theo quy tắc 069 hiện có.
3. Đọc bằng DB chỉ đọc hoặc lệnh có sẵn của bridge, có giới hạn thời gian và nhớ theo (pid, thời điểm khởi động); DB `opencode.db` lớn (~8,5 GB), **không** quét bảng message/part, chỉ `session_v2` theo `directory`/`title`/chỉ mục sẵn có. Không giữ `Bridge.lock` khi đọc.
4. Phiên chạy trên server chung 4096 không đổi hành vi.
5. Ghi rõ trường hợp mơ hồ (không khớp được) trong log đếm, không đoán.

## Phạm vi
`bridge/rc_bridge.py` (nhận diện tiến trình sống của OpenCode), `bridge/tests/**`, `docs/multi-cli/SESSION_COMPLETION.md`; `app/lib/features/lanes/**` chỉ nếu app tự suy "Vừa xong" từ dữ liệu khác trạng thái bridge trả về (kiểm tra trước, không sửa nếu không cần).

## Kiểm thử
- Tiến trình `opencode run --standalone --title X` còn sống + phiên khớp → trạng thái đang chạy, được giữ khỏi lưu trữ và hoàn tất; tiến trình thoát → hoàn tất bình thường.
- Có `--session <id>` → khớp theo id; nhiều phiên cùng title → không đoán, giữ nguyên hành vi cũ và đếm "ambiguous".
- Phiên không có tiến trình sống không bị đánh dấu chạy.
- Test không phụ thuộc biến `CLAUDE_*`/`RC_*` của phiên đang chạy test.

## Tiêu chí nghiệm thu
`scripts/verify.sh` xanh (so với baseline `origin/main` nếu đỏ). Báo cáo nêu trường hợp không khớp được.
