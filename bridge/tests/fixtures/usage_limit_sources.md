# Spike limit — 2026-12-07, task 073

`command -v claude` và `command -v agy` trong worktree không tìm thấy binary.
Các fixture bridge hiện có không chứa `rate_limit_event`, `usage limit reached`,
`hit your limit` hoặc stderr chạm hạn mức. Không đọc HOME/checkout khác để tìm
credential hay nhật ký, theo giới hạn của task. Không có log thật do người dùng
cung cấp. **Chưa thu được mẫu limit thật; không có fixture nào ở đây là capture.**

`usage_limit_contract.json` là dữ liệu **tổng hợp để kiểm thử hợp đồng**, dựa trên
các marker/envelope nêu trong prompt task 073. Các biến thể nested/direct,
milliseconds, ISO và scope là ca kiểm thử parser, chưa được xác nhận với CLI
thật trên server. Giữ provenance này khi bổ sung capture thực tế sau này.
Parser không coi HTTP 429, 529, lỗi auth hay chữ “quota” chung là subscription
limit. Mốc reset dạng giờ con người thiếu ngày xác định được trả `null`, không
suy đoán ngày/múi giờ. Message trả API là câu cố định, không chứa stderr thô.

Antigravity: fixture initialize thật 1.5.25 trong `antigravity_acp_init.json`
có `sessionCapabilities.close` nhưng không có bảo đảm `tools-off` hoặc delete
session. Hiện không có `agy` để kiểm chứng bổ sung. Bridge dùng bản cơ học,
`summaryStatus=unsupported_antigravity_summary`; `/info` ghi “Chưa hỗ trợ” cho
quota và giải thích thiếu khả năng xác minh phiên tạm không công cụ/xoá được.
