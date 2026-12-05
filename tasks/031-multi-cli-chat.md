---
id: "031"
title: Điều khiển session Claude/Antigravity từ app (danh sách, chat, quyền, dừng) qua rc-bridge
phase: 6
depends: ["027", "028"]
---
## Bối cảnh
Xem `docs/multi-cli/DESIGN.md`. 027 có khung đa backend + logo; 028 có rc-bridge + `RcBridgeClient`. Task này nối chúng: backend `claude` (và `antigravity` khi 030 đã merge — nếu chưa thì để sẵn theo capabilities) hoạt động đầy đủ trong app.

## Yêu cầu
1. `ClaudeBackend` / `AntigravityBackend` cài `AgentBackend` dùng `RcBridgeClient`: bootstrap bridge (028) khi server có backend này được bật, tunnel 4097, SSE `/events`.
2. Danh sách session: session Claude/Antigravity từ bridge gộp vào danh sách chung với logo; trạng thái busy/idle/error; tự dừng lane treo (021) và nhãn "không phản hồi" hoạt động như opencode (abort → `/interrupt`).
3. Chat: lịch sử + stream (timeline kiểu Claude của task 024: gom tool/thinking), gửi qua **outbox** (026, idempotent `id`), dừng, thẻ xin quyền (once/always/reject), chọn model nếu backend hỗ trợ (Claude: `--model`), tạo session mới chọn CLI + thư mục.
4. Tính năng không có theo `capabilities` → ẩn (không crash, không nút chết).
5. Thông báo đẩy (task 016) cho session Claude/Antigravity: xong lượt, cần quyền, lỗi — qua bộ chống trùng hiện có.

## Phạm vi file
`app/lib/core/agents/**`, `app/lib/core/bridge/**`, `app/lib/features/**`, test, `app/tool/` (smoke).

## Kiểm thử
- Fake bridge (HTTP+SSE) với fixture của 028: danh sách gộp, mở chat thấy lịch sử, gửi → stream → completed, quyền → reply, interrupt, outbox khi mất kết nối.
- Smoke có điều kiện: bridge thật + claude thật trên máy dev qua tunnel giả lập (localhost), một lượt "pong" + một lượt cần quyền.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. Build iOS simulator OK. 3. Golden: danh sách có session opencode + Claude; chat Claude có khối hoạt động thu gọn và thẻ quyền. 4. Smoke Claude thật xanh (báo cáo kèm output).
