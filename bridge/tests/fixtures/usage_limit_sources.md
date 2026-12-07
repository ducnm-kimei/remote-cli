# Spike limit — task 073, hiệu chỉnh review vòng 1 (2026-12-07)

Nguồn: **capture thật từ transcript của người dùng 2026-12-02** trong
`~/.claude/projects/**/*.jsonl`, đã lược thông tin và được người dùng đưa trực
tiếp vào review. Báo cáo trước “không có log thật” đã bỏ sót nguồn này. Lần sửa
này dùng bằng chứng review cung cấp; không đọc HOME hoặc checkout khác.

`usage_limit_contract.json` chứa ba fixture `source=capture`:

- `capture_five_hour`: frame assistant `isApiErrorMessage=true`,
  `error=rate_limit`, `apiError=usage_limit_reached`; thông tin chính ở
  `apiErrorParams.rate_limit_info`, bản phụ ở `quotaLimits`;
  `resetsAt=1796212800`, `rateLimitType=five_hour`; text nguyên văn
  `You've hit your 5-hour limit · resets 7pm (Asia/Saigon)`.
- `capture_seven_day`: biến thể cùng envelope được review mô tả,
  `resetsAt=1796511600`, `rateLimitType=seven_day`; text nguyên văn
  `You've hit your weekly limit · resets 6am (Asia/Saigon)`. Chỉ giữ các
  trường review xác nhận, không thêm overage metadata chưa được cung cấp.
- `capture_text_only`: projection của frame five_hour ở trên, chỉ giữ error
  envelope/message text nguyên văn, bỏ apiError và metadata quota để kiểm thử
  trường hợp thiếu epoch. Đây không phải một capture độc lập mới.

Không giữ `uuid/parentUuid/requestId/cwd/sessionId` hoặc credential. Chuỗi model
`<synthetic>` là giá trị trong error frame thật; khác với nhãn provenance
`source=synthetic` ở các fixture tương thích tự dựng. `at` là đồng hồ kiểm thử
cố định (2026-12-02 10:00 UTC), không phải timestamp mới khẳng định từ capture.

Các fixture cũ `usage limit reached|epoch`, `rate_limit_event`, warning, ISO/ms
được giữ với nhãn **`source=synthetic`**. Review chưa thấy các định dạng này trong
transcript thật. Test đưa các frame capture nguyên vẹn qua stdout fake Claude;
result/errors mang text capture là ca tương thích bổ sung, không gắn nhãn capture.

Parser ưu tiên `apiErrorParams.rate_limit_info.resetsAt`, rồi `quotaLimits.resetsAt`,
trước mọi diễn giải text, kể cả khi epoch ở quá khứ. Epoch giây/ms hoặc ISO có
timezone được chuẩn hoá UTC. Thiếu epoch/ISO: `resets 7pm (Asia/Saigon)` dùng
`zoneinfo` tìm lần tới của giờ đó, luôn lớn hơn đồng hồ hiện tại; nếu qua giờ hôm
nay thì dùng ngày mai. Hỗ trợ phút (`11:30pm`, `12:40pm`) và `6am`. Không có/không
nạp được múi giờ, hoặc Python 3.8 thiếu zoneinfo → `null`, không dùng timezone
server thay thế và không thêm dependency. Đọc transcript cũ dùng timestamp frame
(hoặc mtime) làm đồng hồ sự kiện để tránh tạo lại hạn mức đã hết sau restart.

HTTP 429 chung, 529/overload, auth hoặc lỗi mạng không được coi là subscription
limit. Message API là câu cố định, không đưa text hội thoại hoặc stderr vào log.

Antigravity: fixture initialize thật 1.5.25 trong `antigravity_acp_init.json`
có `sessionCapabilities.close` nhưng không có bảo đảm `tools-off` hoặc delete
session. Hiện không có `agy` để kiểm chứng bổ sung. Bridge dùng bản cơ học,
`summaryStatus=unsupported_antigravity_summary`; `/info` ghi “Chưa hỗ trợ” cho
quota và giải thích thiếu khả năng xác minh phiên tạm không công cụ/xoá được.
