---
id: "046"
title: Link đăng nhập Antigravity (và CLI khác) bị cắt khi PTY ngắt dòng → Google báo "Required parameter is missing: response_type"
phase: 6
depends: ["029", "034"]
---
## Bối cảnh (người dùng 2026-12-06, ảnh chụp trang Google)
Bấm "Mở trình duyệt" ở bước đăng nhập Antigravity → Google hiện "Access blocked: Authorization Error — Required parameter is missing: response_type — Error 400: invalid_request".

**Nguyên nhân đã tái hiện bằng `agy` thật** (HOME tạm, PTY 120 cột, chỉ in URL, không hoàn tất đăng nhập): giao diện `agy` (chạy `agy` tương tác, đúng lệnh bridge dùng: `BackendCredentials.command("antigravity", login=True)` → `[binary]`) **ngắt cứng URL OAuth tại cột ~119** thành 5 dòng, vd dòng 1 dài 118 ký tự kết thúc ở `…client_id=…`; `response_type=code` nằm ở dòng 3. Regex trong `app/lib/core/agents/cli_login.dart` (~dòng 123) `https://[^\s<>"\x1b]+(?=[\s<>"\x1b])` dừng ở khoảng trắng/xuống dòng đầu tiên → URL bị cắt còn dòng 1 → Google 400. Ghép các dòng liền nhau thì URL đầy đủ và có `response_type=code`. (Đối chứng: `agy acp --login` in URL trên **một** dòng 706 ký tự, không ngắt.) PTY app mở rộng 120 cột (`dartssh_connector.dart` ~299 `SSHPtyConfig(width: 120, height: 40)`).

## Yêu cầu
1. **Ghép URL bị ngắt dòng** trong bộ phân tích output đăng nhập (`cli_login.dart`): sau dòng chứa `https://`, nếu dòng kế tiếp là một "mảnh liền" (không khoảng trắng, chỉ gồm ký tự hợp lệ của URL) và dòng trước **gần đầy chiều rộng PTY** (≥ width−3) hoặc kết thúc giữa token (không phải dấu kết thúc câu), thì nối tiếp cho tới khi gặp dòng trống/dòng có khoảng trắng/ngắn hơn rõ rệt. Bỏ ký tự điều khiển/ANSI/khoảng trắng đầu-cuối từng dòng khi ghép, **không** bỏ ký tự bên trong URL. Giới hạn độ dài URL hợp lý (vd 4096) và vẫn chỉ nhận host trong danh sách cho phép hiện có (không mở rộng danh sách).
2. **Nới PTY khi đăng nhập**: mở PTY cho luồng đăng nhập với chiều rộng lớn (vd 1000 cột, hoặc ≥ 500) để hầu hết CLI không ngắt URL; kiểm tra hiển thị `display` (đã làm gọn) không vỡ bố cục.
3. **Kiểm tra URL trước khi mở**: URL phải có đủ tham số bắt buộc của OAuth (`client_id`, `response_type`, `redirect_uri` hoặc tương đương của từng nhà cung cấp) — nếu thiếu, **không** mở trình duyệt; hiện lỗi rõ "Liên kết đăng nhập bị cắt, hãy thử lại" kèm nút "Sao chép liên kết đầy đủ" (đã ghép) và "Thử lại". Không log URL/token/mã.
4. **Nút "Sao chép liên kết"** luôn sao chép URL đã ghép đầy đủ (người dùng có thể mở thủ công trong Safari).
5. **Bridge**: cân nhắc và nếu an toàn đổi lệnh đăng nhập Antigravity trong `BackendCredentials.command(login=True)` sang `agy acp --login` (in URL một dòng; hỏi mã dán lại: "Then paste the authorization code, or the full URL of the page you land on"). **Chỉ đổi khi chứng minh được** bằng test/PTY giả rằng luồng dán mã vẫn hoàn tất và `status` nhận đăng nhập; nếu không chứng minh được thì giữ lệnh hiện tại và chỉ làm mục 1–4. Ghi lựa chọn và lý do vào báo cáo và `docs/multi-cli/DESIGN.md`.
6. Claude và các CLI khác dùng chung bộ phân tích: không làm hỏng luồng đăng nhập Claude (URL `claude.ai` một dòng) hiện có.

## Phạm vi file
`app/lib/core/agents/cli_login.dart`, `app/lib/core/ssh/**` (chỉ chiều rộng PTY), `app/lib/features/servers/cli_login_steps.dart`, `bridge/rc_bridge.py` (chỉ lệnh đăng nhập nếu mục 5), `bridge/tests/**`, `docs/multi-cli/DESIGN.md`, test tương ứng.

## Kiểm thử
- Unit Dart: output giả của `agy` ngắt URL thành 5 dòng 119 ký tự (dựng từ mẫu thật, đã thay `client_id`/`state`/`code_challenge` bằng giá trị giả) → URL ghép đầy đủ, có `response_type=code`; URL một dòng (agy `acp --login`, claude.ai) vẫn đúng; URL bị ngắt giữa gói TCP nhận được từng phần; dòng kế tiếp là văn bản ("Then paste the authorization code…") không bị nối vào URL; host ngoài danh sách bị bỏ; URL thiếu `response_type` → không mở, hiện lỗi + nút sao chép.
- Widget: bước đăng nhập hiện nút mở/sao chép với URL đầy đủ; trường hợp URL thiếu tham số hiện lỗi.
- Python/PTY (nếu đổi mục 5): `agy` giả in URL một dòng và chờ mã → dán mã → `status` đăng nhập.
- Thật (HOME tạm, không đăng nhập tài khoản người dùng): chạy `agy` thật trong PTY như app, ghép URL và xác nhận có `response_type=code` và đủ tham số; không mở trình duyệt, không hoàn tất đăng nhập.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo nêu URL ghép đầy đủ (che giá trị) và lựa chọn ở mục 5.

## Ngoài phạm vi
- Hoàn tất đăng nhập thật bằng tài khoản người dùng; thay đổi cách agy lưu token (keyring).
