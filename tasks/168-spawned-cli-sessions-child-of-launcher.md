---
id: "168"
title: Phiên CLI do một phiên khác mở ra (codex exec, claude -p, opencode run…) phải hiện là con của phiên đã mở nó, hiển thị cây chéo mọi CLI
phase: 5
depends: ["165"]
---

## Mục tiêu

Khi một phiên (ví dụ phiên Claude đang điều phối) chạy lệnh mở một phiên CLI khác như `codex exec`, `claude -p`, `opencode run` hay lệnh Antigravity, phiên mới phải hiện trong app **là con của phiên đã mở nó**, lồng dưới cha trong cây phiên, đúng với task 165 (cây cha–con chéo mọi CLI). Hiện các phiên này hiện phẳng, ngang hàng với cha, hoặc không hiện.

## Ca đã gặp

Ảnh chụp app lúc 12:45, dự án `remote-cli`, server Mac. Phiên Claude Code `wsm01` "Kéo main mới nhất về local" (phiên điều phối) đã mở hai phiên Codex bằng `codex exec -m gpt-6.1-sol` trong hai worktree để làm task 166 và 167:

- `.worktrees/166`, thread Codex `01a26dec-13c2-72b3-ac1e-65c4a6d36089`
- `.worktrees/167`, thread Codex `01a26def-8868-76f2-9ef7-6706e673beda`

Trên app, nhóm `remote-cli` hiện phiên Codex "Bạn là agent thực thi. Đọc AGENTS.md…" (nhãn "Workflow · Đang chạy ở terminal") **phẳng**, cùng cấp với phiên Claude cha, không lồng dưới nó. (Ảnh chụp trước khi phiên 167 được mở nên chỉ thấy một phiên; không phải lỗi.)

## Kết quả điều tra đã xác minh trên máy Mac (12:30–13:00 ngày 13/12)

1. **Cơ chế tìm cha đã tồn tại từ task 165 và đủ dữ liệu.** `environment_opener` + `_sync_environment_links` trong `bridge/rc_bridge.py` đọc biến môi trường của tiến trình CLI con (`CLAUDE_CODE_SESSION_ID`, `CODEX_THREAD_ID`, `OPENCODE_PID`, `ANTIGRAVITY_CONVERSATION_ID`, `RC_OPENER`) và ghi cạnh vào `~/.local/state/remote-cli/links/relations.sqlite3`.
2. **Hai tiến trình `codex exec` mang đủ thông tin cha.** PID 73364 (task 166) và 94539 (task 167) đều có `CLAUDE_CODE_SESSION_ID=9d08fca0-…` và `RC_OPENER=claude:b66f3ada69bfaa7e:9d08fca0-…` (đúng phiên Claude điều phối). Nhưng cả hai có **PPID = 1** vì được chạy bằng subshell nền `( … &)`, nên cây tiến trình đứt.
3. **Nguyên nhân gốc #1 (đã tái hiện bằng gọi hàm thật):** với cây đứt, `environment_opener` chuyển sang chế độ "đếm biến": thấy **hai** biến (`RC_OPENER` và `CLAUDE_CODE_SESSION_ID`) nên coi là mơ hồ và trả `None`, dù cả hai cùng trỏ về một cha. Kết quả đo: cây đứt + cả hai biến → `None`; cây đứt + chỉ `CLAUDE_CODE_SESSION_ID` → `('claude', '9d08fca0-…')`; cây nguyên vẹn + cả hai biến → đúng. Không có cạnh nào cho hai thread `01a26dec…` và `01a26def…` trong sổ quan hệ.
4. **Phát hiện #2, rộng hơn: sổ quan hệ thật không có cạnh Codex nào.** 271 cạnh: Antigravity←Claude 151, Claude←Claude 93, OpenCode←Claude 13, OpenCode←OpenCode 14. **Không cạnh nào có Codex làm con hay làm cha.** Nên "cây chéo mọi CLI" của task 165 chưa thực sự chạy với Codex trên dữ liệu thật, kể cả với cây tiến trình nguyên vẹn. Chưa rõ nguyên nhân: test hiện có (`bridge/tests/test_session_env.py`) chỉ phủ hàm `environment_opener`, chưa phủ đường đầy đủ "tiến trình Codex → phiên con → cạnh".
5. **Điểm yếu liên quan cần kiểm chứng:** việc gán tiến trình Codex vào thread (`resolve` trong `_process_signals`) với `codex exec` (không có `resume <uuid>` trên dòng lệnh) phụ thuộc vào **file rollout tiến trình đang mở** (`native_from_open_files`). Đo 10/10 lần hiện tại thấy mở, nhưng lần đo trước đó PID 73364 không mở rollout nào; Codex có thể đóng file giữa các lượt ghi. Nếu không gán được thì không có `pids[pid] → sid` và không ghi cạnh (log bridge có `child_unknown=1`).
6. **Rollout Codex không chứa thông tin cha** (`originator=codex_exec`, `source=exec`, chỉ có `cwd` và `git`). `state_5.sqlite` có cột `attached_thread_parent_id` và bảng `thread_spawn_edges` nhưng chưa xác minh `codex exec` có ghi vào đó không.

7. **Nguyên nhân gốc #2 đã xác minh (Claude do app/bridge mở → `codex exec` không có cạnh).** Phiên điều phối là `claude -p` do bridge chạy (PID 83603, con của bridge). Tiến trình `codex exec` của task 168 (PID 54476) có cây **nguyên vẹn** (PPID=83603), `environment_opener` trả đúng `('claude','9d08fca0-…')` và `native_from_open_files` trả đúng thread, nhưng vẫn **không có cạnh** sau vài phút. Lý do kép:
   - **Không có wrapper theo dõi cho Codex.** `link-bin` của bridge chỉ có `claude`, `opencode`, `agy` (`rc_bridge.py` ~dòng 1842). Cạnh Claude→Claude/OpenCode/Antigravity trong sổ (93/13/151) đều đi qua các wrapper này. Codex không có.
   - **Đường quét biến môi trường bỏ qua hậu duệ của phiên do bridge chạy.** `excluded_processes(processes, roots)` đánh dấu mọi hậu duệ của runtime do bridge mở là `excluded`, và `process_environments(processes, background_pids | set(excluded))` bỏ qua chúng. Đã đo: `54476 in excluded == True`, `54476 in process_environments(...) == False`. Nên mọi CLI con mà wrapper không bắt (hiện là Codex) của một phiên do app mở đều không bao giờ được ghi cạnh.
8. **Hiện trạng ma trận quan hệ trong sổ thật** (271 cạnh; hàng = con, cột = cha):

   | con \ cha | Claude | OpenCode | Codex | Antigravity |
   |---|---|---|---|---|
   | Claude | 93 | 0 | 0 | 0 |
   | OpenCode | 13 | 14 | 0 | 0 |
   | Codex | 0 | 0 | 0 | 0 |
   | Antigravity | 151 | 0 | 0 | 0 |

   Ô 0 chưa chứng minh là hỏng (có thể chưa từng xảy ra); task phải dựng ma trận đủ 16 ô bằng test cây tiến trình giả và (với các ô khả thi) chạy thật một lượt nhỏ trên máy Mac, rồi ghi vào báo cáo ô nào hoạt động, ô nào không và vì sao.
9. **Bridge đang chạy trên Mac là 1.4.0, không phải 1.5.4 của main** (`~/.local/share/remote-cli/bridge/rc_bridge.py`, sửa lúc 22:23 ngày 12/12). Phần mã quan hệ (task 143) có trong cả hai nên không đổi kết luận trên, nhưng nâng cấp bridge đang bị hoãn; cần ghi nhận khi kiểm tra trực tiếp.

## Hướng sửa

- **Sửa #1:** coi các biến cùng trỏ về một cha là **một** ứng viên, không phải mơ hồ. `RC_OPENER` có dạng `<backend>:<token tài khoản>:<id>` (với Claude) hoặc `opencode:<id>`; chuẩn hoá cả hai nguồn về một khoá cha rồi mới đếm. Chỉ khi các biến chỉ về cha **khác nhau** mới là không xác định. Giữ nguyên quy tắc cây nguyên vẹn: CLI tổ tiên gần nhất thắng biến kế thừa từ CLI xa hơn.
- **Sửa #2 (đã biết chỗ dừng):** thêm wrapper/đường theo dõi cho `codex` (như `claude`/`opencode`/`agy`) hoặc cho đường quét biến môi trường xử lý hậu duệ của phiên do bridge chạy (chỉ cho CLI con wrapper không bắt), không tạo cạnh trùng với wrapper. Lập ca kiểm thử đầu-cuối cho Codex làm con (và làm cha) với cây tiến trình giả, tìm đúng chỗ đường ghi cạnh dừng lại, sửa tại đó.
- **Sửa #5:** nếu cần, thêm nguồn gán tiến trình → thread ổn định hơn (khớp `cwd` của tiến trình với `cwd` của thread cùng thời điểm khởi động, hoặc dữ liệu Codex tự ghi nếu `codex exec` có ghi). Không đoán khi có nhiều ứng viên.
- Không đổi cách mở phiên của người dùng; phải chịu được tiến trình mồ côi (PPID=1), vì lệnh chạy nền kiểu `( … &)`, `nohup`, `setsid` là phổ biến.

## Việc cần làm

1. **Xác nhận lại kết quả điều tra trên máy Mac** (mục trên) bằng test tái hiện đỏ trước khi sửa: cây đứt + hai biến → hiện trả `None`; đường đầy đủ "tiến trình Codex → phiên con → cạnh" cho Codex làm con và làm cha. Tìm đúng chỗ đường ghi cạnh Codex dừng (sổ thật không có cạnh Codex nào) và nêu rõ trong báo cáo. Làm rõ thêm các cặp ngược để chứng minh quy tắc chung: phiên Codex mở `claude -p`, Claude mở OpenCode, OpenCode mở Codex, Antigravity mở CLI khác.
2. **Sửa đường thu cạnh hiện có cho mọi cặp CLI, kể cả tiến trình mồ côi** (PPID=1 do `( … &)`, `nohup`, `setsid`): các biến môi trường cùng trỏ một cha không còn bị coi là mơ hồ; cạnh Codex được ghi; việc gán tiến trình → thread của `codex exec` ổn định (không chỉ dựa vào rollout đang mở). Dùng lại vòng quét hiện có, giữ trong ngân sách tài nguyên của task 163. Không suy đoán: nhiều ứng viên cha khác nhau, cha khác server/dự án hoặc không xác định được duy nhất → không ghi cạnh, phiên ở vị trí độc lập. Cạnh đã ghi giữ qua reconnect, restart bridge, phân trang.
3. **Cạnh còn đúng sau khi tiến trình cha thoát.** Tiến trình con có thể sống lâu hơn tiến trình cha, và phiên con kết thúc sau khi cha idle. Một khi đã ghi cạnh từ lúc cả hai còn sống, giữ nguyên, không mất khi cha thoát. Con mồ côi lúc quét đầu (cha đã thoát trước khi bridge thấy) dùng các nguồn dự phòng của task 165, không đoán.
4. **Hiển thị.** Phiên con hiện lồng dưới đúng cha trong danh sách theo server, theo dự án và danh sách tổng, cho mọi cặp CLI, cả hai chiều Claude ↔ Codex ↔ OpenCode ↔ Antigravity, nhiều cấp (cháu). Nhãn CLI, trạng thái và hành động mở đúng node. Không nhân đôi, không tạo vòng. Hai phiên con cùng cha đều phải hiện.
5. **Dọn nhãn gây hiểu nhầm** nếu thấy: phiên con đang chạy do cha mở hiện "Đang chạy ở terminal" và "Workflow" là đúng nguồn nhưng phải cho người dùng biết nó thuộc cha nào ở dòng của cha (ví dụ số con đang chạy), theo cách đã có của task 154/157/165 mà không thiết kế lại giao diện.

## Phạm vi

- `bridge/rc_bridge.py` và test bridge (quét tiến trình, ghi cạnh, ledger).
- `app/lib/core/bridge/`, `app/lib/core/agents/`, `app/lib/features/lanes/` và test trực tiếp liên quan. Dùng lại cấu trúc cây của task 165.
- Không đổi thiết kế giao diện, không thay sổ quan hệ, không suy đoán cạnh khi thiếu bằng chứng.

## Tiêu chí nghiệm thu

- Báo cáo giải thích đúng hai nguyên nhân (cây đứt + hai biến bị coi là mơ hồ; sổ thật không có cạnh Codex nào) kèm bằng chứng đã che secret.
- Test bridge với cây tiến trình giả (không cần CLI thật), gồm cây đứt PPID=1, cho mọi cặp cha–con giữa bốn CLI và cháu qua nhiều CLI: cạnh được ghi đúng, đúng một lần, đúng khoá cha.
- Test an toàn: nhiều ứng viên cha, tiến trình cha đã thoát, cha khác server hoặc dự án, trùng tiêu đề, PID tái sử dụng; không ghi cạnh sai và không tạo vòng.
- Test sống còn: restart bridge, reconnect, phân trang, con tới trước cha qua sự kiện; cạnh giữ nguyên, không nhân đôi phiên.
- Test app: phiên con lồng dưới cha ở danh sách theo server và tổng, hai con cùng cha đều hiện, nhãn và trạng thái đúng.
- Kiểm tra trực tiếp sau triển khai được phép: phiên điều phối Claude `wsm01` hiện hai phiên Codex của task 166 và 167 là con.
- Quét thêm không làm tăng tải vượt ngân sách của task 163. `flutter analyze`, `dart format`, test của file liên quan và test bridge liên quan xanh.

## Ngoài phạm vi

Thay cơ chế mở phiên của app, can thiệp vào cách các CLI tự mở tiến trình con, và khôi phục cạnh cho các phiên đã kết thúc từ trước khi không còn bằng chứng.
