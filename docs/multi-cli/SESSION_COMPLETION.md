# Hoàn tất và lưu trữ session trên macOS/Linux

## Cơ chế đã xác minh

Kiểm tra ngày 2026-12-06 trên HP Linux, Claude Code 2.1.337,
Antigravity 1.5.25, OpenCode 1.19.6:

| CLI | Bằng chứng kết thúc thành công | Đóng và lưu trữ |
| --- | --- | --- |
| Claude Code | Stream `result` không lỗi; với phiên ngoài bridge, transcript kết thúc lượt hoặc job `state=done`, không có `inFlight` | Runtime do bridge tạo nhận EOF trên stdin sau result, đợi thoát; bridge ghi cờ lưu trữ vào SQLite |
| Antigravity ACP | Phản hồi cho đúng `session/prompt` có `stopReason=end_turn`; tool đã kết thúc | Nếu server quảng bá capability `sessionCapabilities.close`, gọi `session/close`, rồi đóng transport; bridge ghi cờ lưu trữ |
| Antigravity stream JSON | Result `status=SUCCESS`, tool đã kết thúc | EOF/đóng runtime do bridge tạo, lưu cờ trong SQLite |
| OpenCode v1 | Server idle, assistant cuối đã completed, step-finish `stop`, không có yêu cầu/todo/agent con còn chạy | `PATCH /session/{id}` với `time.archived` |
| OpenCode v2 | Cùng quy tắc trên, qua adapter chuẩn hoá v2 | `PATCH /session/{id}` với `archived:true` |

Cowork không xoá hội thoại khi xong. `claude agents --json` không trả job done;
`claude agents --json --all` vẫn trả cùng job đó. Job mẫu
`s24-06-per-phase-sessions` giữ `state=done` và session UUID cũ.
`claude stop` giữ hội thoại; `claude rm` còn có thể xoá worktree nên không dùng
để dọn danh sách của app. `agy conversations clean` và OpenCode DELETE cũng
không được dùng thay lưu trữ.

## Chính sách chung của app

Bộ điều phối ở `lanes_controller.dart` dùng cùng một cổng điều kiện cho mọi
backend. Nó chạy sau batch sự kiện và khi đồng bộ snapshot, không cần marker,
prompt bổ sung hoặc lệnh archive từ workflow. Mỗi lượt xử lý tối đa bốn ứng viên.

Lỗi, huỷ, giới hạn token, message tool-only, idle đơn thuần, todo chưa xong,
quyền/câu hỏi hoặc agent con còn chạy đều giữ phiên khả dụng. Kiểm tra lại
outbox, ghim, handoff và trạng thái CLI ngay trước archive. Phiên được người dùng
khôi phục có mốc giữ lại; cùng kết quả cũ không bị archive ngay vì hoàn tất,
nhưng vẫn theo quy tắc im lặng N phút tính từ lúc khôi phục.

Bridge quảng bá capability `complete`. App gửi PATCH với `reason=completed`
và `expectedUpdatedAt`; bridge so phiên bản và trạng thái dưới khoá, đóng runtime
ngoài khoá, rồi kiểm tra lại trước khi lưu. Bridge cũ không quảng bá capability
này vẫn dùng hành vi cũ cho đến khi app tải bản bridge mới lên lúc kết nối.

OpenCode không có API archive compare-and-set. App kiểm tra quyền/câu hỏi/todo,
trạng thái và kết quả cuối trước PATCH; sau PATCH đọc lại ID tin cuối và trạng
thái. Có lượt mới chen vào hoặc không xác minh được thì khôi phục. Đây là bảo vệ
bù trừ; native API vẫn có một khoảng đua nhỏ giữa các lần đọc. TUI đang mở có
thể idle: process tương tác không tự biến trạng thái native idle thành busy;
process headless đang chạy vẫn chặn archive.

Gửi lượt mới vào phiên đã tự lưu trữ đưa nó về danh sách chính. Cờ archive do
hoàn tất không tự bị xoá vì rename, summary hoặc transcript flush cuối cùng;
bridge cần prompt mới hoặc bằng chứng lượt mới đang chạy. Archive thủ công
tiếp tục chỉ khôi phục bằng hành động Khôi phục/gửi tin của người dùng.

## Phần chạy trên server và giới hạn tín hiệu

Bridge kiểm tra các phiên Claude/Antigravity đã biết bằng metadata mỗi khoảng
hai giây, chia lô 32 phiên và dùng chung một snapshot process cho cả lô.
Vì vậy phiên ngoài app vẫn được xử lý sau khi app ngắt kết nối. Việc phát hiện
session UUID hoàn toàn mới vẫn thuộc bộ quét project hiện có. OpenCode dùng
HTTP/SSE native khi app kết nối, không cần workflow gọi archive.
Bridge cũng báo khi process OpenCode đã thoát, để session headless không bị giữ
ở trạng thái running của snapshot cũ. App vẫn đọc kết quả native trước archive.

Tiến trình do bridge sở hữu được đóng sau kết quả cuối. Terminal bên ngoài vẫn
do người dùng/CLI sở hữu; app có thể lưu trữ hội thoại đã hoàn tất trong lúc
terminal tương tác idle mà không ép dừng terminal. Job headless phải hết hoạt
động mới được lưu trữ. Với một CLI/version không cung cấp bằng chứng thành công,
bộ điều phối hoàn tất giữ phiên hiển thị; bộ dọn im lặng cũ là chính sách riêng.
Antigravity native `session/list` không được mặc nhiên coi là hoàn tất chỉ vì idle.

## Xác minh process trên hai hệ điều hành

- Linux: `procStart` dạng chuỗi số có thể là field 22 của `/proc/<pid>/stat`
  (clock ticks). So khớp với đúng PID và đúng tick, không đổi tick thành epoch.
  Tên process có dấu cách/dấu ngoặc vẫn được phân tích đúng.
- macOS và định dạng CLI cũ: hỗ trợ epoch giây/millisecond, ISO timestamp và
  chuỗi `lstart` UTC/local. Không có process hoặc thời điểm khởi động lệch thì
  bỏ tín hiệu; PID bị dùng lại không được coi là worker cũ.
- Quét nền chậm không ghi đè snapshot process mới hơn. Các reader metadata dùng
  khoá riêng; không giữ khoá SQLite trong lúc đóng pipe hoặc đợi process.

## Kiểm tra

`test_session_completion.py` dùng process/pipe/ACP giả thật trong thư mục tạm,
bao gồm hoàn tất → thoát process → archive → đọc lịch sử → gửi lượt tiếp theo,
cho cả Claude và Antigravity. Cùng suite chạy được trên macOS và Linux; ca procfs
thật chỉ chạy trên Linux. Không thay đổi session, transcript hay worktree thật.

`session_completion_test.dart` kiểm tra cùng vòng đời trên cả ba backend,
OpenCode v1/v2, native archive SSE, prompt chen giữa PATCH, lỗi xác minh sau
PATCH, khôi phục thủ công và agent cháu còn chạy.

Kiểm thử Linux từ checkout hiện tại:

```sh
python3 bridge/tests/completion_smoke.py nguyenduc-kimei@100.127.166.37
```

Script chỉ chuyển source và fixture vào thư mục tạm, chạy test rồi tự dọn;
không triển khai hoặc khởi động lại bridge đang phục vụ người dùng.
