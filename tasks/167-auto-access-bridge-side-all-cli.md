---
id: "167"
title: Auto access xử lý ở tầng bridge cho mọi CLI, không hiện lại thẻ xin quyền khi session đã bật
phase: 5
depends: []
---

## Mục tiêu

Khi một session đã bật Auto access, **bridge trên server tự duyệt** yêu cầu quyền cho session đó, ở cả bốn CLI (Claude, OpenCode, Codex, Antigravity). App không còn là điểm quyết định: thẻ "Agent xin quyền" không được hiện rồi bắt người dùng bấm, và không có thông báo xin quyền cho yêu cầu đã được tự duyệt. Thẻ chỉ hiện với yêu cầu thật sự cần người (hỏi tay, merge khi Auto merge tắt, câu hỏi, đăng nhập, không phân tích được an toàn).

## Quyết định đã chốt (lần trước)

Đưa cờ Auto access xuống bridge **cho từng session**, để bridge tự xử lý dưới tầng server và không phát lại thẻ hay thông báo lên app khi đã tự duyệt. Không quay lại hướng để app duyệt thay.

## Ca đã gặp

Ảnh chụp app: phiên Codex (model GPT-6.1-Sol) trên server HP, dự án `workshopman-crm`, mở từ lệnh "Bạn là leader của s15…". Mục "Đang chờ duyệt quyền (4)" hiện thẻ `Chạy lệnh $ /usr/bin/zsh -lc 'cat docs/plan/tasks/s15.md'` kèm dòng "Chưa tự duyệt: không tìm thấy bộ tự duyệt cho yêu cầu của session này" (chuỗi này nằm ở `app/lib/features/chat/session_automation.dart`). Tức bộ tự duyệt phía app không gắn được vào session, nên 4 yêu cầu đọc file đơn giản vẫn phải bấm tay. Cần xác định session đó đã có cờ Auto access trong bridge chưa, hay chỉ bật ở app.

## Hiện trạng đã thấy trong code (cần xác minh, không tin tuyệt đối)

- Bridge đã có bảng `session_automation (id, auto_access, auto_merge)`, `automation_state`, `set_automation`, `sweep_automation`, route `/sessions/:id/automation`, cờ kế thừa (`autoAccessInheritedFrom`) và `automation_allows`.
- `automation_allows` hiện được gọi ở nhánh Codex (`rc_bridge.py` quanh dòng 6810), Antigravity (~16502) và Claude (~16534). **Chưa thấy OpenCode** đi qua đường này: yêu cầu quyền của OpenCode có thể vẫn chỉ do app duyệt.
- Phân loại lệnh nằm ở hai nơi phải giữ khớp: Dart `app/lib/features/chat/permission_automation_policy.dart` và phần phân tích merge dùng chung trong bridge (`rc_bridge.py` quanh dòng 339).

## Việc cần làm

1. **Điều tra từng CLI (chỉ đọc trước khi sửa).** Với mỗi CLI, lần theo đường đi một yêu cầu quyền: ai nhận (bridge hay opencode server), có qua `automation_allows` không, cờ lấy từ đâu (đặt ở app, ở bridge, kế thừa từ cha), khi nào app vẫn thấy thẻ và vì sao. Lập bảng 4 CLI × các khâu (phát hiện yêu cầu, tra cờ, phân loại, trả lời tự động, ghi nhận để app không hiện thẻ). Giải thích cụ thể ca Codex trên HP ở trên, gồm việc session mở từ terminal hay từ app, phiên bản bridge trên HP và việc cờ có được lưu cho đúng khoá `backend + sessionId` không.
2. **Đưa việc tự duyệt xuống bridge cho cả bốn CLI** theo cùng một đường chung. Với OpenCode, bridge hoặc lớp tương đương phải tự trả lời yêu cầu quyền khi cờ bật (nếu OpenCode không đi qua bridge thì nêu rõ và đề xuất cách tương đương, đừng làm riêng một CLI một kiểu mà không nói).
3. **Cờ theo từng session, bền vững.** Cờ bật ở app được ghi xuống bridge ngay (kể cả session chưa mở chat, session mở từ terminal, session mới tạo, session sau reconnect hay bridge khởi động lại, session con kế thừa từ cha). App đọc lại trạng thái cờ từ bridge làm nguồn sự thật; không giữ bản sao lệch.
4. **Không hiện lại.** Yêu cầu đã được bridge tự duyệt không tạo thẻ chờ, không tạo thông báo "cần quyền", không đếm vào "Đang chờ duyệt quyền (N)". Thẻ đang tồn tại khi người dùng vừa bật cờ phải được quét và duyệt luôn (đã có `sweep_automation`, đảm bảo chạy với cả bốn CLI). Vẫn ghi nhận gọn việc đã tự duyệt trong chat theo cách hiện có, không gây rối.
5. **Giữ nguyên ranh giới an toàn.** Dùng chung một bộ phân loại giữa bridge và app (không để hai bản lệch nhau): vẫn hỏi tay với câu hỏi, đăng nhập/mật khẩu, lệnh không phân tích được; merge chỉ tự duyệt khi Auto merge bật. Cờ chỉ áp dụng cho đúng session (và con kế thừa), không lan sang session khác hay dự án khác.
6. **Giải thích khi vẫn hiện thẻ.** Mọi thẻ còn lại phải ghi đúng lý do thật bằng tiếng Việt do bridge trả về, thay cho câu chung "không tìm thấy bộ tự duyệt". App không còn tự suy ra lý do này.
7. **App chỉ còn phần hiển thị và đặt cờ.** Dọn đường tự duyệt trùng ở app để tránh hai nơi cùng duyệt một yêu cầu (trả lời hai lần, hoặc xung đột). Nếu app cũ kết nối bridge mới hoặc ngược lại, phải không duyệt đôi và không mất khả năng duyệt tay.

## Phạm vi

- `bridge/rc_bridge.py` và test bridge (kể cả `bridge/tests` cho từng CLI).
- `app/lib/features/chat/` (`session_automation*.dart`, `permission_automation_policy.dart`, `request_cards.dart`, `chat_controller.dart`), `app/lib/core/bridge/`, `app/lib/core/opencode/` và test trực tiếp liên quan.
- Cập nhật `docs/multi-cli/` nếu hành vi tài liệu hoá thay đổi. Không đổi thiết kế giao diện ngoài dòng trạng thái và lý do.

## Tiêu chí nghiệm thu

- Báo cáo điều tra có bảng 4 CLI × các khâu và nguyên nhân gốc của ca Codex trên HP, kèm bằng chứng.
- Test bridge cho **từng CLI** với fake: cờ bật → yêu cầu an toàn được trả lời `once` đúng một lần, không phát thẻ hay thông báo; cờ tắt hoặc session khác → vẫn hỏi; merge khi Auto merge tắt → vẫn hỏi; câu hỏi và đăng nhập → vẫn hỏi, kèm lý do.
- Test thời điểm: yêu cầu đến trước khi bật cờ rồi bật sau (quét), đến khi app chưa mở chat, đến sau reconnect hoặc bridge khởi động lại, session mở từ terminal, session con kế thừa cờ từ cha, hai session cùng thư mục khác cờ.
- Test app: không hiện thẻ hay đếm "chờ duyệt" cho yêu cầu đã tự duyệt; không duyệt đôi khi app và bridge cùng có logic; bridge cũ (không hỗ trợ) vẫn dùng được và hiện đúng lý do.
- Bộ lệnh mẫu của task 047 (heredoc, `$(…)`, merge, `eval`, `read -s`) cho kết quả giống nhau ở bridge và app.
- `flutter analyze`, `dart format`, test của file liên quan và test bridge liên quan xanh. Kiểm tra trực tiếp sau triển khai trên HP với phiên Codex trên được phép: 4 yêu cầu đọc file không còn hiện thẻ.

## Ngoài phạm vi

Thiết kế lại giao diện cài đặt Auto access, thêm chính sách quyền mới, và tự duyệt cho các loại yêu cầu vốn phải hỏi người.
