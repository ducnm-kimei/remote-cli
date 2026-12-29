---
id: "045"
title: Dọn session trên mọi server — gom/lưu trữ phiên đã xong (opencode, Claude, Antigravity), sửa tiêu đề và nhãn dự án
phase: 6
depends: ["042"]
---
## Bối cảnh (người dùng 2026-12-06)
"các server được kết nối vào đang gặp tình trạng có rất nhiều session không được dọn, điển hình như máy Mac… tôi cần dọn, tạo task cho phần này."

Đã kiểm tra trên Mac (2026-12-06):
- **opencode**: 66 session, 60 đã archive đúng (do `scripts/ship.sh` → `oc-archive.py`). 6 chưa archive vì 037/038 được merge **ngoài `ship.sh`** nên bước archive bị bỏ qua (đã archive thủ công). Ở các server khác (HP, VC) không có pipeline task → session opencode **không bao giờ được archive**, tích tụ vĩnh viễn.
- **Claude / Antigravity**: bridge liệt kê **mọi** transcript trên đĩa; Claude CLI không có archive. 042 chỉ gom phiên `background` đã xong và phiên cũ >7 ngày; phiên terminal/app vừa xong 10–17 giờ trước vẫn ở danh sách chính (nhãn "Vừa xong").
- **Tiêu đề sai**: `ClaudeFiles.metadata` lấy tin nhắn người dùng đầu tiên làm tiêu đề; khi phiên bắt đầu bằng slash command, tin đầu là `<local-command-caveat>…` hoặc `<command-name>…` do hệ thống chèn → tiêu đề vô nghĩa (7/57 transcript trên Mac).
- **Nhãn dự án "001"**: opencode đặt `project.worktree` = worktree đầu tiên của repo (`…/.worktrees/001`), app hiển thị "001" cho mọi session của repo `remote-cli`.

## Yêu cầu
1. **Tiêu đề Claude**: bỏ qua các tin hệ thống khi lấy tiêu đề (bắt đầu bằng `<local-command-caveat>`, `<command-name>`, `<command-message>`, `<command-args>`, `<local-command-stdout>`, `[Request interrupted`); lấy tin người dùng thật đầu tiên, nếu không có → "Claude Code · <tên thư mục>". Áp dụng cả cache SQLite cũ (metadata đã lưu tiêu đề sai phải được tính lại khi phiên bản trích xuất đổi).
2. **Lưu trữ cho Claude/Antigravity ở bridge (không xoá transcript)**: bridge lưu cờ `archived` theo session trong SQLite của nó (chỉ metadata); `PATCH /sessions/{id}` `{archived: true|false}`; `GET /sessions` mặc định không trả phiên archived, `?archived=1` trả riêng; không đụng/không xoá file transcript của CLI. App dùng cờ này (đồng bộ giữa các thiết bị) thay cho cờ cục bộ khi server hỗ trợ; server bridge cũ → giữ cờ cục bộ như hiện nay.
3. **"Dọn dẹp" trong app** (nút ở Chat, vd trong menu Sửa, và trong màn từng server): xem trước theo bộ lọc rồi lưu trữ hàng loạt các phiên **đã xong/đã dừng** thoả điều kiện chọn được: không hoạt động hơn N giờ/ngày (mặc định 24 giờ; chọn 1 ngày/3 ngày/7 ngày), theo CLI, theo server. Không bao giờ gồm phiên `running`/`waiting`/đang `busy`, phiên được ghim, phiên có tin chưa gửi trong outbox. Hiện số phiên sẽ lưu trữ và cho **hoàn tác** ngay sau khi dọn. Với opencode dùng archive phía server (`updateSession archivedAt`), với Claude/Antigravity dùng mục 2; opencode server cũ không hỗ trợ archive → bỏ qua kèm giải thích.
2b. Lưu trữ không xoá hội thoại: mục "Đã lưu trữ" xem/khôi phục được cho mọi CLI (đã có cho opencode — mở rộng cho bridge).
4. **Gom tự động phiên terminal đã xong**: mở rộng 042 — phiên `finished`/`stopped` (mọi `origin` trừ `app` đang mở gần đây) không hoạt động quá 24 giờ tự gom vào nhóm thu gọn "Đã xong · N" (có thể chỉnh ngưỡng trong Cài đặt: 6 giờ/24 giờ/3 ngày/7 ngày/không bao giờ). Phiên `origin=app` chỉ gom sau 7 ngày như hiện tại.
5. **Nhãn dự án**: hiển thị tên dự án từ thư mục session: nếu đường dẫn chứa `/.worktrees/<id>` thì lấy tên thư mục trước `/.worktrees`; ngược lại basename của thư mục; không dùng `project.worktree` của opencode làm nhãn khi nó là worktree phụ.
6. **`scripts/ship.sh` + `oc-archive.py` chịu được merge ngoài script**: thêm `scripts/oc-archive.py --merged` (hoặc cờ tương đương) tự archive session opencode của mọi worktree/nhánh `task/*` đã có commit `task NNN:` trên `origin/main`, và chạy kèm `status.sh`; ghi chú trong `WORKFLOW.md`: nếu merge tay thì chạy lệnh này. (Phần script/tài liệu: điều phối tự sửa, task này chỉ bắt opencode làm phần app/bridge.)
7. Không xoá dữ liệu người dùng; mọi thao tác dọn đều khôi phục được. Không log tiêu đề/nội dung hội thoại.


## Cập nhật (người dùng 2026-12-06): mục tiêu thật là GIẢI PHÓNG Ổ CỨNG
"lý do khiến máy tôi đầy là các session claude đã xong nhưng không được dọn, tôi muốn app có thể dọn phần đó."

**Số đo thật trên Mac (2026-12-06, đọc kích thước, không đọc nội dung):** dữ liệu session Claude đã xong chiếm tổng cộng ~1,2 GB: transcript `*.jsonl` 148 MB (57 file; 25 file >7 ngày = 56 MB), thư mục con của phiên (`<session-id>/subagents`, `tool-results`) 107 MB, `~/.claude/file-history` 9 MB, và **`~/.claude/jobs` 951 MB — gần như toàn bộ nằm trong một job duy nhất (`jobs/<id>/tmp`: ảnh chụp simulator, log)**. Vậy "dọn session" ≠ chỉ ẩn khỏi danh sách: phần dung lượng đáng kể nằm ở **tạo phẩm đi kèm phiên** (jobs/tmp, subagents, tool-results, file-history, `.claude/worktrees` của agent). Các nguồn chiếm ổ lớn khác trên máy KHÔNG thuộc session và nằm ngoài task này: Xcode DerivedData (đã có bước dọn trong `ship.sh`), `vm_bundles` của Claude Desktop (12 GB), CoreSimulator.

### Yêu cầu bổ sung: "Giải phóng dung lượng" (xoá thật, có kiểm soát)
A. **Ước tính dung lượng theo phiên/nhóm** (bridge, không đọc nội dung): với mỗi phiên Claude, tổng byte của: transcript, thư mục con cùng id, `file-history/<id>`, `session-env/<id>`, `todos` theo id (nếu có), và các `jobs/<job-id>` liên kết; trả trong danh sách (`diskBytes`) hoặc endpoint riêng `GET /sessions/disk?olderThanHours=` (phân trang, cache theo mtime; 10.000 transcript không vượt ngưỡng 037). Antigravity/opencode: nếu xác định rẻ thì làm, không thì để trống.
B. **Màn "Giải phóng dung lượng"** (từ "Dọn dẹp"): liệt kê theo nhóm — "Phiên đã xong cũ hơn N ngày", "Tạo phẩm job (`jobs/*/tmp`)", "Thư mục con phiên (subagents/tool-results)" — mỗi nhóm hiện **số phiên và tổng dung lượng**, sắp theo dung lượng giảm dần, cho chọn từng nhóm/từng mục. Hiện dung lượng ổ trống của server (nếu lấy được qua SSH `df`) trước và sau.
C. **Hai mức an toàn rõ ràng**: (1) *Lưu trữ* (mục 2–3 cũ): ẩn, không xoá, hoàn tác được; (2) *Xoá để giải phóng*: xoá thật **chỉ** các tạo phẩm tái sinh được hoặc phiên đã lưu trữ do người dùng chọn — luôn có xác nhận hiện số mục + dung lượng + "không thể hoàn tác"; transcript `*.jsonl` của phiên chỉ bị xoá khi phiên đã archive **và** người dùng chọn đúng nhóm đó; mặc định ưu tiên tạo phẩm (`jobs/*/tmp`, subagents/tool-results) trước.
D. **Bảo vệ**: không xoá phiên `running`/`waiting`/`busy`, phiên có tiến trình `claude` đang mở file, phiên ghim, phiên đang mở trong app, phiên có outbox chưa gửi, hay job đang chạy (`state.json` chưa kết thúc / mtime < 2 phút); xoá chỉ trong các thư mục đã biết dưới `$CLAUDE_CONFIG_DIR`/`~/.claude*` của đúng tài khoản (037), kiểm tra realpath không thoát khỏi gốc, không đi theo symlink, không chạm `projects` của thư mục khác, không dùng `rm -rf` theo mẫu rộng.
E. **Báo cáo kết quả**: số mục đã xoá, dung lượng giải phóng thực tế (đo trước/sau), lỗi từng mục (không dừng cả lô); không log đường dẫn/tên file nhạy cảm.
F. **Tự dọn có điều kiện (tuỳ chọn, mặc định TẮT)**: cài đặt "Tự lưu trữ phiên đã xong sau N ngày" và "Nhắc dọn khi ổ server dưới X GB trống". Không bao giờ tự xoá thật nếu người dùng chưa bật rõ ràng.

### Kiểm thử bổ sung
- Python: dựng cây `~/.claude` giả (transcript, subagents, tool-results, file-history, jobs/tmp lớn) → `diskBytes` đúng; xoá nhóm "jobs tmp" giải phóng đúng số byte, không động transcript; job đang chạy/phiên busy bị từ chối; đường dẫn symlink/`..` bị từ chối; xoá từng mục lỗi không dừng cả lô; tài khoản khác không bị chạm.
- Dart: màn Giải phóng dung lượng hiện nhóm + dung lượng; xác nhận hiện đủ thông tin; sau xoá hiện số byte đã giải phóng; phiên được bảo vệ không chọn được.
- Thật (Mac này, **chỉ đọc**): chạy ước tính trên `~/.claude` thật và nêu đúng các con số ở trên; **không xoá dữ liệu thật** trong kiểm thử/báo cáo — xoá thật chỉ trên cây giả; người dùng tự bấm xoá trên máy của họ sau khi nhận bản app.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/core/bridge/**`, `app/lib/core/agents/**`, `app/lib/features/lanes/**` (danh sách Chat, Dọn dẹp, Đã lưu trữ, nhãn dự án), `app/lib/features/servers/**` (nút Dọn dẹp theo server, Cài đặt ngưỡng), `app/lib/core/storage/**` (cờ/ngưỡng), `docs/multi-cli/DESIGN.md`, test tương ứng. Làm sau 042 (đã merge); không đụng composer/ảnh (038, 044) và thẻ quyền (040).

## Kiểm thử
- Python: tiêu đề bỏ qua tin hệ thống (caveat, command-name, interrupt); cache cũ được tính lại; `PATCH archived` bền qua restart, `GET /sessions` ẩn/hiện đúng, không động file transcript (mtime/bytes không đổi); phiên đang `busy` không archive được hàng loạt (từ chối có lý do); 10.000 transcript không chậm quá ngưỡng 037.
- Dart: "Dọn dẹp" xem trước đúng số lượng theo ngưỡng/CLI/server, loại phiên đang chạy/chờ/ghim/có outbox; lưu trữ → hoàn tác khôi phục; "Đã lưu trữ" liệt kê và khôi phục được cho opencode và bridge; server cũ (không có `archived`) dùng cờ cục bộ; ngưỡng tự gom; nhãn dự án cho đường dẫn `.worktrees/NNN`, thư mục thường, `/`.
- Thật (Mac này, chỉ đọc + hoàn tác được): chạy xem trước "Dọn dẹp" trên dữ liệu thật, nêu số phiên theo CLI/trạng thái trong báo cáo (không nêu nội dung); kiểm tra tiêu đề của 7 transcript bị sai đã sửa.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo nêu số phiên có thể dọn trên Mac theo từng CLI, và xác nhận dọn/hoàn tác không mất dữ liệu.

## Ngoài phạm vi
- Xoá vĩnh viễn transcript/session; dọn tệp ảnh đính kèm trong `.remotecli-attachments` (task riêng nếu cần).
- Tự dọn khi app đóng (chạy nền phía server).
