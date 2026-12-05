---
id: "029"
title: Đăng nhập CLI ngay trên màn kết nối (PTY qua SSH, bắt URL, nhập code)
phase: 6
depends: ["027"]
---
## Bối cảnh
Xem `docs/multi-cli/DESIGN.md`. Claude Code và Antigravity cần đăng nhập (OAuth trình duyệt + dán code, hoặc API key); headless không tự đăng nhập được. Người dùng muốn đăng nhập **ngay trên màn kết nối**.

## Yêu cầu
1. Sau bước chọn/cài CLI (027), với mỗi backend đã bật mà **chưa đăng nhập** → bước "Đăng nhập <CLI>" trên màn kết nối, có 2 cách:
   - **Tài khoản (khuyến nghị)**: mở PTY qua SSH chạy lệnh đăng nhập của CLI (Claude: `claude setup-token` hoặc luồng `/login` — kiểm tra CLI thật để chọn lệnh phù hợp nhất cho máy không có trình duyệt; Antigravity: phiên `agy` tương tác lần đầu). App hiển thị output gọn (ẩn mã điều khiển ANSI), **tự phát hiện URL** → nút "Mở trình duyệt" (Safari), ô "Dán mã" gửi vào PTY, phát hiện thành công/thất bại theo output + kiểm tra lại trạng thái đăng nhập.
   - **API key**: ô nhập key (Claude: `ANTHROPIC_API_KEY`; Antigravity: `GEMINI_API_KEY` + `modelProvider` theo DESIGN.md) → lưu trên **server** vào file cấu hình riêng quyền 600 do bridge đọc (không lưu key trong app ngoài secure storage tạm thời, không log).
2. Có thể bỏ qua ("Để sau") — backend đó hiện "Chưa đăng nhập" ở danh sách và trong Cài đặt server có nút đăng nhập lại.
3. Dùng chung cho `opencode auth` nếu luồng onboarding opencode hiện có không đủ (tuỳ chọn, ghi rõ trong báo cáo).
4. Bảo mật: không ghi output PTY chứa token/code vào log; che chuỗi giống token trong Chi tiết lỗi.

## Phạm vi file
`app/lib/core/ssh/**` (PTY), `app/lib/core/agents/**`, `app/lib/features/servers/**`, `bridge/**` (đọc file key), test tương ứng.

## Kiểm thử
- Fake PTY phát output có URL + prompt "Paste code" → app hiện nút mở URL, gửi code đúng, nhận "Login successful" → trạng thái đăng nhập OK.
- Output lỗi/timeout → thông báo rõ, thử lại được. API key → file server quyền 600, không xuất hiện trong log.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. Build iOS simulator OK. 3. Báo cáo ghi lệnh đăng nhập đã chọn cho từng CLI và lý do.
