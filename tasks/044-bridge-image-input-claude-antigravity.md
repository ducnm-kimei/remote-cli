---
id: "044"
title: Gửi ảnh trong chat cho Claude Code và Antigravity (hiện chỉ opencode nhận được ảnh)
phase: 6
depends: ["038", "040"]
---
## Bối cảnh (người dùng 2026-12-06)
"chỉ opencode gửi được ảnh thôi, còn claude hoặc anti thì không gửi được ảnh."

Đã kiểm tra:
- 038 làm xong phần app + upload SFTP, nhưng chỉ bật cho opencode: `BridgeSessionClient.promptWithAttachments` (`app/lib/core/bridge/bridge_session_client.dart` ~358) ném `UnsupportedError('Backend này chưa hỗ trợ nhận ảnh.')` khi có ảnh; `BackendCapabilities.imageInput` mặc định `false` cho backend bridge (`backend_capabilities.dart`), nên nút đính kèm bị disable.
- Bridge `/sessions/{id}/prompt` (`bridge/rc_bridge.py` ~1643) chỉ nhận `text` (+`model`), không có trường ảnh.
- **Antigravity**: agy 1.5.25 thật, `agy acp` `initialize` trả `agentCapabilities.promptCapabilities = {"image": true, "audio": false, "embeddedContext": true}` (đã kiểm chứng trong HOME tạm). Nghĩa là ACP `session/prompt` nhận block ảnh.
- **Claude Code** 2.1.337: chế độ `-p --input-format stream-json` nhận `message.content` là danh sách block, gồm `{"type":"image","source":{"type":"base64","media_type":"image/png","data":"…"}}`. Bridge hiện gửi `content` là chuỗi (`ClaudeProcess.send`). Cần xác nhận bằng smoke thật (xem Kiểm thử).
- Ảnh đã được app upload qua SFTP vào `<thư mục session>/.remotecli-attachments/<id-session-base64url>/` (038, `outbox_controller.dart` ~629), tên file đã làm sạch, không ghi đè.

## Yêu cầu
1. **Giao thức bridge**: `POST /sessions/{id}/prompt` nhận thêm `attachments: [{path, mime, name}]` (tuỳ chọn, tối đa số lượng/kích thước bằng giới hạn của 038). **Ảnh không đi qua HTTP của bridge**: dùng file đã upload bằng SFTP (đường dẫn tuyệt đối trên server). Bridge **phải xác thực đường dẫn**: realpath nằm dưới `<directory của session>/.remotecli-attachments/` của chính session đó (không symlink thoát ra, không `..`), là file thường, thuộc người dùng bridge, mime ∈ png/jpeg/gif/webp khớp magic bytes, kích thước ≤ giới hạn; sai → `400 invalid_attachment` với thông báo tiếng Việt, không đọc file. Không log đường dẫn/nội dung ảnh.
2. **Claude**: khi có ảnh, `ClaudeProcess.send` gửi `content` là danh sách `[text?, image…]` (base64 từ file đã xác thực); ảnh lớn hơn giới hạn API của Claude (~5 MB mỗi ảnh) → báo lỗi rõ ràng (hoặc app đã giới hạn ở 038 — kiểm tra khớp), không cắt im lặng. Prompt chỉ có ảnh (không text) vẫn gửi được. Lịch sử: tin đã gửi hiển thị dấu hiệu có ảnh + tên file (dựa trên `idempotency` và nội dung lưu; khi đọc lại từ transcript Claude, block ảnh hiển thị thành "ảnh đính kèm", không phải base64).
3. **Antigravity**: dùng ACP `session/prompt` với block `{"type":"image","mimeType":…,"data":<base64>}` chỉ khi `promptCapabilities.image == true` (đọc từ `initialize`, lưu trong `/info`); nếu agy không báo hỗ trợ → `capabilities.imageInput=false` cho agy và nút bị disable kèm lý do.
4. **Capability**: `/info` trả `capabilities.imageInput` theo từng backend (Claude: true khi smoke xác nhận; agy: theo `promptCapabilities.image`). App đọc cờ này để bật nút đính kèm; server bridge cũ (không có cờ) → vẫn disable (hành vi hiện tại).
5. **App**: `BridgeSessionClient.promptWithAttachments` gửi `attachments` (đường dẫn `remotePath` đã upload) thay vì ném lỗi; giữ nguyên upload SFTP, preview, bỏ ảnh, retry không upload trùng, giữ bản nháp khi lỗi (038). Không thêm dependency.
6. **Tương thích**: tin text-only, outbox, retry theo `id` (idempotent), permission, auto-approve (019) không đổi hành vi. Prompt trùng `id` với ảnh khác nội dung → 409 như hiện nay (digest phải gồm danh sách ảnh).
7. Bảo mật: không đọc file ngoài thư mục đính kèm của session; không tin `mime`/`name` từ client; giới hạn tổng bộ nhớ khi mã hoá base64; không giữ ảnh trong RAM sau khi gửi.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**` (kể cả fake claude/agy hỗ trợ ảnh), `app/lib/core/bridge/**`, `app/lib/core/agents/backend_capabilities.dart`, `app/lib/core/agents/bridge_backend.dart`, `app/lib/core/agents/multi_agent_client.dart`, `app/lib/core/outbox/**` (chỉ nếu cần truyền `remotePath`), `app/lib/features/chat/**` (chỉ chỗ hiển thị/disable), `docs/multi-cli/DESIGN.md`, test tương ứng. Làm sau 040 (cùng chạm bridge/chat).

## Kiểm thử
- Python: prompt có ảnh hợp lệ → fake claude nhận `content` dạng danh sách có block ảnh base64 đúng bytes; fake agy ACP nhận block ảnh; đường dẫn ngoài thư mục đính kèm / symlink / `..` / file không phải ảnh (magic bytes sai) / quá lớn / của session khác → `400 invalid_attachment`, không đọc file; digest khác khi ảnh khác (409); `/info` cờ `imageInput` theo từng backend; agy không báo `image` → false.
- Dart: capability bật nút cho Claude/agy khi cờ true, disable khi false/bridge cũ; `promptWithAttachments` gửi `attachments` đúng; lỗi 400 giữ bản nháp + ảnh; retry không upload lại.
- **Smoke thật bắt buộc** (ảnh kiểm thử không nhạy cảm, nhỏ, ví dụ hình có chữ/hình khối đơn giản; chỉ dùng tài khoản/CLI sẵn có, ghi rõ chi phí rất nhỏ): (a) Claude: gửi ảnh + "mô tả ảnh" qua bridge thật, xác nhận câu trả lời dựa trên nội dung ảnh; (b) Antigravity: tương tự nếu đã đăng nhập, nếu chưa đăng nhập được thì ghi rõ chưa thử và giữ cờ theo `promptCapabilities`. Nếu một backend không đọc được ảnh dù cờ báo true → `imageInput=false` cho backend đó và nêu rõ trong báo cáo (không bật tính năng không hoạt động).

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo nêu backend nào thật sự đọc được ảnh (kèm kết quả smoke) và backend nào còn disable cùng lý do.

## Ngoài phạm vi
- Video, tài liệu, tệp tuỳ ý; chỉnh sửa ảnh trong app.
- Gửi ảnh khi app/server dùng đường khác ngoài SFTP của 038.
