---
id: "102"
title: Bridge gửi số token cho Claude Code và Antigravity để app hiện context và cảnh báo
phase: 6
depends: []
---

## Mục tiêu

App đã có đồng hồ context, ngân sách cảnh báo và bàn giao phiên (`handoff_policy.dart`, `chat_controls.dart`) nhưng bridge không gửi token, nên chỉ OpenCode dùng được. Mọi CLI có số liệu thật phải dùng được.

## Phạm vi

`bridge/rc_bridge.py`, `bridge/tests`, `app/lib`, `app/test`, `docs/multi-cli`. Không thêm dependency.

## Yêu cầu chi tiết

1. Message assistant từ bridge có `tokens` cùng dạng OpenCode (`input`, `output`, `reasoning`, `cache.read`, `cache.write`), cả khi stream trực tiếp lẫn khi đọc lịch sử từ log, kể cả phiên chạy ở terminal.
2. Claude Code: lấy từ `usage`; không cộng trùng nhiều block của cùng một request.
3. Antigravity (và Codex nếu đã có trên main): chỉ lấy khi CLI thật sự cung cấp, xác minh bằng mẫu thật; không có thì để trống và ghi rõ trong docs, không ước lượng giả.
4. Đồng hồ context, cảnh báo ngân sách, nút bàn giao hoạt động với mọi backend có token. Cửa sổ model không biết thì chỉ dùng ngân sách, không đoán phần trăm.
5. Bridge cũ hoặc app cũ vẫn chạy bình thường.

## Tiêu chí nghiệm thu

- Test với fixture: Claude stream và lịch sử, không cộng trùng, backend không có số liệu, cảnh báo cho phiên Claude.
- `scripts/verify.sh` xanh.
