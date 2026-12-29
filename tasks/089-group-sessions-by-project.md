---
id: "089"
title: Nhóm session theo thư mục dự án (gộp worktree) và tạo session mới chỉ ở thư mục dự án
phase: 6
depends: ["085"]
---
## Yêu cầu người dùng (2026-12-07)
Gom các session cùng một dự án lại với nhau, không để một danh sách chung. Không phân theo worktree, chỉ theo thư mục dự án. Tạo session mới cũng chỉ ở thư mục dự án, không đến từng worktree.

## Yêu cầu
1. Danh sách session (màn chung nhiều server và màn một server; điện thoại và iPad) chia nhóm theo dự án. Khoá nhóm = server + đường dẫn thư mục dự án gốc, không chỉ tên thư mục (hai dự án trùng tên không gộp).
2. Worktree thuộc nhóm dự án gốc, cho mọi CLI. Nhận cả `<dự án>/.worktrees/<x>` (đã có trong `models.dart`, `project_label.dart`), `<dự án>/.claude/worktrees/<x>` và git worktree nằm ngoài thư mục dự án khi server cho biết được dự án gốc; không xác định được thì để riêng, không đoán theo tên. Dùng một hàm chuẩn hoá duy nhất.
3. Mỗi nhóm có tiêu đề (tên, đường dẫn khi trùng tên), số session, số đang chạy/chờ, thu gọn được và nhớ trạng thái. Nhóm có session cần chú ý hoặc hoạt động mới nhất xếp trên. Session ghim giữ khả năng thấy ngay. Tìm kiếm, bộ lọc, phân trang, lưu trữ vẫn đúng.
4. Màn tạo session: chỉ liệt kê thư mục dự án (gộp trùng, không có worktree); tạo ở thư mục gốc cho mọi CLI. Nhập đường dẫn tay trỏ vào worktree thì đổi về gốc và nói rõ. Nút tạo ở tiêu đề nhóm chọn sẵn dự án đó.
5. Session đang có trong worktree giữ nguyên `directory` thật khi mở, gửi tin, lưu trữ (chỉ đổi cách nhóm). Không đổi luồng bàn giao/tiếp tục: các luồng đó vẫn ở đúng thư mục của session nguồn.

## Phạm vi
`app/lib/features/lanes/**`, màn tạo session, `app/lib/core/agents/project_label.dart`, `app/lib/core/opencode/models.dart`, `bridge/rc_bridge.py` chỉ nếu cần trả dự án gốc, test tương ứng.

## Kiểm thử và nghiệm thu
Test: gộp ba kiểu worktree; trùng tên khác đường dẫn; nhiều server, nhiều CLI; tạo session luôn ở gốc; session worktree vẫn thao tác đúng thư mục; thu gọn bền qua restart. `scripts/verify.sh` xanh; `flutter build ios --simulator --debug` thành công.
