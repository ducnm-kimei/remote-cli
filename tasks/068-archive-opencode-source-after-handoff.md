---
id: "068"
title: Lưu trữ phiên opencode cũ sau khi tóm tắt context và bàn giao sang phiên mới
phase: 6
depends: ["011", "066"]
---
## Mục tiêu
Sau khi app tóm tắt context, mở phiên opencode mới và gửi bàn giao thành công, phiên cũ phải được lưu trữ trên server và rời danh sách chính. Người dùng không cần tự đóng/lưu trữ lại phiên đó.

## Bối cảnh và nguyên nhân đã xác định
- Phản hồi mới khi test mobile: phiên mới đã được mở sau tóm tắt nhưng phiên opencode cũ vẫn còn mở hoặc xuất hiện như phiên hoạt động.
- `HandoffService._transfer()` hiện tạo phiên mới, lưu `LaneLink`, gọi `resume()` gửi bàn giao và có thể ghi marker `noReply` vào phiên cũ. Không có bước archive phiên cũ trên server.
- `HandoffController.recoverPending()` bỏ qua liên kết `accepted`, nên một bước dọn phiên cũ cần có trạng thái và đường phục hồi riêng, không được gửi lại bàn giao đã nhận.
- Tuỳ chọn `hideTransferred` của task 011 chỉ ẩn phiên trong một số UI; việc này chưa đáp ứng yêu cầu lưu trữ phiên trên server.

## Phạm vi
- `app/lib/features/handoff/handoff_service.dart` (bao gồm `LaneLink`).
- `app/lib/features/handoff/handoff_controller.dart`.
- `app/lib/features/handoff/handoff_repository.dart` nếu cần lưu trạng thái dọn phiên cũ.
- `app/lib/features/handoff/handoff_widgets.dart` chỉ khi cần hiển thị lỗi/chờ lưu trữ bằng UI đã có.
- `app/lib/features/lanes/lanes_controller.dart` chỉ phần đồng bộ kết quả handoff/archive, nếu cần; không đổi logic tải danh sách, scan hoặc loading của task 059/067.
- Test tương ứng trong `app/test/features/handoff/`; test hỗ trợ liên quan tại `app/test/support/fake_chat.dart`, `fake_lanes.dart` và fake riêng cho handoff nếu cần.
- `tasks/068-archive-opencode-source-after-handoff.md`: bản sao đặc tả và kết quả kiểm tra trong worktree của task.

## Yêu cầu chi tiết
1. Áp dụng cho handoff của opencode, gồm chuyển thủ công, theo ngưỡng context và phản ứng khi chạm giới hạn provider. Sau khi phiên mới đã nhận bản bàn giao/tin cần tiếp tục và liên kết đã được lưu bền vững, gọi API archive có sẵn cho đúng `oldId` trên đúng server/directory. Lưu trữ để giữ lịch sử và khả năng khôi phục; không xoá transcript hay phiên cũ.
2. Không lưu trữ chỉ vì đã tạo được phiên mới. Nếu tạo phiên, lưu liên kết hoặc gửi bàn giao lỗi/chưa xác định kết quả, giữ phiên cũ khả dụng. Kết quả gửi không chắc chắn phải được đối chiếu bằng message ID ổn định như luồng `resume()` hiện tại.
3. Thứ tự marker và archive phải bảo đảm phiên cũ vẫn được lưu trữ sau cùng: ghi marker `noReply` nếu có trước khi archive; không để marker hay snapshot/SSE cũ khôi phục phiên vừa được lưu trữ. Giữ liên kết cũ → mới và điều hướng sang phiên mới.
4. Kiểm tra lại trạng thái phiên cũ ngay trước archive. Nếu phiên đã chạy lại hoặc đang chờ quyền/câu hỏi thì không abort/kill để ép lưu trữ; giữ bước archive chờ và thực hiện khi phiên đủ điều kiện.
5. Nếu bàn giao thành công nhưng archive lỗi mạng/HTTP hoặc chưa được phép vì phiên đang chạy, vẫn giữ phiên mới và tiếp tục sử dụng. Lưu lại bước archive chưa hoàn tất và thử lại khi kết nối/làm mới/phục hồi phù hợp; không tạo thêm phiên, không tóm tắt lại và không gửi lại prompt đã được nhận. Tách rõ lỗi lưu trữ khỏi lỗi gửi bàn giao bằng trạng thái/thông báo đã có.
6. Luồng phục hồi phải xử lý được cả liên kết đã gửi bàn giao (`accepted == true`) nhưng còn chờ archive. Sau khi archive đã thành công, ghi nhận hoàn tất để polling/restart không tiếp tục gửi archive hoặc ghi đè thao tác Khôi phục sau này của người dùng. Nếu mất phản hồi PATCH thì đối chiếu trạng thái server trước khi coi là chưa hoàn tất.
7. Giữ tương thích với `lane_links.v1` cũ khi thêm trường trạng thái. Chỉ dọn phiên nguồn có liên kết handoff đã xác thực; không quét hoặc lưu trữ các phiên khác theo tên/tuổi. Server không hỗ trợ archive phải được xử lý rõ ràng, không dùng xoá phiên thay thế.
8. Sau archive, trạng thái danh sách chính và mục đã lưu trữ phải phản ánh phản hồi server và giữ đúng qua refresh/reconnect. Banner "đã chuyển" và đường mở phiên cũ/mới vẫn dùng được. Không thay đổi chính sách tự lưu trữ của task 057/066.

## Kiểm thử và tiêu chí nghiệm thu
- Handoff thành công: thứ tự lưu liên kết/gửi bàn giao/marker/archive đúng, chỉ archive phiên cũ, giữ model/agent/directory và điều hướng sang phiên mới; lịch sử phiên cũ còn đọc được.
- Thất bại trước khi bàn giao được xác nhận: không archive phiên cũ.
- Timeout gửi prompt nhưng server đã nhận: `resume()` đối chiếu message ID rồi archive phiên nguồn, không tạo/gửi trùng.
- Archive lỗi hoặc nguồn đang busy/chờ: giữ liên kết và phiên mới, ghi trạng thái chờ; retry/reconnect/restart hoàn thành archive mà không lặp bàn giao hoặc thông báo handoff.
- Archive thành công nhưng mất phản hồi: đối chiếu server để hoàn tất; refresh sau đó không làm phiên cũ quay lại danh sách chính. Sau khi người dùng chủ động Khôi phục, việc phục hồi pending không lưu trữ lại phiên đã được dọn xong.
- Liên kết JSON phiên bản cũ tiếp tục đọc được; server không hỗ trợ archive không dẫn đến xoá phiên.
- `flutter analyze` và test liên quan xanh; chạy `scripts/verify.sh` một lần cuối. Chỉ chạy lại khi có sửa chữa cần thiết.
- Sau verify xanh, `flutter build ios --simulator --debug` thành công một lần; ghi rõ lỗi môi trường nếu có.

## Ghi chú thực thi
- Làm trong worktree 068, bắt đầu từ `origin/main` có task 066. Task 067 chạy độc lập trên UI danh sách; không sửa file UI thuộc task đó.
- Tạo bản sao đặc tả này trong `tasks/068-archive-opencode-source-after-handoff.md` ở worktree và bổ sung kết quả kiểm tra cuối để phiên điều phối review.
- Không commit/push/merge; phiên điều phối xử lý sau review. Checkout điều phối có thay đổi của các task khác, không sửa checkout đó.
- Kiểm thử bằng fixture, không đóng/lưu trữ hoặc gửi prompt tới phiên thật của người dùng để thử lỗi.

## Ngoài phạm vi
- Handoff hoặc lifecycle của Claude/Antigravity; thay đổi compaction bên trong opencode.
- Thay đổi bridge/server hoặc giao thức, API archive hiện có, dependency, thiết kế danh sách và các task 059/061/063/067.
- Cài/chạy app trên thiết bị thật trong lượt thực thi.

## Quyết định triển khai và kết quả kiểm tra
- `LaneLink` lưu `sourceArchive` (`notRequested/pending/waiting/failed/unsupported/completed`), ID marker ổn định và trạng thái marker trong `lane_links.v1`. Repository hiện có tiếp tục lưu nguyên tử qua hàng đợi ghi, không cần đổi định dạng kho hoặc dependency.
- Trình tự: tạo phiên mới → lưu liên kết chưa xác nhận → gửi/đối chiếu message ID bàn giao → lưu xác nhận đã nhận → kiểm tra nguồn → ghi và đọc lại marker `noReply` → kiểm tra lại quyền/câu hỏi/status → PATCH archive → lưu hoàn tất. Khi phản hồi PATCH mất, đọc lại server trước khi quyết định retry.
- Bước dọn phiên có trạng thái/thông báo riêng. Phiên mới tiếp tục dùng được khi nguồn busy/chờ, lỗi archive hoặc server không hỗ trợ. Phục hồi qua timer, sự kiện idle/trả lời yêu cầu, refresh/reconnect/restart không tạo lại phiên, tóm tắt hoặc gửi lại bàn giao đã xác nhận; không phát lại `lane.handoff` khi chỉ retry archive.
- Chỉ dùng client opencode của đúng server; tra nguồn theo ID chính xác và kiểm tra directory/backend trước khi sửa. Không dùng DELETE thay archive.
- Đồng bộ phản hồi archive vào reducer và buffer snapshot hiện có; bảo vệ trước SSE có timestamp cũ. Khôi phục chủ động vẫn được áp dụng và liên kết `completed` không tiếp tục dọn.
- Quyết định tương thích JSON cũ: liên kết đã `accepted` nhưng thiếu trường cleanup dùng `notRequested`, tránh tự lưu trữ lại một phiên người dùng có thể đã Khôi phục. Liên kết cũ gửi dang dở có `initialPrompt` được đưa vào `pending` để hoàn tất bàn giao rồi archive.
- `flutter analyze --no-pub`: xanh, không có issue.
- `flutter test --no-pub test/features/handoff`: xanh, **57 test**; gồm điều hướng/banner, thứ tự lưu/gửi/marker/archive, lỗi trước xác nhận, timeout gửi đã được nhận, marker ghi muộn, busy/quyền/câu hỏi, lỗi HTTP, mất cả phản hồi PATCH lẫn đối chiếu, restart, không trùng thông báo, snapshot/SSE cũ, Khôi phục và JSON cũ/server thiếu API.
- Verify ban đầu vượt timeout 120 giây của công cụ sau khi toàn bộ 1.122 test Flutter xanh. Đã chuyển sang chạy nền có log trong worktree; dừng lượt chưa hoàn tất để bổ sung kiểm tra marker đã được ghi, rồi kiểm tra lại code/test liên quan như trên.
- **`scripts/verify.sh`: XANH (`VERIFY: OK`) ở lượt cuối sau sửa chữa.** Format/analyze xanh; **1.123 test Flutter qua, 2 skip** cần fixture/môi trường riêng; **169 test Python hoàn tất, 3 skip**; các bước kiểm tra còn lại của script xanh. Log: `app/build/task068-verify.log`.
- **`flutter build ios --simulator --debug`: THÀNH CÔNG**, chạy đúng một lần sau verify xanh. Xcode build: **80,6 giây**. Artifact: `app/build/ios/iphonesimulator/Runner.app`. Log: `app/build/task068-ios-build.log`.
- `git diff --check`: xanh. Các file thay đổi đều thuộc phạm vi task; không thêm dependency. Toàn bộ kiểm thử handoff/archive dùng fixture. Đã giữ thay đổi trong worktree 068 để phiên điều phối review.
