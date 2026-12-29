---
id: "071"
title: Chat được với phiên đang mở ở terminal (tiếp quản khi nghỉ, chặn khi bận)
phase: 6
depends: ["048", "056"]
---
## Bối cảnh (người dùng 2026-12-07)
"Phiên đang chạy ở terminal chỉ được xem, không chat được thì hạn chế ý nghĩa của app." Đã chọn phương án 1: **tiếp quản** khi terminal đang nghỉ, chỉ chặn khi đang bận.

Hiện trạng đã kiểm chứng trong code: bridge (`rc_bridge.py` ~3640) và app (`BridgeSessionClient.confirmActiveSend`, `canReply`) **đã cho gửi** vào phiên live ở terminal sau hộp thoại xác nhận (`confirmActive`). Cái sai là **banner chat** `chat_screen.dart` ~864 ghi "Phiên đang chạy ở terminal — chỉ xem" nên người dùng tưởng không chat được, và bridge không phân biệt terminal đang bận với đang nghỉ (chỉ có `status: active`, mtime < 2 phút).

## Yêu cầu
1. **Banner & nhãn (app)**: đổi banner thành thông tin đúng — terminal nghỉ: "Phiên đang mở ở terminal. Gửi tin sẽ tiếp quản phiên; terminal cũ có thể lệch trạng thái." Terminal bận: "Terminal đang xử lý — chờ xong mới gửi được." Giữ nguyên banner workflow (`headless`, chỉ xem). Ô nhập không bị khoá khi terminal nghỉ.
2. **Bridge**: dùng tín hiệu nghỉ/bận đã có từ 048/056 (`state: idle|running|waiting`, transcript đang ghi, tiến trình đang chạy). Phiên live ở terminal mà **bận** (`running`/`waiting`/transcript đổi trong ~10 giây gần nhất) → 409 `terminal_busy` kể cả có `confirmActive:true`. Nghỉ → vẫn cần `confirmActive:true` như hiện nay (không đổi hợp đồng). Kiểm lại ngay trước khi nhận prompt (chống đua).
3. **Hộp thoại xác nhận (app)**: nội dung "Tiếp quản phiên đang mở ở terminal?" + giải thích rủi ro lệch trạng thái; không hiện nếu terminal bận (hiện thông báo chờ thay vì gửi). Xử lý lỗi `terminal_busy` bằng thông báo tiếng Việt, không mất tin đã gõ (giữ trong ô nhập/outbox hiện có).
4. **Sau tiếp quản**: tin gửi qua `--resume` do bridge sở hữu; phiên đổi sang `origin: app`, ngừng hiện banner terminal ngay khi tiến trình terminal không còn nhận diện được. Không dừng/can thiệp tiến trình terminal (giữ nguyên DESIGN: bridge không kill tiến trình ngoài).
5. **Antigravity/OpenCode**: chỉ áp dụng cho Claude nếu `liveOnTerminal` của backend khác không có tín hiệu nghỉ/bận đáng tin; ghi rõ trong báo cáo và không thay đổi hành vi hiện có của chúng.
6. Cập nhật `docs/multi-cli/DESIGN.md` (dòng ~408 và ~764: bỏ "chỉ xem" cho terminal, mô tả tiếp quản/`terminal_busy`).

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/features/chat/**`, `app/lib/core/bridge/**`, `app/lib/features/lanes/bridge_connection_provider.dart`, test Dart tương ứng, `docs/multi-cli/DESIGN.md`.

## Kiểm thử
- Python: terminal nghỉ + thiếu `confirmActive` → 409 `session_active`; có → nhận prompt; terminal bận + `confirmActive` → 409 `terminal_busy`, không spawn tiến trình; bận xuất hiện sau snapshot → vẫn chặn; phiên `headless` không đổi; không kill tiến trình ngoài.
- Dart: banner đúng theo nghỉ/bận; xác nhận → gửi; từ chối → không gửi; `terminal_busy` giữ nguyên bản nháp; banner workflow không đổi.
- Thật (Mac này): mở `claude` ở terminal, để nghỉ, gửi từ app → nhận và trả lời; gửi khi terminal đang trả lời → bị chặn. Ghi lại kết quả.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. Chat vào phiên terminal đang nghỉ sau xác nhận, được trả lời. 3. Terminal bận thì không gửi được và không mất bản nháp. 4. Banner không còn ghi "chỉ xem" cho terminal.

## Ngoài phạm vi
- pty/tmux wrapper dùng chung tiến trình (phương án 2); đồng bộ ngược trạng thái sang terminal cũ.
