---
id: "064"
title: Chat Claude báo "Tiến trình CLI đã đóng trước khi hoàn thành" dù câu trả lời đã đầy đủ — thiếu chẩn đoán và coi nhầm là lỗi
phase: 6
depends: ["063"]
---
## Bối cảnh (người dùng 2026-12-06)
Phiên Claude Code (server "HP", phiên workflow `spamkt-cook2-s8`) hiện thẻ đỏ "Tiến trình CLI đã đóng trước khi hoàn thành." trong khi tin nhắn cuối đã có đủ nội dung (kết thúc bằng `COOK_RESULT: stopped`) và chỉ báo "Đã thực hiện 3 thao tác · 1 lỗi". Người dùng nói đây là lỗi **lặp lại**.

Nguồn thông báo: `bridge/rc_bridge.py` `_read()` (~3919): khi stdout của CLI đóng (EOF) mà `status == "busy"` và chưa có frame `result` ⇒ `fail("<backend>_exited", ...)`. Bridge hiện **không ghi exit code / tín hiệu**, nên không biết CLI chết vì gì (OOM, SIGKILL, tự thoát sớm, crash…). Log trên Mac này không có `claude_exited` (lỗi xảy ra trên server HP, chưa có log).

## Mục tiêu
1. Biết nguyên nhân thật mỗi lần CLI đóng sớm.
2. Không báo lỗi đỏ khi lượt thực chất đã xong.

## Yêu cầu
1. **Chẩn đoán** (trong `_read` finally, sau khi `process.wait(timeout=…)` ngắn): log một dòng `claude.exited code=<returncode|signal tên> had_result=<bool> last_row_type=<type> stderr_tail=<N byte đã lọc>`. stderr_tail chỉ vài trăm byte cuối, **lọc secret/token/đường dẫn người dùng**, không ghi nội dung prompt. Đưa `exitCode`/`signal` (không có stderr) vào payload `session.error` để app hiện trong chi tiết lỗi.
2. **Không coi nhầm là lỗi**: nếu trước EOF đã có frame assistant cuối với `stop_reason == "end_turn"` (hoặc tương đương của backend) và không còn tool_use chưa có kết quả, mà chỉ thiếu frame `result` ⇒ đóng lượt như hoàn thành bình thường (`turn_done`), log `claude.exited_after_final` ở mức info, không phát `session.error`.
3. **Lỗi thật** (chết giữa chừng: tín hiệu SIGKILL/SIGTERM/SEGV, exit code ≠ 0, còn tool dang dở): giữ lỗi nhưng thông điệp cụ thể hơn ("Claude bị tắt (SIGKILL — có thể hết bộ nhớ)", "Claude thoát với mã 1"), và đảm bảo phiên không kẹt `busy`, gửi tin tiếp được (phối hợp `claude_resume_incomplete` ở 063, không replay tool).
4. **Đã ghi nhận trước đó**: kiểm tra xem có phải bridge tự giết CLI không (auto-archive 057, dọn tiến trình, `Bridge.close()`, timeout nhàn rỗi, giới hạn tải) — nếu có đường nào giết runtime đang `busy`, sửa để không giết hoặc phát thông điệp đúng.
5. **App**: thẻ lỗi hiển thị thông điệp mới + nút "Gửi lại"/"Tiếp tục"; server cũ giữ hành vi cũ.

## Phạm vi file
`bridge/rc_bridge.py` (`_read`, `fail`, `consume`), `bridge/tests/**`, `app/lib/features/chat/**`, test tương ứng.

## Kiểm thử
- Python (giả process): EOF sau frame assistant `end_turn` không có `result` ⇒ không lỗi, lượt xong; EOF giữa chừng với exit code 1 / SIGKILL ⇒ lỗi với thông điệp đúng, phiên không kẹt busy; log không chứa prompt/secret; stderr_tail bị lọc.
- Dart: thẻ lỗi hiện thông điệp mới; server cũ không lỗi.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. Không còn thẻ đỏ khi câu trả lời cuối đã hoàn chỉnh. 3. Mỗi lần CLI chết sớm có một dòng log nêu rõ mã thoát/tín hiệu. 4. Không log nội dung nhạy cảm.

## Ngoài phạm vi
- Đổi cơ chế khởi chạy/giám sát tiến trình CLI.
