---
id: "140"
title: Bridge tự truy vết phiên nào mở phiên nào, cho mọi CLI (không dựa vào workflow)
phase: 1
depends: ["134"]
---
## Mục tiêu
Bridge tự biết phiên nào mở phiên nào, để app (task 141) dựng cây. **Không** dựa vào tên thư mục, sprint hay script của dự án (người dùng chốt, 2026-12-10).

## Nguồn chính cho Claude: dòng `derived-from` trong transcript (đo 2026-12-10, ưu tiên hơn mọi mục bên dưới)
`{"type":"derived-from","sessions":[{"id","type","via",…}]}`. Bridge hiện **chưa đọc**.

| Đo trên Mac, đúng chuỗi workflow | `via` | trỏ tới |
|---|---|---|
| task `--bg` do runner tách riêng mà leader gọi | `launch` | leader |
| phase `claude -p` (có lưu transcript) | `subprocess` | task |
| leader được đánh thức bằng `--bg --resume` (**id mới**) | `fork` | leader cũ |
| leader mở từ terminal | (không có) | gốc |
| Claude do Codex/OpenCode mở | (không có) | dùng cách ở mục "Mọi CLI" |

Trên HP: `via=launch` khớp roster 5/5; có phiên mang nhiều dòng `launch` (mục khớp roster không phải lúc nào cũng là duy nhất) và có cả `via=compact`.

- Cha = `launch`/`subprocess`. `fork`/`compact` là **nối tiếp** cùng một nút: con của id cũ chuyển sang id mới nhất.
- Nhiều dòng `launch`: xác định bằng test thứ tự nào là hiện hành trước khi chọn.
- Phase chạy `--no-session-persistence` không có transcript: dùng cây tiến trình (đã chạy được).
- Với chuỗi toàn Claude không cần đọc biến môi trường, roster hay plugin. `daemon/roster.json` chỉ là nguồn dự phòng.

## Nguồn truy vết
| Cách mở | Nguồn | Hiện bridge |
|---|---|---|
| `claude --bg` (kể cả qua script, `systemd-inhibit`) | `<config>/daemon/roster.json` → `workers.<id>.dispatch.env.CLAUDE_CODE_LAUNCHED_BY_SESSION_IDS` | **chưa đọc** |
| tiến trình con trực tiếp (`claude -p`, `codex exec`, `opencode run`, `agy`) | xem bảng "Mọi CLI" | một phần (cây tiến trình) |
| subagent | thư mục transcript | đã có |

Đã đối chiếu trên HP (chỉ đọc): 6/6 phiên nền trong roster có giá trị này; ba trường hợp khớp với `CLAUDE_CODE_SESSION_ID` của runner đang chạy. Đây là định dạng nội bộ, không có tài liệu, có thể đổi theo phiên bản. Roster chỉ giữ phiên nền còn sống, nên bridge phải lưu lại khi thấy.

## Đã điều tra (Claude Code 2.1.341, cùng bản với server HP)
Chạy `claude -p` thật trên Mac:

| Cờ | `sessions/<pid>.json` khi đang chạy | Transcript |
|---|---|---|
| `--no-session-persistence` | có (`kind: interactive`, `entrypoint: sdk-cli`) | không |
| có lưu | có (như trên) | có, còn sau khi xong |

Phát lại ba cấp trên code bridge của `main`, HOME cô lập, tiến trình giả:

| Trường hợp | Đang chạy | Nội dung | Sau khi xong | Cha của phase |
|---|---|---|---|---|
| Không lưu (như `phase.sh` hiện nay) | có trong danh sách, tên "Claude Code" | 0 tin | biến mất | đúng phiên task |
| Có lưu, không `--session-id` | có | có | còn | đúng phiên task |
| Có lưu + `--session-id` | có | có | còn | đúng phiên task |

- Cha của phase đến từ cây tiến trình (`parentSessionId`). `--session-id` không cần.
- Task và leader hiện **không có cha** trong bridge: phiên `bg` do daemon sinh.
- Cạnh trong `relations.sqlite3` không đổi được cha (`opened` là khóa chính) và chặn lưu trữ/đóng cha.
- Chưa quan sát một lượt phase thật trên HP: nếu `phase.sh` được tách khỏi phiên task (`nohup`/`setsid`) thì cây tiến trình đứt.

## Mọi CLI (người dùng yêu cầu, 2026-12-10): đã đo bằng phiên thật gọi chéo trên Mac
Claude 2.1.341, Codex 0.161.0, OpenCode 1.19.6, Antigravity 1.5.25. Bộ quan sát đứng ngoài, đối chiếu với id do từng CLI báo.

**Tiến trình con trực tiếp** (`claude -p`, `codex exec`, `opencode run`, `agy -p`): 12/12 cặp (người mở Claude, Codex, OpenCode × 4 CLI) lấy đúng cả cha lẫn con.

| CLI | Cha: biến đọc từ môi trường tiến trình con | Id của phiên con lấy từ |
|---|---|---|
| Claude | `CLAUDE_CODE_SESSION_ID` | `sessions/<pid>.json` |
| Codex | `CODEX_THREAD_ID` | file `rollout-*.jsonl` tiến trình đang mở |
| OpenCode | `RC_OPENER` do plugin `shell.env` đặt (không có plugin thì không có id) | plugin `chat.message` báo `pid` + `sessionID` |
| Antigravity | `ANTIGRAVITY_CONVERSATION_ID` | file hội thoại tiến trình đang mở |

- Antigravity làm người mở: lệnh con thừa hưởng đúng id (5/5), nhưng sandbox của `agy -p` chặn khởi động Claude/Codex (và không cho OpenCode/agy ghi dữ liệu), kể cả khi `--settings` tắt `enableTerminalSandbox`.

**`claude --bg`**
- Claude mở: `CLAUDE_CODE_LAUNCHED_BY_SESSION_IDS` trong roster đúng.
- Codex/OpenCode mở: giá trị rỗng (`,`).
- **Không được đọc môi trường tiến trình phiên `bg`**: nó là môi trường của người khởi động daemon. Đã đo: A mở với dấu 1111, sau đó B (terminal sạch) và C (dấu 2222) đều mang 1111.
- Hệ quả: lệnh con của một phiên `bg` có thể mang biến cũ của CLI khác. Chọn biến theo CLI **gần nhất** trong cây tiến trình; cây đứt và có nhiều biến thì không đoán.

**Chưa đo:** Linux (`/proc`; mới đo bằng `ps eww`/`lsof` trên macOS); phiên chạy trong server dùng chung (OpenCode server, Codex app-server, tức phiên mở từ app); phiên tương tác (TUI); bắt tiến trình `claude --bg` ngắn hạn.

- Đọc "ai mở" cần đọc môi trường tiến trình con (bridge hiện cố ý không đọc). Chỉ lấy đúng các biến trên, không log. **Chờ người dùng đồng ý.**

### Yêu cầu thêm
- Bridge tự cài/gỡ plugin OpenCode nhỏ (`shell.env` đặt `RC_OPENER=opencode:<sessionID>`, xóa biến người mở thừa hưởng), không đè plugin của người dùng.
- Điều tra và có bằng chứng cho mục "Chưa đo" trước khi viết code cho mục đó; ô nào không truy được thì phiên hiện ở gốc, không đoán theo thư mục hay thời gian.
- Test đủ các cặp người mở × phiên được mở đã hỗ trợ.

## Full OpenCode (`workflow-stable-ocfull`): đã đo trên Mac đúng lệnh của `oc-backend.sh`/`opencode.sh`
| Cặp | Cách truy | Kết quả |
|---|---|---|
| terminal → leader | môi trường không có biến nhận diện | gốc |
| leader → task (runner tách riêng) | `OPENCODE_PID` trong môi trường tiến trình task = pid của leader; cây tiến trình **đứt** | đúng |
| task → phase (`clean_env`) | biến bị xóa; dùng cây tiến trình | đúng |
| id phiên của mỗi tiến trình | file stdout (fd 1) của tiến trình chứa `sessionID` | đúng cả ba |

- Bridge phải ghi `pid → sessionID` khi leader còn sống; leader thoát trước khi bridge thấy thì mất cạnh.
- `--pure` không nạp plugin: leader/task không dùng được plugin `shell.env`/`chat.message`.
- Mỗi lượt của runner là một `opencode run` không `--session`: **không có dấu nối** giữa phiên leader cũ và mới. `oc_sweep` còn xóa phiên đã xong.
- Phiên phase lưu ở `~/.local/share/opencode-workflow-stable` (thư mục dữ liệu riêng), server OpenCode dùng chung không thấy nội dung.
- **Chưa đo:** `bwrap` trên Linux (`--unshare-pid`), đọc `/proc/<pid>/fd` và `environ`; bridge hiện có liệt kê các phiên `opencode run` này hay không; `wfoc` (Claude điều phối, OpenCode viết code).

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/*`, tài liệu bridge.

## Yêu cầu chi tiết
1. Quét `daemon/roster.json` của mọi tài khoản đã biết (khi file đổi và theo chu kỳ), ghi cạnh người mở → phiên mới vào sổ quan hệ bền. Người mở có thể thuộc tài khoản khác: tìm đúng tài khoản theo id; không tìm được hoặc nhiều hơn một thì không đoán.
2. File này chứa thông tin đăng nhập: chỉ lấy đúng khóa trên cùng `sessionId`/`cwd`; không log, không lưu phần còn lại.
3. Nhiều id trong giá trị: thứ tự chưa kiểm chứng (mới thấy một id). Kiểm bằng phiên lồng nhiều cấp trước khi chọn.
4. Thiếu file, thiếu khóa hoặc định dạng lạ: bỏ qua, ghi một dòng log, danh sách phiên vẫn chạy.
5. `treeParentId` (chỉ để hiển thị, luôn gửi, `null` khi là gốc): lấy từ cạnh đã ghi hoặc `parentSessionId`. Cha đã được thay bằng phiên mới cùng thư mục và cùng người mở (như task 135) thì trỏ sang phiên mới; không sửa sổ quan hệ.
6. Không tạo vòng lặp, không tự làm cha chính mình; resume không đổi người mở.
7. Có capability `sessionTree`.
8. Cạnh trong sổ làm phiên cha được giữ lại khi còn con đang mở: giữ hành vi này và có test.

### Không đóng cha khi con còn việc (người dùng yêu cầu, 2026-12-10)
Hiện trạng trên `main`: đường tự động (tự hoàn tất, hết hoạt động, bị thay thế, `bulk`, `handoff`) đã kiểm `relation_protected`; lưu trữ tay và đóng `force` **không** kiểm. Bảo vệ chỉ biết cạnh có trong sổ, nên leader → task hiện không được bảo vệ.

- "Còn việc": đang chạy, chờ người dùng (quyền/câu hỏi), còn tin trong hàng đợi, còn việc nền, hoặc không xác định được; tính cả cháu.
- Đường tự động không bao giờ đóng cha khi hậu duệ còn việc; có test cho từng đường.
- Phiên nối tiếp (`fork`/`compact`) kế thừa bảo vệ: con của leader cũ giữ cả leader mới.
- **Người dùng đóng cha thì đóng cả cây** (người dùng chốt, 2026-12-10): bridge đóng mọi hậu duệ từ lá lên gốc (kể cả đang chạy, cùng đường an toàn `force`), rồi mới đóng cha. Bao gồm phiên nối tiếp (`fork`/`compact`). Chỉ theo cạnh đã ghi, không đoán. Một con đóng lỗi thì vẫn đóng các con khác, giữ cha lại và trả danh sách lỗi. Đóng một con không ảnh hưởng cha và anh em.
- Phiên đã đóng được ghi dấu bền `~/.local/state/remote-cli/closed/<sessionId>` (file rỗng, quyền 0600) để script ngoài biết đây là đóng có chủ ý. Runner của `cook2` hiện mở phiên mới sau 5 phút khi phiên dừng mà chưa xong (tối đa 3 lần); người dùng tự sửa runner để đọc dấu này.
- Không chặn được lệnh ngoài bridge (`claude stop` của script workflow).

## Tiêu chí nghiệm thu (kiểm tra được)
Roster giả: ghi đúng cạnh; worker biến mất rồi bridge khởi động lại vẫn còn cạnh; mở từ terminal không có phiên → là gốc; thiếu/sai định dạng không lỗi; không có thông tin đăng nhập trong log hay DB; phiên cha được thay thì con hiện dưới phiên mới.

## Ngoài phạm vi
Giao diện (task 141), sửa script workflow, đổi chính sách attach, sửa `track_background` (không cần cho việc truy vết này).
