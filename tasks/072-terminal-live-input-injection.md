---
id: "072"
title: Điều khiển từ app phiên đang chạy ở terminal, qua một lệnh `rcc` cho mọi CLI
phase: 6
depends: ["071"]
---
## Bối cảnh (người dùng 2026-12-07)
"Phiên tạo từ terminal không control được từ app thì giảm ý nghĩa của app." Yêu cầu: một phương án chính xác, hoạt động trên tất cả CLI. Terminal và app phải cùng một phiên, không tạo tiến trình agent thứ hai.

## Kết quả đo thật trên máy này (2026-12-07; claude 2.1.337, agy 1.5.25, opencode 1.19.6)
| Thử | Kết quả |
|---|---|
| Claude: bơm qua pty (bracketed paste, rồi `\r`), một dòng và nhiều dòng | Thành lượt user trong transcript, có trả lời |
| agy: bơm qua pty | TUI nhận và gửi (có trong `history.jsonl`); **chưa kiểm được trả lời** vì tài khoản lỗi license 403 |
| opencode `attach` vào server 4096: gửi `prompt_async` | Server trả lời, TUI đang attach hiện tin ngay |
| opencode `attach`: bơm qua pty | Thành message user trên server (chưa chờ xong câu trả lời) |
| Claude đang hiện thẻ xin quyền: paste + `\r` | **Enter tự duyệt lệnh**, tin bơm bị mất |
| Claude đang có chữ gõ dở: paste + `\r` | Tin bị **dính vào bản nháp** và gửi chung |
| `~/.claude/sessions/*.json` khi đang hiện thẻ | `status=waiting`, `waitingFor=permission prompt` |

Máy này chưa cài tmux.

## Thiết kế
Người dùng khởi động CLI bằng `rcc claude`, `rcc agy`, `rcc opencode` (có thể alias). `rcc` là script Python không phụ thuộc ngoài.

- **claude, agy**: `rcc` chạy CLI trong pty, chuyển tiếp stdin/stdout/SIGWINCH, trả lại termios khi thoát. Bridge gửi tin qua unix socket của `rcc`.
- **opencode**: `rcc opencode [...]` exec `opencode attach <url server của bridge> --dir "$PWD" [...]`. App gửi qua API server như phiên thường, **không bơm pty**. Server không chạy → báo lỗi rõ và thoát, không âm thầm chạy TUI riêng.
- Lệnh không tương tác (`-p`, `run`, subcommand) → exec thẳng, không bọc.
- Phiên mở không qua `rcc` → không bơm; giữ hành vi tiếp quản của 071.
- Không làm đường tmux/AppleScript: không thấy được bản nháp đang gõ nên không chặn được rủi ro dính chữ.

## Yêu cầu
1. Socket `~/.remotecli/pty/<pid>.sock` (thư mục 0700, socket 0600, kiểm cùng uid bằng `LOCAL_PEERCRED`/`SO_PEERCRED`) + meta `<pid>.json` {pid CLI, backend, cwd, tty, config dir, startedAt}. Dọn khi thoát; bridge bỏ meta mồ côi.
2. Cổng an toàn, **kiểm trong `rcc` và bridge, thiếu tín hiệu thì từ chối**:
   - `terminal_busy`: Claude chỉ nhận khi file phiên báo `status=idle`. `busy`/`waiting`/không đọc được → từ chối.
   - `terminal_draft`: `rcc` theo dõi stdin thật; người dùng đã gõ/dán mà chưa Enter hoặc Ctrl-C → từ chối. Chuỗi phản hồi của terminal (cursor report, focus, DA) không tính là gõ. Không chắc → coi là có nháp.
3. Gửi: paste → **kiểm lại hai cổng** → mới gửi `\r`. Trong lúc bơm, giữ stdin thật lại rồi xả sau. Nếu kiểm lại thất bại thì không gửi `\r`.
4. Lọc nội dung: bỏ mọi ký tự điều khiển trừ `\n` và `\t` (không cho nội dung thoát khỏi bracketed paste).
5. Xác nhận đã nhận: thấy dòng user mới trong transcript trong ~10 giây; không thấy → 502 `inject_not_delivered`. App giữ nháp, không tự gửi lại.
6. agy: phải tìm được tín hiệu idle/đang xin quyền đáng tin và thử thật trước khi bật gửi. Chưa có thì phiên agy qua `rcc` trả `injectable: null` (rơi về 071) và ghi rõ trong báo cáo.
7. App: phiên `injectable` → ô nhập mở, nhãn "Đang điều khiển terminal", bỏ banner tiếp quản; `terminal_busy`/`terminal_draft`/`inject_not_delivered` hiện thông báo tiếng Việt, giữ nháp.
8. Không ghi nội dung prompt vào log. Tài liệu: `docs/multi-cli/DESIGN.md` + hướng dẫn alias (không tự sửa dotfile).

## Phạm vi file
`bridge/rcc` (mới), `bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/features/chat/**`, `app/lib/core/bridge/**`, test Dart tương ứng, `docs/multi-cli/DESIGN.md`, script cài đặt.

## Kiểm thử
- Python với CLI giả trên pty: một dòng/nhiều dòng; lọc ký tự điều khiển; từ chối khi busy/waiting/mất file trạng thái/có nháp; trạng thái đổi giữa paste và Enter → không gửi `\r`; khôi phục termios; quyền socket; dọn meta mồ côi. Script giả có giới hạn thời gian và xử lý EOF.
- Dart: nhãn/banner theo `injectable`; lỗi giữ nháp.
- Thật trên Mac: `rcc claude` (nghỉ, đang trả lời, đang hiện thẻ, đang gõ dở), `rcc opencode`, `rcc agy` khi tài khoản dùng được.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `rcc claude` và `rcc opencode`: tin từ app hiện ngay trên terminal, cùng một phiên.
3. Không trường hợp nào app làm duyệt thẻ xin quyền hoặc dính vào chữ đang gõ.
4. agy: hoặc đã thử thật đạt, hoặc bị tắt kèm lý do.
5. Phiên không qua `rcc` vẫn theo 071.

## Ngoài phạm vi
Trả lời thẻ xin quyền từ app; gửi phím đặc biệt; stream output pty lên app.

## Chốt của người dùng (2026-12-07): queue + rcc (thay phần mâu thuẫn ở trên)
- Mỗi phiên terminal một `rcc` (Python, một file, không phụ thuộc ngoài); không tmux, không daemon chung. Bridge nói chuyện qua unix socket riêng của từng phiên (thư mục 0700).
- Queue của bridge ghi xuống đĩa, giao đúng một lần, người dùng xem và huỷ được. App có hai lựa chọn: "Gửi khi rảnh" (mặc định) và "Dừng và gửi ngay" (có xác nhận; Esc, chờ dừng hẳn rồi mới gõ).
- Không gõ khi đang chờ quyền/câu hỏi, đang có chữ gõ dở, hoặc không chắc trạng thái: giữ trong queue.
- Phát hành theo app như bridge: tự tải lên server khi kết nối, chỉ khi nội dung khác (hash), thay file nguyên tử. `rcc` đang chạy giữ bản cũ nên giao thức socket phải tương thích ngược/có phiên bản.
- Tự cài file và lệnh `rcc` trong `~/.local/bin` (không đè file không phải của mình). **Không tự sửa shell rc hay tạo alias `claude`/`agy`**; app chỉ đề nghị, người dùng bấm đồng ý, gỡ được. `server/uninstall.sh` gỡ cả rcc và alias đã thêm.
- Server thiếu Python phù hợp hoặc cài lỗi: báo rõ, không ảnh hưởng chức năng khác.
- Hiệu năng mỗi phiên: RAM <= 15 MB khi rảnh; CPU < 0,1% rảnh, < 1% khi in nhiều (đo mẫu tối giản: ~6,5 MB, 0,005%, 0,15%).
- OpenCode không dùng rcc: `attach` server chung, queue và abort qua API.
- **Phạm vi task này:** `rcc` lõi + queue/API bridge, chạy được trên Ubuntu và macOS. Cài đặt tách sang 087, UI sang 088. Không tự gửi lại tin khi không biết đã giao chưa. Socket < 104 byte (macOS)/108 (Linux), thư mục 0700; stdin không phải tty thì exec thẳng. Thử trước cách nhận biết chữ gõ dở và Esc; không chắc thì giữ tin.
