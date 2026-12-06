---
id: "069"
title: Tự đóng và lưu trữ phiên hoàn tất cho mọi CLI, độc lập workflow
phase: 6
depends: ["057", "066"]
---

## Mục tiêu
Áp dụng trên cả macOS và Linux cùng vòng đời hoàn tất → đóng transport do bridge sở hữu → lưu trữ
cho OpenCode (v1/v2), Claude Code và Antigravity. Giữ hội thoại để khôi phục
hoặc gửi lượt tiếp theo. Không suy luận hoàn tất từ nội dung trả lời hoặc
thời gian im lặng.

## Bằng chứng server HP (2026-12-06)
- Claude 2.1.337: `claude agents --json` bỏ job done khỏi danh sách;
  `--all` vẫn trả s24-06-per-phase-sessions với state=done. `stop` giữ
  hội thoại; `rm` còn có thể xoá worktree nên không dùng làm archive.
- Registry Claude trên Linux ghi procStart bằng `/proc/<pid>/stat` field 22
  (clock ticks), không phải Unix timestamp.
- Antigravity 1.5.25: ACP session/prompt trả stopReason; conversation clean
  là xoá dữ liệu, không phải archive. Bridge phải lưu cờ archive riêng.
- OpenCode 1.19.6: PATCH /session/{sessionID} hỗ trợ time.archived;
  giao thức v2 dùng archived. Idle không đủ, cần kết quả assistant thành công.

## Phạm vi
- `bridge/rc_bridge.py`, `bridge/tests/test_session_completion.py`,
  `bridge/tests/test_official_state.py`, `bridge/tests/test_auto_archive.py`,
  `bridge/tests/{test_bridge,test_antigravity}.py` (capability complete).
- `bridge/tests/test_headless.py` (giữ bằng chứng finished khi terminal idle).
- `bridge/tests/completion_smoke.py` (kiểm thử qua SSH trong thư mục tạm).
- `app/lib/features/lanes/{session_completion,lanes_controller,session_preferences}.dart`.
- `app/lib/core/bridge/{rc_bridge_client,bridge_session_client}.dart`.
- `app/lib/core/agents/multi_agent_client.dart` (TUI idle không phải lượt busy).
- `app/lib/core/opencode/chat_models.dart` (giữ outcome kết thúc của OpenCode v2).
- `app/test/features/lanes/{session_completion,auto_archive}_test.dart`.
- `app/test/support/fake_lanes.dart` (lịch sử giả không gọi mạng thật).
- `docs/multi-cli/SESSION_COMPLETION.md`, đặc tả này.

## Quy tắc
1. Có bằng chứng CLI đã hoàn tất thành công; không có tool, quyền, câu hỏi,
   tiến trình headless hoặc lượt gửi đang chờ. Lỗi, huỷ, giới hạn token và
   idle đơn thuần không phải thành công.
2. Dùng một bộ điều phối trên app cho mọi backend; xác minh lại trạng thái
   trước khi lưu trữ. Bridge xác minh nguyên tử với phiên bản hoạt động
   cho Claude/Antigravity; OpenCode dùng API native và kiểm tra lại sau PATCH.
3. Bridge đóng transport chỉ của runtime do chính bridge tạo, sau kết quả cuối.
   Tiến trình terminal bên ngoài giữ nguyên quyền sở hữu của CLI.
4. Session được ghim và phiên được người dùng khôi phục được giữ lại.
   Gửi lượt mới vào phiên đã tự lưu trữ thì tự khôi phục.
5. Archive do hoàn tất không bị metadata hoặc phần ghi cuối của cùng lượt
   tự khôi phục. Lưu trữ thủ công tiếp tục giữ nguyên theo task 066.
6. Đọc tín hiệu đang sống đúng trên Linux và macOS; không bỏ qua xác minh PID.
7. Không thay đổi workflow, không xoá transcript/worktree, không thêm dependency.

## Kiểm tra
Kiểm thử hồi quy bằng dữ liệu giả cho ba backend, kết quả lỗi/huỷ/giới hạn,
tool/quyền/câu hỏi/todo còn chờ, lượt mới chen giữa kiểm tra và archive,
metadata đến muộn, khôi phục, ghim, reconnect và Linux PID reuse.
Chạy test liên quan, scripts/verify.sh một lần cuối; build iOS Simulator sau xanh.
