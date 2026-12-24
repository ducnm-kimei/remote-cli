---
id: "114"
title: Danh sách phiên tối đa 50 mỗi account, tự lưu trữ sau 5 phút, gộp worktree vào repo
phase: 1
depends: []
---
## Mục tiêu
Người dùng chốt (2026-12-08) cách hiển thị danh sách phiên. Task này thay các quy định cũ của task 105 (tắt tự lưu trữ) và 108 (lưu trữ chỉ hiện 1 giờ).

## Phạm vi
`bridge/rc_bridge.py`, `bridge/tests/`, `app/lib/`, `app/test/`, `docs/multi-cli/SESSION_COMPLETION.md`.

## Điểm bắt đầu
- Bridge: `session_page` (~dòng 6535), `ClaudeFiles.sessions` (~2692), `auto_archive` (~5724), `auto_archive_minutes` (~4539, và `--auto-archive-minutes` cuối file), Codex `archive_inactive`/`session_page` (~4333), phần tính gốc repo bằng `git rev-parse --git-common-dir` (~6490).
- App: `lanes_controller.dart` (task 105, commit `e6ff3ce`, đã tắt tự lưu trữ opencode), `session_preferences.dart` (`archivedListRetention`, `isListedArchive`), `core/agents/project_label.dart` (`normalizeProjectDirectory`), `lane_state.dart` (`worktreeRoots`, `worktreeLabel`), `global_lanes_screen.dart`, `lanes_screen.dart`, `core/opencode/opencode_client.dart` (limit 200).

## Yêu cầu chi tiết
1. **Tối đa 50 phiên mỗi account**, mới nhất tới cũ nhất, tính chung cả danh sách chính và Lưu trữ. Áp dụng cho từng account Claude, Codex, và cho Antigravity, OpenCode (mỗi server). Không có cách tải thêm phiên cũ hơn trên màn danh sách. Phiên đang chạy hoặc đang chờ duyệt quyền/trả lời luôn có mặt, kể cả khi ngoài 50. Bridge không đọc nội dung transcript nằm ngoài giới hạn. Không xoá file hay dữ liệu.
   - Màn **Dọn dẹp** (`disk_page`) giữ nguyên phân trang toàn bộ phiên: giới hạn đặt ở đường danh sách, không đặt trong hàm đọc dùng chung.
2. **Tự lưu trữ sau 5 phút im lặng** mọi phiên không đang chạy/chờ: đã dừng, đã hoàn thành, hoặc không hoạt động; mọi CLI, mọi nguồn gốc (app, terminal, worker). Mặc định bật (bridge `--auto-archive-minutes` = 5). Phiên đang chạy hoặc chờ người dùng không bao giờ bị lưu trữ. Giữ hành vi hiện có: người dùng khôi phục thì không bị lưu trữ lại ngay; phiên có hoạt động mới thì quay về danh sách chính; đang mở trong Chat thì không lưu trữ.
3. **Mục Lưu trữ hiện mọi phiên đã lưu trữ trong giới hạn ở mục 1** (kể cả khi tìm kiếm): bỏ giới hạn 1 giờ. Giữ màn hình không giật khi có nhiều dòng.
4. **Chỉ hiển thị repo**: phiên chạy trong git worktree (ở bất kỳ đâu, ví dụ `<repo>/.worktrees/x`, `<repo>/.claude/worktrees/x`, `/private/tmp/y`) gộp vào đúng nhóm repo chính, không có nhóm riêng, không có nhãn "Worktree · …". Chọn thư mục tạo phiên mới chỉ liệt kê repo. Đọc/ghi phiên vẫn dùng thư mục gốc của phiên. Worktree đã bị xoá vẫn nên gộp đúng repo nếu từng biết gốc (lưu lại ánh xạ). Áp dụng cho cả phiên OpenCode.

## Tiêu chí nghiệm thu
- Test: 60 phiên một account chỉ trả 50 mới nhất; hai account mỗi account 50; phiên cũ đang chạy vẫn có mặt; Dọn dẹp vẫn phân trang quá 50.
- Test: mốc 4 phút (giữ) và 6 phút (lưu trữ) cho phiên xong/dừng/nhàn rỗi; phiên đang chạy/chờ không bị lưu trữ.
- Test: phiên lưu trữ hơn 1 giờ vẫn hiện trong mục Lưu trữ.
- Test: worktree ngoài thư mục repo được gộp vào repo; không còn nhãn worktree.
- Test cũ mâu thuẫn với yêu cầu mới được sửa theo yêu cầu mới, không xoá kiểm tra không liên quan.
- `flutter analyze` sạch, test liên quan xanh.

## Ngoài phạm vi
Xoá phiên/transcript; tính năng mới khác.
