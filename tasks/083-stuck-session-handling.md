---
id: "083"
title: Session treo — hiện quyền của agent con, phát hiện không tiến triển, cho người dùng xử lý ngay
phase: 6
depends: ["077", "084"]
---
## Bối cảnh (server HP, 2026-12-07)
Session cha `busy` 18 phút chờ tool `task`; session con `busy` chờ quyền `external_directory` (`…/spamkt-docs-s10-execution/*`). App chỉ lấy quyền có `sessionId` đúng bằng chat đang mở (`chat_controller.dart` ~833) nên người dùng không thấy gì, session treo vô hạn. Server còn giữ cả quyền mồ côi của session đã xoá (404).

## Mục tiêu
Không session nào được "treo im lặng": app nói **đang chờ gì** và cho **hành động** ngay.

## Phân chia triển khai
- Task 084 làm logic thuần theo dõi cây session, yêu cầu đang chờ, mốc tiến triển, snooze và kế hoạch dừng; chạy độc lập với 077.
- Task 083 chờ 077 và 084 hoàn tất rồi tích hợp API từ `app/lib/core/opencode/session_watchdog.dart` vào chat, lanes, cài đặt và thông báo. Đọc `docs/session-watchdog.md`; dùng lại logic đã có, không viết một bộ theo dõi trùng.

## Phạm vi
`app/lib/features/chat/**`, `app/lib/features/lanes/**`, `app/lib/core/opencode/**`, `app/lib/core/notify/**`, test/fake tương ứng. Claude/antigravity chỉ áp dụng phần phát hiện không tiến triển nếu dữ liệu bridge có sẵn; không sửa bridge.

## Yêu cầu
1. Quyền và câu hỏi của mọi session con/cháu hiện trong chat session cha (ghi rõ agent con nào), trả lời với đúng `sessionID` con và `directory`. Danh sách lanes đánh dấu cha "Cần duyệt". Auto access áp dụng cho con như cha, không nâng quyền.
2. Quyền mồ côi (session không còn) bị bỏ qua, không làm lỗi tải.
3. Phát hiện treo: session `busy` mà không có tiến triển (không part/tin mới, tính cả session con) quá ngưỡng (mặc định 10 phút, chỉnh được) → trạng thái "Có vẻ bị treo" ở lanes và thẻ trong chat nêu **lý do đo được**: đang chờ quyền/câu hỏi; tool nào đang chạy bao lâu; agent con nào im; hoặc không rõ.
4. Hành động trên thẻ: Duyệt/Từ chối (nếu có yêu cầu); Mở agent con; **Dừng** (abort cha, và con còn chạy) có xác nhận; Dừng rồi gửi "tiếp tục" ; Tiếp tục chờ (ẩn thẻ đến ngưỡng kế). **Không tự abort** — chỉ khi người dùng bấm.
5. Thông báo một lần khi một session cần duyệt hoặc bị coi là treo (dùng cơ chế thông báo hiện có, không lặp).
6. Lệnh dài hợp lệ (build, test) không bị làm phiền quá mức: thẻ nêu tên tool và thời gian, chọn "Tiếp tục chờ" thì không nhắc lại trong ngưỡng kế.
7. Phát hiện dựa trên sự kiện/trạng thái sẵn có và vài tin cuối; không tải cả lịch sử để kiểm tra.

## Kiểm thử
- Cha chờ con xin quyền → thẻ ở chat cha, duyệt gửi đúng sessionID con; con của con cũng vậy; quyền mồ côi không gây lỗi.
- Đồng hồ giả: quá ngưỡng không tiến triển → "bị treo" đúng lý do; có tiến triển → tự hết; "Tiếp tục chờ" không nhắc lại; không bao giờ tự abort.
- Dừng abort đúng cha và con; thông báo chỉ một lần.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo; không gây tải nhân tạo, không để lại tiến trình/file tạm.

## Bàn giao triển khai / chạy song song (2026-12-07)

- Chỉ khởi chạy sau khi main có 077 và 084; đọc `docs/session-watchdog.md` và dùng API thực tế của 084. Bản nền cũng có 080 và bridge 073; không sửa lại kết nối/SSH/lịch sử của 077 hoặc parser/packet/limit của 073.
- Task 074 chạy song song và sở hữu `features/handoff/**`, bridge client/model/capability và thẻ/menu bàn giao. Không sửa các file này. Trong `chat_screen.dart`, 083 chỉ thêm vùng/widget watchdog riêng (ví dụ cạnh tiến độ trước phần transcript); giữ nguyên menu và vùng `LaneLinkBanner`/`HandoffProgress` của 074. Dùng file/widget mới; không viết lại toàn bộ build hoặc format phần không liên quan.
- 083 sở hữu các điểm nối `chat_controller.dart`, `chat_state.dart`, `chat_reducer.dart`, `session_automation.dart`, controller/state/reducer lanes và notify liên quan watchdog. Chỉ thay phần cần tích hợp, không đổi mode quyền/Auto access. Fake mới đặt tên riêng cho watchdog, tránh sửa fake mà task 074 dùng. Không sửa `message_view.dart`/pipeline render markdown (dành cho 058).
- Pending của con/cháu phải giữ đúng owner và directory riêng. Dữ liệu chưa tải không có nghĩa đã xoá; chỉ bỏ orphan khi xác minh deleted/404. Không thêm quét transcript hoặc polling lịch sử đầy đủ; dùng snapshot/SSE và trang đuôi nhỏ sẵn có.
- Progress counter phải giữ qua reconnect, tăng sau đối soát thay đổi thật theo message/part/call ID; không lấy trực tiếp revision UI, heartbeat hoặc snapshot replay. Nêu rõ dữ liệu backend nào chưa đủ để phát hiện; không bịa trạng thái.
- Cài đặt ngưỡng có thể đặt trong module mới thuộc `features/lanes/` và nối UI hiện có ở phạm vi cho phép, không yêu cầu mở rộng global settings hoặc dependency. Mọi hành động dừng/reply thực hiện theo xác nhận và target thật tại thời điểm bấm.
- Nếu cần giao diện dùng chung ngoài phạm vi, ghi rõ blocker/API nhỏ cần nối thay vì sửa phần worker 074. Không đọc/sửa worktree khác hoặc checkout chính.
- Verify/build dài chạy nền có log và mã thoát trong worktree rồi theo dõi tới kết thúc; tránh timeout công cụ 120 giây giết kiểm tra. Verify một lần ở cuối, chỉ chạy lại khi đỏ và đã sửa; build iOS một lần sau verify xanh. Không tạo tải stress hoặc tác động session/server thật.
