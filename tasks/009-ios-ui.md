---
id: "009"
title: Giao diện mang dáng iOS theo bản thiết kế đã duyệt (iPhone + iPad)
phase: 5
depends: ["011"]
---
## Mục tiêu
Làm lại giao diện toàn app theo bản thiết kế iOS người dùng đã duyệt (2026-12-04). Không đổi logic/luồng dữ liệu — chỉ lớp trình bày, cộng vài chỉnh sửa UX đã ghi nhận khi review.

## Nguồn thiết kế (bắt buộc đọc trước)
`docs/design/ios/*.dc.html` — mỗi file là một màn hình HTML tĩnh (390×844; iPad 1180×820). Đọc màu, cỡ chữ, khoảng cách, bo góc trực tiếp từ thuộc tính `style`. Ánh xạ:

| File | Màn hình trong app |
|---|---|
| `Main.dc.html` | Danh sách server (`server_list_screen.dart`) |
| `Lanes.dc.html` | Danh sách lane (`lanes_screen.dart`) |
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

### 2. Từng màn hình — theo đúng bản thiết kế
- **Servers**: nhóm "Đang kết nối" / "Chưa kết nối"; mỗi dòng icon server, chấm trạng thái, `user@host · opencode <ver>`, nhãn "N cần bạn" (từ task 007); dòng đang kết nối lại hiện chữ cam "Đang kết nối lại… lần N · thử lại sau Xs"; ô tìm kiếm lọc server/lane; thẻ gợi ý "Nhận thông báo khi khoá máy" khi công tắc chạy nền đang tắt (ẩn được, nhớ lựa chọn); nhóm "Model & provider". Vuốt dòng để Sửa/Xoá (thay cho nút ⋯).
- **Lanes**: tiêu đề lớn = tên server + dòng trạng thái; thẻ "Đang dùng model miễn phí" (task 010) khi đúng như vậy; nhóm **"Cần bạn · N"** luôn trên cùng (nút "Trả lời"/"Duyệt"), rồi nhóm theo project; lane đang chạy hiện việc đang làm + nhãn `ctx N%` (task 011); lane đã chuyển hiện mờ "Mở lane mới".
- **Chat**: thanh tiêu đề 2 dòng (tiêu đề lane / project · server) + hàng 3 nút có chữ: **model ▾** (mở sheet chọn model), **Agent: <tên> ▾**, **đồng hồ context** (task 011). Tin người dùng: bong bóng xanh bên phải; trả lời của agent: chữ thường không bong bóng; tool call: thẻ trắng gọn, mỗi tool một dòng (icon trạng thái + động từ tiếng Việt "Đọc / Sửa / Chạy / Tìm" + đích), chạm để mở chi tiết/diff. Ô nhập bo tròn + nút ＋; nút gửi ↔ ⏹ dừng.
- **Thẻ câu hỏi / xin quyền** (giữ nguyên hành vi chạm-là-gửi của task 005): đúng bố cục `Chat.dc.html` / `Permission.dc.html`. Xin quyền: nút chính **Cho phép lần này** (xanh, full width), hàng dưới **Luôn cho phép** / **Từ chối** (đỏ), dòng chú thích phạm vi của "Luôn cho phép"; lệnh hiển thị trong khung tối monospace.
- **Tên quyền thân thiện**: bảng ánh xạ id → tiếng Việt, tối thiểu: `bash`→"Chạy lệnh", `edit`→"Sửa file", `write`→"Tạo/ghi file", `read`→"Đọc file", `external_directory`→"Truy cập thư mục ngoài project", `webfetch`→"Tải trang web", `websearch`→"Tìm trên web", `task`→"Chạy agent con", `doom_loop`→"Agent lặp lại cùng thao tác"; id lạ → hiện nguyên id.
- **Token/chi phí**: ẩn dòng token khi agent đang chạy và khi cost = 0; chỉ hiện ở cuối lượt đã xong.
- **Chọn model** (sheet): nhóm "Đã kết nối" (dấu ✓ model đang chọn, nhãn "Miễn phí" cho model cost 0), nhóm "Thêm model" với 4 lối vào của task 010 (ChatGPT, Copilot, API key, Provider riêng), chú thích bảo mật.
- **Đăng nhập mã thiết bị**: mã chữ lớn monospace + "Sao chép mã", nút chính mở trang xác nhận, danh sách bước có trạng thái, chú thích hết hạn.
- **Cài đặt**: nhóm Chạy nền / Thông báo / Tự tóm tắt lane với `CupertinoSwitch` và các dòng giá trị (chạm để sửa bằng picker/action sheet).
- **Thông báo**: câu chữ theo `Notification.dc.html` ("Agent hỏi · <lane>", "Xin quyền · <lane>", "Đã xong · <lane>" kèm 1 dòng tóm tắt), thứ tự nút như thiết kế.

### 3. iPad
- Chiều rộng ≥ 768 (hoặc iPad xoay ngang): bố cục 2 cột như `iPad.dc.html` — cột trái 380px danh sách lane (dòng đang mở được tô `#DCE8FB`), cột phải chat; chọn lane ở trái đổi chat bên phải không chuyển trang. Màn Servers/Cài đặt ở iPad dùng cùng khung (cột trái là danh sách server khi chưa vào server).
- iPhone giữ điều hướng xếp chồng như hiện tại.

### 4. Không được làm hỏng
- Mọi key/test hiện có phải còn đúng hoặc được cập nhật tương ứng; mọi smoke tool trong `tool/` vẫn chạy được (không đổi API controller).

### 5. Test
- Widget test cho từng màn hình chính ở cả sáng/tối và iPhone/iPad (`tester.view.physicalSize`): có mặt các phần tử chính, thẻ câu hỏi/quyền gửi đúng khi chạm, bảng tên quyền, ẩn token khi đang chạy/cost 0, chọn lane trên iPad đổi chat không push route.
- **Ảnh chụp**: `tool/screenshots.dart` hoặc integration test chạy trên iOS Simulator (iPhone 16 Pro và iPad Pro 11") với dữ liệu giả, lưu PNG cho 9 màn hình tương ứng 9 file thiết kế vào `.runs/009/shots/` (không commit ảnh).

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. 9 ảnh chụp trên Simulator khớp bố cục bản thiết kế (Claude sẽ so sánh khi review).
3. `flutter build ios --simulator --debug` thành công.

## Ngoài phạm vi
- Logic kết nối, thông báo, tóm tắt, onboarding (đã có ở 006/007/010/011). Icon app / launch screen.
