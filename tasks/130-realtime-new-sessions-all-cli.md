---
id: "130"
title: Phiên mới của mọi CLI hiện trên app gần như tức thì (không chờ quét 5 phút)
phase: 1
depends: ["129"]
---
## Vấn đề (đã đọc code và kiểm trên server thật)
- Bridge chỉ phát hiện phiên không do chính nó mở (terminal, `claude --bg` do daemon, workflow, CLI khác) bằng quét định kỳ `scan_interval = 300` giây; mỗi lần quét 11–21 giây trên server lớn.
- Sự kiện SSE `session.created` chỉ được phát cho Codex. Phiên Claude/Antigravity/OpenCode tìm thấy qua quét chỉ cập nhật ngầm, app phải làm mới danh sách mới thấy.
- Người dùng cần phiên mới hiện ngay trên app, **cho mọi CLI**, không riêng Claude.

## Yêu cầu
1. **Bộ phát hiện thay đổi rẻ cho từng backend** (Claude, Codex, Antigravity, OpenCode): mỗi backend có nơi lưu/đăng ký phiên riêng (ví dụ registry `sessions/<pid>.json` của từng account Claude, thư mục rollout/state của Codex theo từng `CODEX_HOME`, kho hội thoại của Antigravity, kho phiên của OpenCode). Tìm các nơi đó **từ code bridge đang dùng** (đừng giả định đường dẫn mới). Bridge kiểm tra thay đổi bằng `stat` thời điểm sửa/số mục của thư mục (chu kỳ 1–2 giây, một luồng nền chung, không đọc nội dung khi chưa đổi); có thay đổi thì chỉ đọc **đúng mục mới hoặc đã đổi**, không quét toàn bộ.
2. Phát `session.created` (phiên mới) và `session.updated` (đổi trạng thái/tiêu đề) qua SSE hiện có cho **mọi backend**, cùng hình dạng dữ liệu như phiên bridge đã liệt kê. Không phát trùng nếu phiên đã biết; không phát cho tiến trình dùng chung hay server (`opencode serve`, `codex app-server`).
3. **Báo trực tiếp từ wrapper:** khi `rcc` hoặc wrapper `link-bin` khởi động một phiên (mọi CLI nó hỗ trợ), nó gửi ngay một thông báo "đã mở" tới bridge qua socket cục bộ có xác thực (uid như hiện có), để phiên hiện tức thì; thông báo này chỉ là gợi ý, bridge vẫn xác minh bằng bằng chứng tiến trình sống/registry trước khi phát. Bridge không chạy thì wrapper vẫn chạy bình thường, không lỗi, không chờ.
4. **Quét đầy đủ** giữ làm lưới an toàn; được phép tăng chu kỳ lên tối đa 900 giây khi bộ phát hiện nhanh hoạt động bình thường. Không làm tăng tải HP: tổng số `stat` mỗi giây phải nhỏ và có giới hạn theo số thư mục theo dõi.
5. **App:** nhận `session.created` của mọi backend và thêm phiên vào danh sách ngay, đúng account/thư mục; áp dụng cùng quy tắc ẩn/gộp hiện có (phiên con, worktree, workflow). Không nhấp nháy, không trùng. Kết nối lại SSE thì đồng bộ phần bị lỡ.
6. Không dùng thư viện ngoài; Python stdlib. Không log nội dung phiên hay prompt. Mỗi backend không có nơi theo dõi đáng tin cậy thì ghi rõ trong báo cáo và rơi về quét định kỳ.

## Test
Thư mục giả cho từng backend: thêm mục mới -> phát `session.created` đúng một lần trong ≤3 giây; sửa -> `session.updated`; không đổi -> không đọc lại và không phát; tiến trình server dùng chung không bị phát; thông báo từ wrapper chưa được xác minh thì không phát; bridge không chạy thì wrapper không lỗi. Test app: nhận `session.created` mỗi backend và thêm đúng một lần.

## Phạm vi file
bridge/rc_bridge.py, bridge/rcc, bridge/tests/*, app/lib/core/bridge/*, app/lib/features/lanes/*, test tương ứng
