---
id: "146"
title: Tiến trình con không lưu phiên (mọi CLI) hiện một dòng trong phiên cha, không thành phiên rỗng
phase: 5
depends: ["140", "141", "143"]
---
## Mục tiêu
Phase/tiến trình con chạy một lần (`claude -p`, `codex exec`, `opencode run`, `agy -p`) mà **không để lại phiên đọc được** thì không đưa vào danh sách phiên (bấm vào là trống). Phiên cha (leader/task, **của bất kỳ CLI nào**) hiện **một dòng** `Đang chạy: <nhãn> · <thời gian>` khi còn tiến trình con, mất khi xong (người dùng chốt, 2026-12-10, áp dụng mọi CLI, gồm full OpenCode).

## Dữ liệu đã đo
| CLI | Tiến trình con một lần | Không lưu phiên | Nhãn lấy từ |
|---|---|---|---|
| Claude 2.1.341 | `claude -p` | `--no-session-persistence` | `name` trong `<config>/sessions/<pid>.json` (đo: `--name "S11-04 · phase B"` → `name` đúng, `status: busy`, `entrypoint: sdk-cli`; xong thì file mất; không có `--name` thì không có `name`) |
| OpenCode 1.19.6 | `opencode run` | phase full OC dùng thư mục dữ liệu riêng (`~/.local/share/opencode-workflow-stable`), server chung không thấy | argv `--title <nhãn>` (có trong `opencode run --help`) |
| Codex 0.161.0 | `codex exec` | `--ephemeral` | không có tuỳ chọn tên: nhãn mặc định |
| Antigravity 1.5.25 | `agy -p` | chưa thấy tuỳ chọn không lưu | không có tuỳ chọn tên: nhãn mặc định |

- Cha của tiến trình con lấy từ cây tiến trình hoặc cạnh của task 140/143 (đã đo: Claude, Codex, OpenCode, Antigravity đều đúng).
- `phase.sh` hiện có `--no-session-persistence` và chưa có `--name`; người dùng tự thêm `--name`/`--title` ở workflow.
- **Chưa đo:** trong full OpenCode, bản thân leader/task (không chỉ phase) có hiện trong danh sách app không (chúng cũng chạy trong thư mục dữ liệu riêng, nếu không `--attach` thì server chung không thấy). Phải đo bằng đúng lệnh của `oc-backend.sh`/`opencode.sh` trước khi code phần OpenCode và ghi kết quả vào báo cáo; nếu leader/task OC không hiện được thì nói rõ, không tự mở rộng phạm vi.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `app/lib/`, `app/test/`.

## Yêu cầu chi tiết
1. Một cách phát hiện chung: tiến trình con của một phiên cha, thuộc 4 CLI ở bảng, **không có phiên đọc được** (Claude: không transcript; Codex: không rollout; OpenCode: không có trên server chung; Antigravity: không có hội thoại) → không vào danh sách phiên và không phát `session.created`. Có phiên đọc được thì vẫn là phiên bình thường.
2. Phiên cha có trường `activeChildren`: mảng (tối đa 8) `{label, cli, status, startedAt}`, luôn gửi (rỗng khi không có), cập nhật qua `session.updated` của cha khi tiến trình con bắt đầu hoặc kết thúc. `label` theo cột "Nhãn lấy từ"; không có thì `Tiến trình con (<cli>)`.
3. `label` chỉ để hiển thị: cắt 80 ký tự, bỏ ký tự điều khiển, không coi là id, không ghi log phần argv còn lại (prompt có thể chứa dữ liệu).
4. Tiến trình con đang chạy vẫn tính là "con còn việc" cho bảo vệ không đóng cha (140); người dùng đóng cha thì dừng tiến trình con như phiên con thường.
5. App: màn chat và hàng danh sách của cha hiện `Đang chạy: <nhãn> · <thời gian>` (nhiều thì `<nhãn> +N`), thời gian chạy theo giây khi đang mở, biến mất khi mảng rỗng. Không thêm phiên vào danh sách.
6. Tiến trình con không xác định được cha: hiện ở danh sách như hiện nay.
7. Bỏ mục "Phiên này không lưu nội dung" của task 141 nếu đã làm.
8. Lỗi đọc `/proc`/`ps` không làm hỏng danh sách phiên.

## Tiêu chí nghiệm thu (kiểm tra được)
Test bridge cho **từng CLI** (4): tiến trình con giả không có phiên đọc được, cha là task → không vào danh sách, `activeChildren` đúng nhãn; xong → mảng rỗng + `session.updated`; có phiên đọc được → vẫn là phiên; không cha → vẫn hiện; nhãn dài/ký tự lạ được làm sạch; một CLI khác làm cha của một CLI khác (ví dụ OpenCode task gọi `claude -p`). Test app: dòng hiện/ẩn, `+N`, không lệch hàng.

## Ngoài phạm vi
Sửa script workflow, hiện nội dung của tiến trình con, phiên trong server dùng chung.
