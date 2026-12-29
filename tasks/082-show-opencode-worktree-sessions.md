---
id: "082"
title: App không hiện session opencode chạy trong git worktree (task của workflow bị ẩn)
phase: 6
depends: ["037", "069"]
---
## Bối cảnh (người dùng 2026-12-07: "cho opencode chạy mà không thấy session lên app")
Đã xác minh trên server opencode `127.0.0.1:4096` của Mac (opencode 1.19.x):
- Session `task 081: …` có thật, `directory = …/remote-cli/.worktrees/081`, thấy được qua `GET /experimental/session`.
- `GET /project` trả project của repo với `worktree = …/remote-cli/.worktrees/001` (thư mục đã bị xoá) và `sandboxes` gồm 15 thư mục, **có** `.worktrees/081`.
- App chỉ gọi `sessions(project.worktree)` (`lanes_controller.dart` ~890–950) nên bỏ sót mọi session ở `sandboxes` và cả thư mục gốc repo khi nó không phải `worktree` của project.

## Phạm vi
`app/lib/core/opencode/**`, `app/lib/core/agents/**` (phần projects/sessions), `app/lib/features/lanes/**` (gom nhóm/nhãn), test và fake tương ứng. Không đổi hành vi danh sách Claude/antigravity.

## Yêu cầu
1. Danh sách session opencode gồm session ở `worktree`, mọi `sandboxes` và thư mục gốc. Ưu tiên **một** request toàn cục có phân trang (`/experimental/session`) nếu server hỗ trợ; không hỗ trợ thì truy vấn thêm từng sandbox với giới hạn đồng thời. Không làm đồng bộ server chậm đi đáng kể (nêu số request trước/sau).
2. Session trong worktree/sandbox gom dưới đúng project (tên repo, không lấy tên thư mục `001`), có nhãn nhỏ tên worktree.
3. Trạng thái đang chạy, quyền đang chờ, SSE của session trong sandbox hoạt động như session thường (đúng `directory`).
4. Thư mục sandbox đã bị xoá không làm hỏng cả lần tải.
5. Giữ nguyên lưu trữ/tự đóng phiên hoàn tất (057/069): phiên task đang chạy thì hiện, xong thì lưu trữ như hiện nay. Không hiện session tạm ẩn (handoff/onboarding).

## Kiểm thử
- Fake server đúng hình dạng trên: project có `worktree` đã xoá + sandboxes → thấy đủ session, đúng nhóm/nhãn, không trùng.
- Server không có endpoint toàn cục → đường dự phòng vẫn đủ, một sandbox lỗi không mất phần còn lại.
- Test cũ xanh.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo số request mỗi lần đồng bộ trước/sau. Không gây tải nhân tạo, không để lại tiến trình/file tạm.

## Cập nhật 2026-12-07
Người dùng báo session `task 081` **đã hiện** trên app sau một lúc. Code: tải danh sách (v1) chỉ hỏi `project.worktree`, nhưng sự kiện SSE `session.created/updated` vẫn thêm session đang chạy; giao thức v2 hỏi toàn bộ. Vì vậy **bước đầu tiên là tái hiện bằng test**: tải mới (không có SSE) trên v1 với session ở sandbox. Không tái hiện được thì dừng và báo cáo, không sửa. Nếu tái hiện được thì phạm vi là lần tải đầu/làm mới.
