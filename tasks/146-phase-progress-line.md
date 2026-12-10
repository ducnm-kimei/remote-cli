---
id: "146"
title: Phase chạy bằng claude -p không hiện thành phiên riêng, chỉ hiện một dòng tiến trình trong phiên task
phase: 5
depends: ["140", "141"]
---
## Mục tiêu
Phiên `claude -p --no-session-persistence` (phase của workflow) không có transcript nên bấm vào là trống. Không đưa chúng vào danh sách phiên nữa; phiên cha (task) hiện **một dòng** như `Đang chạy: S11-04 · phase B · 3 phút` khi còn phase đang chạy, mất khi phase xong (người dùng chốt, 2026-12-10).

## Dữ liệu đã đo (Claude Code 2.1.341, Mac)
`claude -p "…" --no-session-persistence --name "S11-04 · phase B"` ghi vào `<config>/sessions/<pid>.json` khi đang chạy:
`{"pid","sessionId","cwd","startedAt","kind":"interactive","entrypoint":"sdk-cli","name":"S11-04 · phase B","status":"busy"}`.
- Không có transcript. Xong thì file registry biến mất.
- Không có `--name` thì không có `name`.
- Cha của phase lấy từ cây tiến trình (`parentSessionId`), đã chạy đúng.
- `phase.sh` dòng 125 hiện có `--no-session-persistence` và **chưa** có `--name`: người dùng tự thêm `--name "<task> · phase <x>"` ở workflow.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `app/lib/`, `app/test/`.

## Yêu cầu chi tiết
1. Bridge: phiên Claude chỉ có trong registry (không có transcript), `entrypoint: sdk-cli`, có cha xác định được, **không** nằm trong danh sách phiên và không phát `session.created` riêng. Phiên `-p` **có** transcript vẫn là phiên bình thường.
2. Bridge: phiên cha có trường `activeChildren`: mảng (tối đa 8) `{label, status, startedAt}`; `label` lấy từ `name` trong registry, không có thì `Tiến trình con`; `status` `busy`/`waiting`/`idle`. Cập nhật qua `session.updated` của phiên cha khi có phase bắt đầu hoặc kết thúc; trường luôn gửi (mảng rỗng khi không có).
3. Bridge: phase đang chạy vẫn tính là "con còn việc" cho việc bảo vệ không đóng cha (task 140); đóng cha thì dừng phase như phiên con thường.
4. App: màn chat và hàng danh sách của phiên cha hiện một dòng gọn `Đang chạy: <label> · <thời gian>` (nhiều phase thì `<label> +N`), cập nhật thời gian theo giây khi đang mở, biến mất khi mảng rỗng. Không thêm phiên nào vào danh sách.
5. `label` chỉ là văn bản hiển thị: cắt tối đa 80 ký tự, bỏ ký tự điều khiển, không coi là id.
6. Phase không có cha xác định được: hiện ở danh sách như hiện nay (không giấu).
7. Bỏ mục 8 của task 141 ("Phiên này không lưu nội dung") nếu đã làm, vì phiên đó không còn hiện nữa.

## Tiêu chí nghiệm thu (kiểm tra được)
Test bridge: registry giả có phase `sdk-cli` có tên, cha là task → không có trong danh sách, `activeChildren` của task có đúng một mục; phase xong → mảng rỗng và có `session.updated`; phase có transcript → vẫn là phiên; không cha → vẫn hiện; tên dài/ký tự lạ được làm sạch. Test app: dòng hiện/ẩn đúng, `+N`, không làm lệch hàng danh sách.

## Ngoài phạm vi
Sửa `phase.sh` (người dùng tự làm), hiện nội dung phase, phase của OpenCode/Codex.
