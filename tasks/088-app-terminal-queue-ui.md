---
id: "088"
title: App — gửi tin vào phiên terminal qua queue (gửi khi rảnh / dừng và gửi ngay)
phase: 6
depends: ["072", "087"]
---
## Yêu cầu
1. Phiên mở qua rcc: ô nhập mở; mặc định "Gửi khi rảnh", thêm "Dừng và gửi ngay" có xác nhận (lệnh đang dở có thể để file sửa nửa chừng).
2. Hiện tin đang chờ kèm lý do (bận, chờ quyền, đang gõ dở), huỷ được; trạng thái không chắc đã giao thì hỏi, không tự gửi lại. Giữ qua restart app.
3. Phiên không qua rcc: giữ hành vi 071, hướng dẫn mở bằng `rcc`.
4. Màn server: đề nghị bật/tắt alias, giải thích file sẽ sửa; mặc định tắt.
## Nghiệm thu
Test Dart cho các trạng thái trên; `scripts/verify.sh` xanh; `flutter build ios --simulator --debug` thành công.

## Đã có sẵn (072, 087) — dùng lại, không viết lại
Đọc mục "Điều khiển phiên terminal" trong `docs/multi-cli/DESIGN.md`.
- Bridge báo capability `terminalQueue: true` cho backend `claude`. Không có capability này thì giữ giao diện cũ.
- `GET /sessions/{id}/queue` -> `{injectable: true|null, items: [{id, text, state, error, createdAt}]}`.
- `POST /sessions/{id}/queue` `{id, text, mode}` (`mode`: `idle` | `now`) -> 202; gửi lại cùng `id` không tạo tin mới.
- `DELETE /sessions/{id}/queue/{itemId}`. Lỗi 409: `terminal_unavailable`, `queue_full`, `queue_item_sending`.
- `state`: `queued`, `sending`, `delivered`, `unknown` (không xác nhận được), `failed` (chữ có thể còn trong ô nhập). `unknown`/`failed` không bao giờ tự gửi lại.
- Bridge không trả lý do đang chờ; suy từ trạng thái phiên app đã có (đang chạy, chờ quyền), còn lại ghi chung là "terminal đang bận hoặc đang gõ dở".
- `now` chỉ dừng được khi lượt đang chạy đã có câu trả lời hoặc lời gọi tool; chữ trong hộp xác nhận không được hứa là luôn dừng ngay.
- Alias: `RccInstaller` (`app/lib/core/bridge/rcc_installer.dart`): `status()`, `setAliases(bool)`, `RccStatus.problem`; `RcBridgeConnection.rcc`.

## Phạm vi file
Chỉ `app/` (kể cả test). **Không sửa `bridge/`** — đang có task khác sửa bridge song song. Không đổi `pubspec.yaml` dependencies.
Chữ trên giao diện bằng tiếng Việt, code và comment bằng tiếng Anh.
