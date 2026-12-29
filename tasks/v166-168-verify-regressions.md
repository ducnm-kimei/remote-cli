---
id: "v166-168"
title: Sửa lỗi verify trên nhánh tích hợp 166–168
phase: 5
depends: []
---

## Mục tiêu
Người dùng yêu cầu mở Codex sửa bug verify của nhánh tích hợp 166–168. Base là fe03f71, đã gộp ba task. Không làm lại tính năng đã có.

## Phạm vi
Code/test trực tiếp liên quan tới 166–168: app/lib/core/bridge/, app/lib/core/opencode/, app/lib/core/agents/, app/lib/features/chat/, app/lib/features/lanes/, test tương ứng trong app/test/, bridge/rc_bridge.py và bridge/tests/. Không sửa script điều phối, cấu hình, dependency, golden hoặc code ngoài phạm vi.

## Bằng chứng đầu vào
Verify trước: format 414 file không đổi, analyze xanh. Flutter đạt +1753, ~2, -28; dừng tại abort_resume_test với `Cannot close sink while adding stream` / `Cannot add event while adding stream`. Chưa có kết luận verify cuối, không coi bridge đã xanh.
Các ca đỏ đã xác định: bridge_chat_test (automatic bridge permission replies once; Auto access waits through SSE loss; temporary approval progress resets across reconnect; Auto access removes a 404 request; manual 404 stays resolved); chat_controller_test (compaction refuses running sessions and pending permissions); chat_history_test (messages render before a slow auxiliary endpoint finishes); cleanup_test (archive errors are failures; manual tree archive uses shared bridge for codex). Điều tra cả provider dispose/ref trong session_automation.dart và teardown stream của abort_resume_test. Danh sách này không chắc đầy đủ: chạy test file liên quan để tìm lỗi còn lại, không chạy cả bộ trong vòng sửa.

## Yêu cầu / nghiệm thu
- Đọc AGENTS.md; nếu có tasks/166*, 167*, 168* trong worktree thì đọc thêm. Chỉ đọc mục PLAN cần dùng. Tóm tắt ràng buộc ba task: 166 archive thủ công toàn bộ hậu duệ chéo bốn CLI, không động ngoài cây và báo lỗi từng phần chính xác; 167 bridge duyệt quyền, app đặt cờ/hiển thị, cờ đúng khoá session và kế thừa, giữ yêu cầu nhạy cảm hỏi tay; 168 thu cạnh cha–con mọi cặp bốn CLI kể cả cây tiến trình đứt, không đoán khi mơ hồ, cây app giữ qua reconnect/phân trang.
- Tái hiện bằng test liên quan; phân biệt bug code với test chưa cập nhật thiết kế. Không xoá test, bỏ skip, nới assertion hay cập nhật golden chỉ để xanh.
- Giữ thiết kế 167: bridge tự duyệt cho Claude/OpenCode/Codex/Antigravity, app chỉ đặt cờ/hiển thị, không duyệt đôi. Kiểm tra permission.v2.asked nếu đường OpenCode cần nó.
- Test Flutter liên quan, format/analyze xanh; chỉ test file cần sửa, không chạy cả bộ Flutter hoặc scripts/verify.sh. Điều phối sẽ chạy verify gộp đúng một lần sau review; nếu sandbox chặn Flutter ghi rõ chứ không nâng quyền.
- Không commit/push/merge/deploy; không truy cập checkout khác, dữ liệu hội thoại thật hoặc secret.
- Báo cáo: mỗi lỗi → nguyên nhân → file sửa → lệnh test và kết quả thật; liệt kê phần chưa kiểm chứng. Kết thúc bằng mẫu Báo cáo trong AGENTS.md.
