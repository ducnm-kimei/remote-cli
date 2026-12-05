---
id: "027"
title: Khung đa CLI — chọn CLI sau SSH, phát hiện/cài, nhớ lựa chọn, session có logo CLI
phase: 6
depends: ["025", "026"]
---
## Bối cảnh (người dùng, 2026-12-05)
"App chỉ mới dùng được với opencode; người dùng Claude hoặc Antigravity chưa dùng được. Khi SSH thành công cho phép chọn CLI sẽ dùng, chưa có thì app tự cài, đăng nhập ngay ở màn kết nối; lần kết nối sau đã có thì tự động. Màn Chat hiện session của nhiều AI, mỗi session có logo CLI ở đầu."
Thiết kế chung: **`docs/multi-cli/DESIGN.md`** — đọc trước. Task này làm **khung trong app** với opencode là backend duy nhất đang hoạt động; Claude/Antigravity được nối ở task 031 (bridge ở 028/030, đăng nhập ở 029).

## Yêu cầu
1. **Mô hình**: `enum AgentBackendId { opencode, claude, antigravity }`; giao diện `AgentBackend` (phát hiện, cài, trạng thái đăng nhập, mở kết nối, client session/chat) — cài đặt `OpencodeBackend` bọc toàn bộ luồng hiện có (v1/v2) **không đổi hành vi**. `Lane`/session có trường `backend`.
2. **Hồ sơ server** lưu `enabledBackends` (mặc định cho hồ sơ cũ: `{opencode}` → người dùng cũ không thấy gì khác).
3. **Màn kết nối**: sau bước SSH OK, nếu hồ sơ **chưa từng chọn** CLI (hồ sơ mới) → bước "Chọn CLI": danh sách 3 CLI có logo, trạng thái phát hiện trên server (đã cài + phiên bản / chưa cài), chọn nhiều; nút "Tiếp tục". CLI chưa cài được chọn → cài (opencode: luồng hiện có; Claude/Antigravity: lệnh trong DESIGN.md, có log tiến trình, timeout, lỗi rõ + Chi tiết đã che secret). Lựa chọn được lưu; **lần sau bỏ qua bước này**, kết nối tự động các backend đã bật. Cài đặt server có mục "CLI" để bật/tắt/cài thêm sau.
4. Backend chưa có triển khai (Claude/Antigravity trước task 031) → sau khi cài, hiện trạng thái "Đã cài — sắp hỗ trợ điều khiển" thay vì lỗi; không chặn opencode.
5. **Danh sách session (tab Chat)**: gộp session của mọi backend đang bật của mọi server, sắp theo cập nhật gần nhất; mỗi dòng có **logo CLI** nhỏ ở đầu (opencode / Claude / Antigravity — asset SVG/PNG nhỏ trong `app/assets/cli/`, dùng logo chính thức hoặc ký hiệu nhận diện đơn giản kèm tên, ghi nguồn trong README asset). Bộ lọc nhanh theo CLI. Sheet "Session mới" có chọn CLI (chỉ các CLI đã bật và đã sẵn sàng).
6. Logo cũng hiện ở tiêu đề màn chat và thông báo.

## Phạm vi file
`app/lib/core/**` (thêm `core/agents/`), `app/lib/features/servers/**`, `app/lib/features/lanes/**`, `app/lib/features/chat/**` (chỉ tiêu đề/logo), `app/lib/features/settings/**`, `app/assets/cli/**`, `app/pubspec.yaml` (khai báo asset; không thêm dependency trừ khi bắt buộc — nếu cần SVG thì dùng PNG thay vì thêm package), test tương ứng.

## Kiểm thử
- Hồ sơ cũ → `enabledBackends == {opencode}`, kết nối như trước (toàn bộ test cũ xanh, smoke v1/v2 OK).
- Hồ sơ mới: SSH OK → bước chọn CLI; fake SSH báo `claude` chưa cài → chọn → lệnh cài đúng được chạy, log stream, lỗi được che secret; lần kết nối 2 không hiện bước chọn.
- Danh sách gộp nhiều backend (fake) sắp đúng, logo đúng, lọc đúng.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` OK. 3. Golden/ảnh: bước chọn CLI; danh sách session có logo 3 loại.
