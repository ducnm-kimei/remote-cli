# Đặc tả giao diện iOS (tham chiếu chung cho task 009a–009e)

Tài liệu gốc của task 009, đã được chia thành 009a–009e. Mỗi task chỉ làm các mục được chỉ định.

## Mục tiêu
Làm lại giao diện toàn app theo bản thiết kế iOS người dùng đã duyệt (2026-12-04). Không đổi logic/luồng dữ liệu — chỉ lớp trình bày, cộng vài chỉnh sửa UX đã ghi nhận khi review.

## Nguồn thiết kế (bắt buộc đọc trước)
`docs/design/ios/*.dc.html` — mỗi file là một màn hình HTML tĩnh (390×844; iPad 1180×820). Đọc màu, cỡ chữ, khoảng cách, bo góc trực tiếp từ thuộc tính `style`. Ánh xạ:

| File | Màn hình trong app |
|---|---|
| `Main.dc.html` | **Tab Connect** — danh sách server (`server_list_screen.dart`) |
| `Lanes.dc.html` | **Tab Chat** — session trên mọi máy (thay `lanes_screen.dart`) |
| `SessionActions.dc.html` | Thao tác với session (action sheet) |
| `NewSession.dc.html` | Tạo session mới (chọn máy, project, model, agent) |
| `Usage.dc.html` | **Tab Usage** — thống kê token/chi phí |
| `Chat.dc.html` | Chat + thẻ câu hỏi (`chat_screen.dart`, `request_cards.dart`, `message_view.dart`) |
| `Permission.dc.html` | Thẻ xin quyền (`request_cards.dart`) |
| `Notification.dc.html` | Nội dung/thứ tự nút thông báo (`core/notify/`) — chỉ chỉnh câu chữ & nút, không đổi cơ chế |
| `Models.dc.html` | Chọn model / thêm provider (`model_provider_screen.dart`, picker model trong chat) |
| `Login.dc.html` | Đăng nhập OAuth mã thiết bị (luồng của task 010) |
| `Settings.dc.html` | Cài đặt (gồm mục "Tự tóm tắt lane" của task 011) |
| `iPad.dc.html` | Bố cục iPad chia 2 cột |

## Phạm vi
- `app/` (toàn bộ). **Không thêm dependency** — dùng `package:flutter/cupertino.dart` có sẵn (có thể dùng song song Material ở chỗ chưa có widget Cupertino tương đương, nhưng phải trông như iOS).

## Yêu cầu chi tiết

### 1. Hệ thống giao diện (`lib/ui/theme/`)
- Token màu: nền nhóm `#F2F2F7`, ô `#FFFFFF`, phân cách `#E5E5EA`, chữ phụ `#6C6C70`, nhấn **`#0060DF`**, cảnh báo/cần bạn: nền `#FF9500` chữ đen, chữ cam `#A84300`, xanh thành công `#1E7D32` / chấm `#34C759`, đỏ `#C4161C`. Chế độ tối: bảng màu tối tương ứng của iOS (nền `#000`, ô `#1C1C1E`, phân cách `#38383A`, chữ phụ `#98989F`, nhấn `#4D8DFF`) — tự theo hệ thống. Mọi cặp chữ/nền đạt tương phản ≥ 4.5:1.
- Chữ: font hệ thống (SF trên iOS). Cỡ: tiêu đề lớn 34/700, tiêu đề thanh 17/600, thân 17, phụ 13, nhãn nhóm 13 chữ hoa.
- Widget dùng chung: `GroupedSection` (nhãn nhóm + ô bo 10px + chân chú thích), `GroupedRow` (icon vuông bo 8px tuỳ chọn, tiêu đề, phụ đề, phần phải, chevron), `StatusDot`, `Pill` (nhãn tròn), `PrimaryButton` (cao 50, bo 12), `SecondaryButton` (nền `#F2F2F7`).
- Điều hướng: `CupertinoPageScaffold` + `CupertinoSliverNavigationBar` (tiêu đề lớn co lại khi cuộn) cho Servers/Lanes/Cài đặt; chat dùng thanh tiêu đề thường có tiêu đề 2 dòng. Chuyển trang kiểu iOS (vuốt từ mép để quay lại). Hộp thoại xác nhận dùng `CupertinoAlertDialog` / `CupertinoActionSheet`; bảng chọn model là modal sheet kéo từ dưới lên có thanh nắm.
- Touch target ≥ 44px; icon-only button có `Semantics` label.

### 1b. Thanh tab chân app (quyết định người dùng 2026-12-04)
- `CupertinoTabScaffold` với 3 tab: **Connect** (icon màn hình), **Chat** (icon bong bóng, badge đỏ = số session đang chờ bạn trên mọi máy), **Usage** (icon biểu đồ). Mỗi tab có stack điều hướng riêng (`CupertinoTabView` / `StatefulShellRoute` của go_router), giữ trạng thái khi đổi tab.
- Màn chat của một session mở **đè lên trên** (ẩn thanh tab, vuốt mép để quay lại). Cài đặt mở từ nút bánh răng ở tab Connect.
- Bấm thông báo / deep link → chuyển sang tab Chat rồi mở đúng session.
- Chạm vào một server ở tab Connect → sang tab Chat với bộ lọc đặt sẵn là server đó.

### 1c. Tab Chat — quản lý session trên từng máy
- Gộp session của **mọi server đang kết nối** (mỗi server một `LanesController`), nhóm theo máy: tiêu đề nhóm = chấm trạng thái + tên máy + project + số session. Server đang kết nối lại: nhóm hiện mờ, vẫn xem được dữ liệu cache.
- Bộ lọc dạng segmented control: **Tất cả** + từng máy (cuộn ngang nếu > 3). Ô tìm theo tiêu đề session/project.
- Session cần bạn (câu hỏi/xin quyền) luôn lên đầu nhóm của máy đó, có nút "Trả lời"/"Duyệt".
- **Thao tác** (vuốt dòng, nhấn giữ, hoặc nút "Sửa" để chọn nhiều): Đổi tên (`PATCH /session/{id}` `title`), Ghim lên đầu (lưu phía app), Tóm tắt & tiếp tục ở session mới (gọi cơ chế task 011), Lưu trữ (`PATCH /session/{id}` `time.archived` — xác minh trường này trên opencode 1.19.6; nếu không có thì ẩn phía app), Xoá (`DELETE /session/{id}`, xác nhận bằng action sheet đỏ). Chế độ "Sửa" chọn nhiều để lưu trữ/xoá hàng loạt. Mục "Đã lưu trữ" ở cuối danh sách, thu gọn.
- **Session mới** (nút bút chì): sheet chọn **Máy** (chỉ máy đang kết nối chọn được), **Project** (danh sách `/project` của máy đó + "Chọn thư mục khác…" nhập đường dẫn), **Model**, **Agent**, **Tin nhắn đầu tiên** (tuỳ chọn). "Tạo" → tạo session rồi mở chat.

### 1d. Tab Usage
- Nguồn dữ liệu: `GET /session` của từng server (mỗi session có `tokens{input,output,reasoning,cache{read,write}}`, `cost`, `model{providerID,id}`, `time.created/updated`); gom theo khoảng thời gian (theo `time.updated`), cache kết quả trong app, làm mới khi mở tab hoặc kéo xuống.
- Bộ chọn khoảng: Hôm nay / 7 ngày / 30 ngày. Thẻ tổng: Token, Chi phí ước tính, Số session; dòng phụ: tỉ lệ cache đọc lại và số token tiết kiệm nhờ tự tóm tắt (ước tính từ các lần chuyển lane của task 011).
- Biểu đồ cột token theo ngày (tự vẽ bằng widget, không thêm thư viện), cột lớn nhất tô màu nhấn; có `Semantics` mô tả.
- Danh sách **Theo máy** và **Theo model**. Chi phí: dùng `cost` của opencode; model có `cost = 0` mà không phải model miễn phí (vd. provider custom như xingchi) → hiện "—" kèm nút "Nhập giá" (giá input/output/cache theo 1M token, lưu theo provider/model trong app) rồi ước tính từ token.

### 1e. Agent tự cập nhật tiến độ từng bước (yêu cầu người dùng 2026-12-04)
Người dùng không phải hỏi "tới đâu rồi": khi agent chuyển sang bước mới, app tự hiện và báo.
- **Nguồn dữ liệu** (đã kiểm trên opencode 1.19.6): SSE `todo.updated` `{sessionID, todos:[{content, status: pending|in_progress|completed|cancelled, priority}]}`; trạng thái ban đầu `GET /session/{id}/todo`. Bước hiện tại = todo `in_progress` đầu tiên; tiến độ = completed / (tổng − cancelled).
- **Nhắc agent lập danh sách bước**: Cài đặt "Agent báo tiến độ từng bước" (mặc định bật) → mỗi tin gửi qua `prompt_async` kèm `system`: "Với yêu cầu có từ 2 bước trở lên: dùng todowrite lập danh sách bước ngắn gọn bằng tiếng Việt ngay từ đầu, đánh dấu in_progress trước khi bắt đầu mỗi bước và completed ngay khi xong." Xác minh trường `system` hoạt động với `prompt_async` (đã dùng được với `POST /session/{id}/message`).
- **Trong chat**: thẻ "Tiến độ" ghim dưới thanh tiêu đề: `Bước 3/7 · Viết test` + thanh tiến độ mảnh; chạm → mở checklist đầy đủ (✓ xong, ● đang làm, ○ chờ, gạch ngang = huỷ). Mỗi lần đổi bước chèn một dòng hệ thống gọn vào dòng thời gian: "✓ Xong: Viết model · ▶ Bước 3/7: Viết test" (không phải bong bóng chat). Khi agent không dùng todo: thẻ hiện hoạt động hiện tại từ tool đang chạy ("Đang chạy: npm test", "Đang sửa: src/auth.ts"), không chèn dòng.
- **Danh sách lane / tab Chat**: lane đang chạy hiện `3/7 · Viết test` thay cho "Đang chạy".
- **Thông báo** — kiểu mới `progress`, mặc định bật, tắt được trong Cài đặt (cùng nhóm, theo server):
  - Chỉ khi app nền / không mở lane đó. Phát khi có bước mới `in_progress` hoặc khi hoàn thành bước.
  - **Một thông báo cập nhật tại chỗ cho mỗi lane** (cùng identifier/thread, thay nội dung, **không âm thanh**) — không chồng nhiều thông báo: "▶ <lane> · Bước 3/7: Viết test" + dòng phụ "✓ Xong: Viết model".
  - Gộp: nhiều thay đổi trong 5 giây → một lần cập nhật. Bước cuối xong → thông báo này được thay bằng thông báo ✅ "xong" thường (có âm thanh) — không báo trùng.
  - Không áp dụng cho session tạm (task 011) và session con.
- **Test**: unit tính bước/tiến độ (có huỷ, rỗng, nhiều in_progress), gộp 5s, thay thế thông báo cùng lane, xong cuối → chỉ 1 thông báo ✅; widget thẻ tiến độ + checklist + dòng hệ thống; smoke thật: gửi yêu cầu 3 bước nhỏ không sửa file → in chuỗi `todo.updated` nhận được và các dòng tiến độ tương ứng.
- Ảnh chụp: thêm `13-progress.png` (chat có thẻ tiến độ mở checklist).

### 2. Từng màn hình — theo đúng bản thiết kế
- **Servers**: nhóm "Đang kết nối" / "Chưa kết nối"; mỗi dòng icon server, chấm trạng thái, `user@host · opencode <ver>`, nhãn "N cần bạn" (từ task 007); dòng đang kết nối lại hiện chữ cam "Đang kết nối lại… lần N · thử lại sau Xs"; ô tìm kiếm lọc server/lane; thẻ gợi ý "Nhận thông báo khi khoá máy" khi công tắc chạy nền đang tắt (ẩn được, nhớ lựa chọn); nhóm "Model & provider". Vuốt dòng để Sửa/Xoá (thay cho nút ⋯).
- **Tab Chat**: như mục 1c và `Lanes.dc.html`; lane đang chạy hiện việc đang làm + nhãn `ctx N%` (task 011); lane đã chuyển hiện "tiếp nối từ lane trước"; thẻ "Đang dùng model miễn phí" (task 010) hiện ở đầu tab khi máy đang chọn chỉ có model miễn phí.
- **Chat**: thanh tiêu đề 2 dòng (tiêu đề lane / project · server) + hàng 3 nút có chữ: **model ▾** (mở sheet chọn model), **Agent: <tên> ▾**, **đồng hồ context** (task 011). Tin người dùng: bong bóng xanh bên phải; trả lời của agent: chữ thường không bong bóng; tool call: thẻ trắng gọn, mỗi tool một dòng (icon trạng thái + động từ tiếng Việt "Đọc / Sửa / Chạy / Tìm" + đích), chạm để mở chi tiết/diff. Ô nhập bo tròn + nút ＋; nút gửi ↔ ⏹ dừng.
- **Thẻ câu hỏi / xin quyền** (giữ nguyên hành vi chạm-là-gửi của task 005): đúng bố cục `Chat.dc.html` / `Permission.dc.html`. Xin quyền: nút chính **Cho phép lần này** (xanh, full width), hàng dưới **Luôn cho phép** / **Từ chối** (đỏ), dòng chú thích phạm vi của "Luôn cho phép"; lệnh hiển thị trong khung tối monospace.
- **Tên quyền thân thiện**: bảng ánh xạ id → tiếng Việt, tối thiểu: `bash`→"Chạy lệnh", `edit`→"Sửa file", `write`→"Tạo/ghi file", `read`→"Đọc file", `external_directory`→"Truy cập thư mục ngoài project", `webfetch`→"Tải trang web", `websearch`→"Tìm trên web", `task`→"Chạy agent con", `doom_loop`→"Agent lặp lại cùng thao tác"; id lạ → hiện nguyên id.
- **Token/chi phí**: ẩn dòng token khi agent đang chạy và khi cost = 0; chỉ hiện ở cuối lượt đã xong.
- **Chọn model** (sheet): nhóm "Đã kết nối" (dấu ✓ model đang chọn, nhãn "Miễn phí" cho model cost 0), nhóm "Thêm model" với 4 lối vào của task 010 (ChatGPT, Copilot, API key, Provider riêng), chú thích bảo mật.
- **Đăng nhập mã thiết bị**: mã chữ lớn monospace + "Sao chép mã", nút chính mở trang xác nhận, danh sách bước có trạng thái, chú thích hết hạn.
- **Cài đặt**: nhóm Chạy nền / Thông báo / Tự tóm tắt lane với `CupertinoSwitch` và các dòng giá trị (chạm để sửa bằng picker/action sheet).
- **Thông báo**: câu chữ theo `Notification.dc.html` ("Agent hỏi · <lane>", "Xin quyền · <lane>", "Đã xong · <lane>" kèm 1 dòng tóm tắt), thứ tự nút như thiết kế.

### 3. iPad
- Chiều rộng ≥ 768 (hoặc iPad xoay ngang): bố cục 2 cột như `iPad.dc.html` — 3 tab thành segmented control ở đầu cột trái (không có thanh tab chân); cột trái 380px danh sách session (dòng đang mở được tô `#DCE8FB`), cột phải chat; chọn lane ở trái đổi chat bên phải không chuyển trang. Màn Servers/Cài đặt ở iPad dùng cùng khung (cột trái là danh sách server khi chưa vào server).
- iPhone giữ điều hướng xếp chồng như hiện tại.

### 4. Không được làm hỏng
- Mọi key/test hiện có phải còn đúng hoặc được cập nhật tương ứng; mọi smoke tool trong `tool/` vẫn chạy được (không đổi API controller).

### 5. Test
- Widget test: chuyển tab giữ trạng thái, badge tab Chat, deep link sang tab Chat, lọc theo máy, đổi tên/lưu trữ/xoá session (fake client), tổng hợp Usage theo khoảng/máy/model + giá tự nhập.
- Widget test cho từng màn hình chính ở cả sáng/tối và iPhone/iPad (`tester.view.physicalSize`): có mặt các phần tử chính, thẻ câu hỏi/quyền gửi đúng khi chạm, bảng tên quyền, ẩn token khi đang chạy/cost 0, chọn lane trên iPad đổi chat không push route.
- **Ảnh chụp**: `tool/screenshots.dart` hoặc integration test chạy trên iOS Simulator (iPhone 16 Pro và iPad Pro 11") với dữ liệu giả, lưu PNG cho 12 màn hình tương ứng 12 file thiết kế vào `.runs/009/shots/` (không commit ảnh).

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. 12 ảnh chụp trên Simulator khớp bố cục bản thiết kế (Claude sẽ so sánh khi review).
3. `flutter build ios --simulator --debug` thành công.

## Ngoài phạm vi
- Logic kết nối, thông báo, tóm tắt, onboarding (đã có ở 006/007/010/011). Icon app / launch screen.
