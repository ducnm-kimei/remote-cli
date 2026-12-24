# Token usage từ CLI (task 102)

Assistant message và sự kiện `message.completed` có field tùy chọn:

```json
{"tokens":{"input":2,"output":99,"reasoning":83,"cache":{"read":1327,"write":687}}}
```

SSE `message.updated` mang `{messageId,tokens}` khi usage thay đổi. Các số là
snapshot tuyệt đối của một request API, không phải delta. App cập nhật theo ID;
replay một snapshot không làm tăng bộ đếm. Bridge/app cũ vẫn dùng schema cũ:
field thiếu được coi là chưa có số liệu, event/field mới có thể bỏ qua.

| Backend | Nguồn đã kiểm chứng | Hành vi |
|---|---|---|
| Claude Code 2.1.337 | `claude_stream.jsonl`, `claude_session.jsonl`, được `capture_real.py` thu và làm sạch ngày 2026-12-05 | Gửi token trong stream và lịch sử JSONL, kể cả transcript của phiên terminal |
| Antigravity 1.5.25 | `antigravity_sources.md`: initialize/auth thật; stream/result/history thành công là fixture tổng hợp | Chưa có capture usage từ lượt model thật; bỏ trống token |
| Codex | Chưa có backend/adapter trong checkout này | Chưa hỗ trợ |

Claude ánh xạ `input_tokens` → `input`, `cache_read_input_tokens` → `cache.read`,
`cache_creation_input_tokens` → `cache.write`. `output_tokens` bao gồm reasoning:
chỉ khi `output_tokens_details.thinking_tokens` có số đo, tách phần đó sang
`reasoning` và trừ khỏi `output` để tổng không trùng. Không lấy
`estimated_tokens`, không chuyển độ dài văn bản/thinking sang token.

Các block Claude cùng `message.id` được gộp thành một message. Snapshot usage
lặp lại được thay thế; `message_delta.usage` có thể bổ sung output cuối cùng.
`result.usage` và `modelUsage` là tổng chồng lên từng request nên không cộng thêm,
không dùng tổng đó làm context của request cuối. Lịch sử chỉ có thể hiện những gì
CLI đã ghi: capture JSONL có output 2 ở request tool, trong khi stream cuối ghi
182 (83 thinking); bridge giữ từng số đo gốc, không suy đoán số còn thiếu. Usage
được lưu bền trong overlay để reconnect/restart giữ được snapshot stream đầy đủ.
Overlay cũ thiếu token không xoá usage có trong transcript.

Context là `input + cache.read + cache.write` của assistant request gần nhất có
usage. App dùng cùng ngân sách/cảnh báo cho mọi backend có số liệu. Khi không có
metadata cửa sổ model đã kiểm chứng, chỉ hiển thị token và ngân sách; không đoán
model theo tên, không công bố phần trăm cửa sổ context. Thanh tiến độ lúc đó so
với ngân sách, được ghi rõ trong tooltip và nhãn trợ năng.

Với bridge backend, nút trong đồng hồ mở bộ chọn bàn giao tài khoản/CLI hiện có;
cảnh báo nhắc chọn đích và không tự chọn tài khoản thay người dùng. Các kiểm tra
ownership, phiên đang chạy/chờ quyền và giao nhận của luồng bàn giao vẫn áp dụng.
Tự bàn giao sang lane tiếp theo khi gửi tin của OpenCode tiếp tục theo policy cũ.

Kiểm thử dùng capture Claude thật, các snapshot lặp/thiếu field, phân trang JSONL,
overlay cũ, Antigravity chưa có usage, HTTP/SSE app và cảnh báo ngân sách Claude.
Không gọi CLI trả phí, không thêm dependency, không lưu credential.
