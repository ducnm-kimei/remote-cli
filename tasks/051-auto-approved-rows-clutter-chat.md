---
id: "051"
title: Chat bị ngập các dòng "Đã tự duyệt: Bash" — chỉ hiện như tiến trình tạm khi agent đang chạy, xong thì bỏ, không lưu vào chat
phase: 6
depends: ["019", "047"]
---
## Bối cảnh (người dùng 2026-12-06 15:01)
Cùng session Claude "Dọn dẹp worktree đã xong…" (spamkt · HP), Auto access **Bật**. Khi Claude chạy nhiều lệnh Bash liên tiếp, cuối transcript hiện **10 dòng giống hệt** `Đã tự duyệt: Bash` xếp dọc, chiếm gần nửa màn hình, đẩy phần trả lời thật của Claude ("Đang kiểm tra nhánh tích hợp…", "Nhánh tích hợp là dev-bsnb…") lên trên. Các dòng này:
- không cho biết **lệnh nào** được duyệt (chỉ có chữ "Bash"), nên vô nghĩa với người đọc;
- đều neo ở cuối tin nhắn cuối (`chat_controller.dart` `_withAutomation`, ~dòng 834: `anchors[entry] = (messageId: lastMessage…)`) thay vì ở thao tác tương ứng, nên dồn hết xuống đáy và không khớp với các nhóm "Đã thực hiện N thao tác" phía trên;
- tăng không giới hạn theo số lệnh (một lượt dọn dẹp dễ có hàng chục dòng).

Ảnh còn cho thấy nhóm "Đã thực hiện 5 thao tác · 2 lỗi": cần xác nhận hai "lỗi" đó là lỗi thật của lệnh (exit ≠ 0) hay do bị từ chối/hết hạn quyền — nếu là hệ quả của duyệt quyền thì phải nói rõ (xem yêu cầu 4).

Task 050 mục 4 có nêu "một dòng nhỏ Đã tự duyệt trong transcript"; task này **thay thế** mục đó: không còn dòng nào trong transcript, chỉ chỉ báo tạm khi đang chạy. Nếu 050 đã làm phần dòng transcript thì gỡ đi cho khớp, không để hai cơ chế song song.

## Quyết định của người dùng (2026-12-06)
"Đã tự duyệt" chỉ là **tín hiệu tiến trình tạm thời** trong lúc agent đang thực thi. Khi agent xong lượt (idle/hoàn tất/lỗi/huỷ) thì **bỏ hẳn**, không lưu lại trong transcript, không dựng lại khi tải lại chat.

## Yêu cầu
1. **Không còn thêm dòng "Đã tự duyệt: …" vào transcript/`progressEntries` lâu dài.** Thay bằng một chỉ báo tạm trong vùng trạng thái tiến trình đang chạy (cạnh "Đang suy nghĩ…"/spinner ở đáy): đúng **một** dòng nhỏ, ví dụ "Đã tự duyệt 3 yêu cầu" hoặc lệnh mới nhất rút gọn 1 dòng (~80 ký tự). Số tăng dần theo số lần duyệt, không thêm dòng mới, chiều cao cố định.
2. **Biến mất khi agent xong**: khi session chuyển sang không còn chạy (idle/completed/error/aborted) thì chỉ báo bị gỡ và bộ đếm reset. Lượt mới bắt đầu từ 0. Không lưu vào lịch sử, không còn trong chat sau khi tải lại hoặc kết nối lại.
3. **Dọn dữ liệu cũ**: bỏ cơ chế đưa `Đã tự duyệt: …` vào `progressEntries`/`progressAnchors` và việc `revision + 1` cho mỗi lần duyệt trong `_withAutomation` (`chat_controller.dart` ~dòng 834). Bộ đếm tạm nằm ở state riêng nhẹ, cập nhật không làm rebuild cả transcript.
4. **Không ảnh hưởng cuộn**: cập nhật chỉ báo không kéo transcript xuống đáy khi người dùng đang đọc phía trên (chỉ auto-scroll khi đang sát đáy, khớp 050).
5. **Hai "lỗi" trong nhóm "Đã thực hiện 5 thao tác"** (ảnh 15:01): kiểm tra nguồn gốc. Lệnh thật sự exit ≠ 0 → giữ nguyên. Nếu do luồng quyền (từ chối/hết hạn/404/mất kết nối 040) → hiển thị nhãn riêng ("bị từ chối"/"hết hạn quyền") thay vì "lỗi" chung. Không liên quan quyền → chỉ ghi nhận trong báo cáo.
6. Vẫn ghi log chẩn đoán (không lên chat) mỗi lần tự duyệt như 047/050 để truy vết khi cần. Không đổi quyền `once`, không đổi luồng tự duyệt/diagnose của 019/040/047/050.

## Phạm vi file
`app/lib/features/chat/chat_controller.dart` (`_withAutomation`, cấu trúc `ProgressEntry`/anchors), widget hiển thị progress entries trong `chat_view.dart` hoặc file tương ứng (tìm nơi render `progressEntries`), `session_automation.dart` (bộ đếm/lệnh mới nhất tạm), test tương ứng.

## Kiểm thử
- Controller: 10 yêu cầu Bash tự duyệt khi session đang chạy → `progressEntries` **không** chứa dòng "Đã tự duyệt"; bộ đếm tạm = 10; `_withAutomation` chạy lại với cùng `attempts` không làm tăng đếm.
- Session chuyển sang idle/completed/error/aborted → chỉ báo gỡ, đếm về 0; lượt sau bắt đầu từ 0; tải lại chat/kết nối lại không dựng lại dòng nào.
- Widget: khi đang chạy có đúng 1 dòng chỉ báo cao cố định, đổi số khi thêm yêu cầu; khi xong biến mất; cập nhật không đổi vị trí cuộn, người dùng đang cuộn lên đọc không bị kéo xuống.
- Nhãn lỗi: tool bị từ chối/hết hạn quyền hiển thị khác "lỗi"; exit ≠ 0 vẫn là "lỗi".
- Test cũ 019/040/047/050 xanh (sửa test cũ nào đang kỳ vọng dòng "Đã tự duyệt" trong transcript cho khớp quyết định này).

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo nêu nguồn gốc hai "lỗi" trong ảnh và xác nhận transcript không còn dòng "Đã tự duyệt" sau khi agent xong.

## Ngoài phạm vi
- Lưu lịch sử các lần tự duyệt trong chat (người dùng đã chọn bỏ); tự duyệt khi app ở nền; thay đổi cách bridge phát `permission.requested`.
