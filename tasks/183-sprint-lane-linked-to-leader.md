---
id: "183"
title: Lane của sprint (cook2-S32-05…) phải được nhận là con của leader sprint, để app không lưu trữ leader khi lane còn chạy
phase: 6
depends: ["181", "182"]
---
## Yêu cầu người dùng (2026-12-23)
Leader S32 bị lưu trữ khi lane S32-05 còn chạy; S32-05 không nằm trong cây của S32.

## Bằng chứng thật (Mac, 2026-12-23)
- Leader OpenCode `ses_d60e4ed6…` (`cook2-S32`, thư mục `…/spamkt-cook2-s32`) có `time_archived` lúc 15:35:21, bridge `session_flags.archived=0` và `sessions.auto_archive count=0`: người lưu trữ là app (task 085, PATCH thẳng server OpenCode), không phải bridge.
- Lane `cook2-S32-05` (thư mục `…/spamkt-cook2-s32-05`) chạy qua `cook2-runner.sh S32-05` (ppid=1), môi trường **không có** `OPENCODE_SESSION_ID`, chỉ có `CLAUDE_CODE_SESSION_ID` lạc của phiên Claude khác. Task 181 (cạnh từ môi trường) không phủ ca này.
- App đã hỏi bridge trước khi lưu trữ qua `POST /session-links/check` (`app/lib/features/lanes/session_tree_guard.dart`); bridge không có cạnh nên trả không giữ.
- Bằng chứng không cần phụ thuộc runner: tên phiên `cook2-<SPRINT>-<NN>`, thư mục worktree `<repo>-cook2-<sprint>-<NN>` đứng cạnh `<repo>-cook2-<sprint>` của leader; bridge đã có `_sprint_matches` và `attach_policy.is_leader` (bảo vệ khi tiến trình đang `busy`). File `<repo>/…/.cook2/<SPRINT>/runner/leader-native.json` của runner ghi phiên leader hiện tại.

## Yêu cầu
1. Bridge nhận lane là con của leader sprint theo bằng chứng có thật, theo thứ tự: (a) cạnh sẵn có từ 181/086 thắng; (b) khớp sprint: thư mục lane khớp `_sprint_matches` với thư mục leader **và** phiên leader tồn tại, hiện hoạt động trong khoảng nhận diện cạnh (cùng cách chọn của 181, không đoán khi nhiều leader ứng viên). Không đọc file ngoài thư mục dự án của chính phiên và không đọc secret.
2. Khi lane còn chạy (tiến trình sống, busy, hoặc chưa đóng theo 086), leader được giữ ở `/session-links/check` và ở mọi đường lưu trữ tự động của bridge; lane đóng xong thì leader tính lại 5 phút (quy tắc 086 bottom-up). Quan hệ suy ra này bền qua restart, hiển thị trong cây phiên của app như cạnh thường.
3. Cạnh suy ra được ghi đánh dấu nguồn (`inferred: sprint`) để người sửa lỗi phân biệt; không ghi đè cạnh thật.
4. Nếu app không hỏi được bridge (lỗi/timeout) khi sắp PATCH lưu trữ phiên OpenCode thì **giữ nguyên, không lưu trữ** (kiểm tra `session_tree_guard.dart`; chỉ sửa nếu hiện đang lưu trữ khi không hỏi được).
5. Phiên không thuộc sprint không bị ảnh hưởng. Người dùng vẫn lưu trữ thủ công được.

## Phạm vi
`bridge/rc_bridge.py` (quan hệ/`relation_check_result`/`_sprint_matches`), `bridge/tests/**`, `app/lib/features/lanes/session_tree_guard.dart` và test của nó nếu cần, `docs/multi-cli/SESSION_COMPLETION.md`. Không sửa repo spamkt.

## Kiểm thử
- Leader `…-s32` + lane `…-s32-05` đang chạy, không có cạnh: check giữ leader; lane đóng → leader chỉ đủ điều kiện sau 5 phút.
- Hai leader ứng viên / không có leader hiện hoạt động: không suy cạnh, giữ cha nếu đã biết nhưng không đoán.
- Lane khác sprint (`s31`) không nối vào `s32`.
- Restart bridge vẫn còn quan hệ. Cạnh thật ưu tiên hơn cạnh suy ra.
- App: không hỏi được bridge → không PATCH lưu trữ.
- Test không phụ thuộc biến `CLAUDE_*`/`RC_*` của phiên chạy test.

## Tiêu chí nghiệm thu
Test mới và test liên quan xanh; báo cáo nêu trường hợp không nhận diện được. (Một lượt verify chung do người điều phối chạy sau.)
