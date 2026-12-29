---
id: "185"
title: Leader không bị đóng khi con đang chạy; phiên con còn câu hỏi chờ chủ dự án không bị tự lưu trữ; phiên luôn nằm đúng cây cha–con
phase: 6
depends: ["181", "182", "183", "184"]
---
## Yêu cầu người dùng (2026-12-23)
1. Leader không được đóng (lưu trữ) khi phiên con đang chạy.
2. Phiên con còn owner-report (câu hỏi chờ chủ dự án chốt) không được tự lưu trữ.
3. Phiên phải nằm đúng cây cha–con.

## Bằng chứng thật (Mac, 2026-12-23, sprint S32 của spamkt)
- Leader OpenCode `ses_d5dd461b…` bị **app** tự lưu trữ lúc 16:33:24 (task 085, PATCH thẳng server OpenCode; bridge `session_flags.archived=0`), rồi runner resume nó 16:35/16:37 nhưng nó vẫn ở trạng thái lưu trữ dù đang hoạt động; câu hỏi cho chủ dự án (`NOTIFY: cook2 S32 cần bạn … Nhắn vào cook2-S32`) nằm trong leader đó nên bị chìm trong mục "Đã lưu trữ".
- Lane `cook2-S32-06` viết `OWNER-REPORT.md` (hai câu hỏi cần chủ chốt) trong thư mục lane `…/spamkt-cook2-s32-06/.cook2/S32-06/OWNER-REPORT.md` (sau khi đóng lane, bản sao ở `…/spamkt/.cook2/lanes/S32-06-state/OWNER-REPORT.md`) rồi bị runner đóng; phiên bị xoá khỏi kho OpenCode (việc xoá/đóng lane do repo spamkt, ngoài phạm vi). Phía app/bridge cần: khi phiên còn câu hỏi chờ chốt thì không bao giờ tự lưu trữ.
- Bridge KHÔNG thể khôi phục/lưu trữ phiên OpenCode: server OpenCode 2.5.1 (cổng 4096) trả `401 Authentication required` cho `/api/session/…` và trả HTML cho `/session/…`; bridge không có mật khẩu (log `sessions.archive_restore … ok=False`). Chỉ **app** có thông tin xác thực. Vì vậy mọi lưu trữ/khôi phục OpenCode phải đi qua app (`lanes_controller.dart`: auto-archive 085 và đoạn khôi phục `'archived': 0` quanh dòng 624).
- Task 181–184 đã đưa cạnh cha–con vào sổ quan hệ của bridge (181 từ môi trường tiến trình, 182 khớp phiên `--standalone`, 183 suy cạnh theo sprint, 184 đọc `session_v2`); bridge hiện 1.5.7.

## Yêu cầu
A. **Leader được giữ khi còn con chạy** (kể cả cháu): mọi đường lưu trữ tự động trong app (085 và các đường tương tự) phải hỏi bridge (`/session-links/check`, `session_tree_guard.dart`) ngay trước khi PATCH; con đang chạy hoặc không hỏi được → giữ nguyên, không PATCH. Kiểm tra lại điều kiện sát trước khi PATCH (không dùng kết quả cũ quá vài giây).
B. **Tự khôi phục**: phiên OpenCode bị tự lưu trữ (không phải thủ công) mà đang hoạt động trở lại (busy/retry, có tin mới sau thời điểm lưu trữ, hoặc có con đang chạy) phải được app bỏ lưu trữ ngay khi kết nối/tải danh sách, bền qua khởi động lại app, không lặp vô hạn (giới hạn thử lại). Phiên người dùng lưu trữ thủ công (cờ thủ công của app/bridge) không bao giờ bị tự khôi phục. Giữ nguyên cách khôi phục thủ công hiện có.
C. **Phiên con còn câu hỏi chờ chủ chốt không bị tự lưu trữ, và giữ luôn tổ tiên của nó**: coi là "còn chờ chốt" khi có ít nhất một trong: thẻ câu hỏi/quyền đang chờ của phiên (OpenCode question/permission chưa trả lời, hoặc `PendingReplyStore` của app còn mục chờ gửi), hoặc thư mục làm việc của phiên chứa file tên đúng `OWNER-REPORT.md` (chỉ kiểm tra **tồn tại**, không đọc nội dung; chỉ trong đúng thư mục `directory` của phiên, không đi lên/xuống thư mục khác, không theo symlink ra ngoài). Bridge trả lý do này trong `/session-links/check` (ví dụ `reason: owner_report`) để app dùng; kiểm tra file phải rẻ (stat), có cache ngắn, không chạy dưới `Bridge.lock`. Phiên bị giữ vì owner-report vẫn cho người dùng lưu trữ thủ công.
D. **Cây cha–con đúng**: mọi phiên con có bằng chứng (181/182/183/184) phải hiện dưới đúng cha trong app (tải danh sách và realtime). Cạnh đã ghi không mất khi phiên con bị xoá khỏi kho OpenCode hoặc đã xong; con đã xoá vẫn không làm cha bị coi là "không có con chưa đóng" sai (088/086: con đã xoá tính là đã đóng). Kiểm tra app dựng cây từ `parentSessionId`/cạnh bridge cho cả phiên OpenCode `--standalone` và phiên lane theo sprint; sửa chỗ app bỏ qua cạnh `inferred`.
E. Tăng `VERSION` bridge lên `1.5.8` nếu đổi bridge (quy tắc: đổi code bridge thì tăng VERSION).

## Phạm vi
`app/lib/features/lanes/**`, `app/lib/core/bridge/**` (client của `/session-links/check`), `bridge/rc_bridge.py` (chỉ lý do owner_report trong check và các đường lưu trữ tự động của bridge), test, `docs/multi-cli/SESSION_COMPLETION.md`. Không sửa repo spamkt, không gọi/khởi động lại bridge hay server OpenCode thật, không đọc nội dung `OWNER-REPORT.md`, không đưa mật khẩu server OpenCode cho bridge.

## Kiểm thử
- Leader + con đang chạy → auto-archive không PATCH; con xong → leader chỉ đủ điều kiện sau 5 phút; không hỏi được bridge → không PATCH.
- Phiên bị tự lưu trữ rồi có tiến trình/tin mới → app khôi phục; bị lưu trữ thủ công → không khôi phục; giới hạn thử lại; bền qua restart app.
- Thư mục phiên có `OWNER-REPORT.md` → không tự lưu trữ phiên, cũng không tự lưu trữ leader/tổ tiên; xoá file → tính lại bình thường; symlink trỏ ra ngoài/thư mục khác không tính; có thẻ chờ trả lời → giữ.
- Cây: phiên con `--standalone`/lane sprint hiện dưới leader; con bị xoá khỏi kho vẫn giữ cạnh; cạnh `inferred` được app dùng.
- Test không phụ thuộc biến `CLAUDE_*`/`RC_OPENER` của phiên chạy test.

## Tiêu chí nghiệm thu
Test mới và test liên quan xanh; báo cáo nêu phần chưa thử trên máy thật. (Một lượt verify chung do người điều phối chạy sau khi người dùng yêu cầu.)
