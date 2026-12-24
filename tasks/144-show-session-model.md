---
id: "144"
title: Hiện đúng model của phiên do script mở (leader/task)
phase: 5
depends: []
---
## Mục tiêu
Phiên Claude do script mở (hoặc mở lại bằng `--bg --resume`) hiện đúng model đang chạy, ví dụ `claude-sonnet-5-5`.

## Nguyên nhân (đã kiểm)
- Bridge trả `model` của phiên đúng (đọc từ transcript).
- `BridgeSession.model` được parse nhưng `normalizeSession` (`app/lib/core/bridge/bridge_session_client.dart`) bỏ mất.
- Màn chat chỉ lấy `preferences.model ?? state.lastModel ?? state.options.defaultModel`; tin Claude từ bridge không kèm model và Claude không có `defaultModel`.

## Phạm vi (file/thư mục được phép sửa)
`app/lib/`, `app/test/`.

## Yêu cầu chi tiết
1. Đưa `model` của phiên bridge tới màn chat; thứ tự: người dùng đã chọn → model trong tin mới nhất → **model của phiên** → mặc định.
2. Model của phiên đổi (làm mới danh sách/sự kiện) thì màn hình cập nhật theo.
3. Model của phiên chỉ để **hiển thị**: không tự lưu vào lựa chọn của người dùng, và không được gửi kèm tin nhắn khi người dùng chưa chọn (bridge tự giữ model của phiên).
4. Id đầy đủ không có trong danh sách chọn (`sonnet`, `haiku`, `opus`) vẫn hiện được, không lỗi.
5. Không đổi hành vi OpenCode và Codex.

## Tiêu chí nghiệm thu (kiểm tra được)
Test: phiên có `model`, chưa chọn gì → hiện model đó; gửi tin không kèm `model`; người dùng chọn model khác → hiện và gửi cái đã chọn; phiên không có model → như cũ.

## Ngoài phạm vi
Hiển thị/giữ effort, sửa bridge, script workflow.
