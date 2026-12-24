# Nén context trong phiên (103)

Cảnh báo context/ngân sách có nút **Nén** cạnh **Bàn giao sang phiên mới…**.
Đồng hồ context cũng mở hành động này. Backend có nén nhưng chưa có usage (như
Codex) vẫn hiện **Context** để mở nút Nén; không hiển thị số token 0 giả định.
Chỉ thao tác của người dùng mới gọi API;
đổi ngân sách, nhận usage, mở chat và reconnect không tự nén. Phiên đang chạy,
chờ quyền/câu hỏi, dừng, đồng bộ, bàn giao hoặc do terminal/workflow giữ sẽ chặn.
Client đọc lại status/pending trước khi gửi; bridge kiểm tra lại dưới lock.

| Backend | Cơ chế gốc trong transport đang dùng | Điều kiện bật |
| --- | --- | --- |
| OpenCode v1 | `POST /session/{id}/summarize`, `providerID`, `modelID`, `auto:false` | Client v1; model đang chọn/lượt trước hoặc model mặc định đã cấu hình |
| OpenCode v2 | `POST /api/session/{id}/compact`, `delivery:queue`, ID mới | OpenAPI 2.4.4 đã lưu trong repo, operation `session.compact`; giữ Basic auth của v2 |
| Claude Code | User frame `/compact` trong `-p --input-format stream-json --output-format stream-json` | Probe control `initialize` của binary đích liệt kê command `compact`; probe không gửi prompt, không chạy model, không lưu session |
| Codex 0.161.0 | `thread/compact/start` với đúng native `threadId` trên app-server stdio v2 | Giữ nguyên kiểm tra version, SHA-256 schema và handshake của 098 |
| Antigravity | Chưa có lệnh nén được kiểm chứng qua ACP/stream-json của bridge | `compact:false`, ẩn nút và hiện lý do; không gửi `/compact` hoặc prompt tóm tắt thay thế |

Bridge cũ không có capability `compact` được coi là chưa hỗ trợ, kể cả Claude
legacy mặc định vẫn có chat. CLI/probe không nhận ra hoặc timeout cũng giữ nút ẩn
và có lý do. Backend không hỗ trợ trả HTTP 501 `compaction_unsupported`.

## Bằng chứng giao thức và kết quả

- OpenCode v2: `docs/opencode-v2/openapi-2.4.4.json`, operation `session.compact`.
  `queue` tránh đưa yêu cầu vào giữa công việc nếu server nhận một lượt khác sau
  lần kiểm tra idle. V1 gọi summarize trực tiếp và chờ phản hồi `true`.
- Claude: [tài liệu Agent SDK về /compact](https://code.claude.com/docs/en/agent-sdk/skills#compact-history-with-compact)
  mô tả command trong headless/streaming, control initialization và sự kiện
  `system/compact_boundary`. Chỉ boundary `trigger:manual` của đúng native session
  rồi result kết thúc thành công mới phát `session.compacted`. Result success
  thiếu boundary có thể là “not enough messages”, nên báo chưa xác nhận, không
  công bố đã nén. Probe của binary đích là điều kiện bổ sung trước mỗi yêu cầu.
- Codex: ngày 2026-12-08 thực sự chạy `app-server generate-json-schema` với home
  tạm trong worktree, không chạy model/đọc credential. SHA-256 schema v2 vẫn là
  `62f227e897351f20fe8b8984341512d1cc4ebf42def4487bc65d36fb7c40bba6`.
  Có `ThreadCompactStartParams {threadId}`, response object rỗng, notification
  `turn/started`, `contextCompaction` item và `turn/completed`; `thread/compacted`
  vẫn có nhưng deprecated. Bridge chờ boundary và turn completed của cùng ID;
  ack RPC không được coi là đã nén. Vẫn dùng lease/process ownership, sandbox
  và resume chính thức, nhả lease sau khi hoàn tất; không phát completion của
  một câu trả lời assistant cho lượt nén.
- Antigravity: các capture/khảo sát ACP hiện có chưa xác minh lệnh nén; không
  suy ra hỗ trợ từ chức năng tự compaction hoặc thư mục backup của CLI.

HTTP 202 chỉ xác nhận nhận yêu cầu. App giữ trạng thái đang bận theo CLI, refresh
lịch sử khi có `session.compacted`; lỗi CLI hoặc thiếu boundary hiện lỗi an toàn.
Token vẫn là số đo CLI: không trừ token ước lượng hay giả lập giảm context. Nếu
CLI chưa báo usage sau nén, đồng hồ cập nhật khi có request/usage tiếp theo.

Test fake kiểm tra từng backend bật/tắt, wire v1/v2, manual-only, trạng thái bận,
boundary thiếu/lượt lỗi, giữ native ID và chặn prompt trong lượt nén. Không có
smoke model trả phí trong task; CLI Claude không có trên máy thực thi, nên xác
minh binary thật được thực hiện bằng probe headless trên server khi discovery.
