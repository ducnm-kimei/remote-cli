---
id: "067"
title: Chỉ hiện một loading khi kéo làm mới và bỏ dòng nhắc tự lưu trữ
phase: 6
depends: ["066"]
---

## Mục tiêu
Sửa hai phản hồi giao diện từ bản mobile có task 066 trên Iporn 14 Pro:
1. Kéo xuống làm mới danh sách session chỉ hiện một chỉ báo loading.
2. Bỏ hẳn dòng “Tự lưu trữ sau 5 phút không hoạt động” đang chiếm một hàng riêng.

## Bối cảnh
- `GlobalLanesScreen` có `RefreshIndicator` và hàng `_scanning` chứa `CupertinoActivityIndicator`/“Đang quét…”, gây trùng loading.
- `LanesScreen` có `RefreshIndicator` và `LinearProgressIndicator` theo `state.isLoading`, có thể trùng trong lần làm mới thủ công.
- `AutoArchiveServerInfo` đang được chèn vào cả hai màn danh sách.
- Quyết định này thay yêu cầu cũ của task 060: bỏ chú thích khỏi màn danh sách, không chuyển lên cạnh tiêu đề Chat.
- Ảnh đính kèm chưa đọc được trong phiên điều phối; đặc tả dựa trên mô tả của người dùng và mã sau task 066.

## Phạm vi
- `app/lib/features/lanes/global_lanes_screen.dart`.
- `app/lib/features/lanes/lanes_screen.dart`.
- `app/lib/features/lanes/auto_archive_server_info.dart`: dọn widget/provider nếu hết sử dụng.
- Test liên quan trong `app/test/features/lanes/`, chỉ sửa/thêm test cần thiết cho hai hành vi.
- `tasks/067-single-refresh-loading-remove-archive-note.md`: đặc tả và kết quả kiểm tra.

## Yêu cầu chi tiết
1. Kéo xuống làm mới chỉ hiện vòng loading của thao tác kéo; bỏ hàng “Đang quét…” và không hiện thêm thanh loading của cùng lần làm mới.
2. Giữ đầy đủ `scanAndRefresh()`: chọn server thì chỉ quét server đó, Tất cả thì quét các server ready. Giữ chặn quét chồng khi kéo liên tiếp.
3. Giữ danh sách hiện tại trong lúc quét. Loading kết thúc khi thành công hoặc lỗi; lỗi vẫn hiển thị và lần kéo tiếp theo hoạt động. Giữ loading của lần tải đầu/thao tác độc lập.
4. Bỏ hẳn hàng `AutoArchiveServerInfo` khỏi cả hai màn, kể cả “Tự lưu trữ sau N phút không hoạt động” và “Tự lưu trữ đang tắt”. Không để padding/khoảng trống thay thế hoặc đưa vào tiêu đề.
5. Chỉ sửa hiển thị; giữ cài đặt, protocol và hành vi archive tự động/thủ công của task 057/066.
6. Cập nhật test cũ, ưu tiên mở rộng test sẵn có; kiểm chứng vòng đời bất đồng bộ thực tế, không thêm golden/test chỉ lặp cấu trúc widget.

## Tiêu chí nghiệm thu
- Widget test giữ request bằng `Completer`: trong lúc kéo chỉ có một chỉ báo, danh sách cũ còn và mỗi server liên quan nhận đúng một lượt quét.
- Khi request hoàn thành/lỗi, loading biến mất và có thể kéo lại.
- Không có chú thích archive với giá trị 5, 0 và chưa có thông tin ở cả hai màn; không thừa hàng/overflow trên màn điện thoại.
- Test archive có sẵn, đặc biệt hồi quy task 066, tiếp tục xanh.
- `flutter analyze`, test liên quan xanh; `scripts/verify.sh` chạy một lần cuối, chỉ chạy lại sau khi đỏ và đã sửa.
- Sau verify xanh, chạy `flutter build ios --simulator --debug` một lần; ghi rõ kết quả/lỗi môi trường.

## Ghi chú thực thi
- Worktree duy nhất: `/Users/nguyenduc/Workspace/remote-cli/.worktrees/067`, bắt đầu tại `14bb709` (`origin/main`, đã có task 066).
- Không commit/push/merge; phiên điều phối xử lý tích hợp sau review.
- Chọn cách ẩn thanh tiến trình bằng trạng thái thao tác kéo ở UI; giữ nguyên controller.

## Ngoài phạm vi
Bridge/server, protocol, logic auto-archive, controller làm mới, task 059/061/063, dependency mới, thiết kế khác, cài app lên thiết bị thật và mọi checkout khác.

## Kết quả thực hiện và kiểm tra
- Đã bỏ hàng “Đang quét…” ở `GlobalLanesScreen`, giữ cờ chặn kéo liên tiếp và chờ đủ `scanAndRefresh()` của các server được chọn/ready.
- `LanesScreen` theo dõi vòng đời thao tác kéo bằng `try/finally`, chỉ ẩn thanh tiến trình trong thao tác này; lần tải đầu và refresh độc lập vẫn hiện thanh tiến trình.
- Đã bỏ hẳn hàng thông tin tự lưu trữ ở cả hai màn và xoá widget/provider không còn được dùng. Không có padding/hàng thay thế.
- Test sử dụng controller thật với bridge fixture và `Completer` cho cả giai đoạn quét/tải snapshot: kiểm tra một loading, giữ hàng cũ, không quét chồng, đúng server, hoàn thành/lỗi/thử lại.
- Kiểm tra hai màn và bộ lọc Tất cả ở kích thước 393×852 với metadata 5, 0 và thiếu thông tin: không có chú thích, vị trí hàng không đổi, không overflow.
- `flutter analyze --no-pub`: xanh, không có issue.
- `flutter test --no-pub test/features/lanes/global_lanes_screen_test.dart test/features/lanes/lanes_screen_test.dart test/features/lanes/auto_archive_test.dart test/features/lanes/cleanup_test.dart test/features/lanes/completed_sessions_screen_test.dart test/features/lanes/multi_cli_screen_test.dart`: 59 test xanh, bao gồm hồi quy task 066 qua PATCH/SSE/refresh và khôi phục chủ động.
- `scripts/verify.sh`: **VERIFY: OK**. Định dạng 304 file không đổi, analyze xanh; Flutter 1.106 test đạt, 2 bỏ qua; Python chạy 169 test trong 213,093 giây, `OK (skipped=3)`.
- Lượt verify đầu bị công cụ dừng vì timeout 60 giây khi test vẫn đang chạy. Đã sửa cách gọi sang chạy nền có log trong `app/build/task-067-verify.log` để hoàn thành lượt kiểm tra cuối nêu trên.
- `flutter build ios --simulator --debug`: chạy một lần sau verify xanh, **thành công**, Xcode build 45,0 giây. Artifact: `app/build/ios/iphonesimulator/Runner.app`; log: `app/build/task-067-ios-build.log`.
- `git diff --check`: xanh. Thay đổi chỉ nằm trong phạm vi task; không thêm dependency.
- Không còn lỗi kiểm tra. Chưa kiểm thử trên thiết bị thật (ngoài phạm vi); không commit/push/merge.
