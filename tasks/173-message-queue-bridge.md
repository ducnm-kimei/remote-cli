---
id: "173"
title: Bridge — hàng đợi tin nhắn chung cho claude / codex / antigravity (không cần gắn điều khiển)
phase: 6
depends: []
---

## Mục tiêu
Mọi tin gửi từ app vào phiên đang hoạt động của claude, codex, antigravity đều đi qua một hàng đợi ở bridge: tin chờ tới khi giao được, không bao giờ trả lỗi chỉ vì phiên đang bận, không cần người dùng "gắn điều khiển". (opencode xử lý ở app, task 174.) Task 174 làm giao diện và phụ thuộc task này.

## Kết quả khảo sát (2026-12-14, đã chạy thật trên máy này)
| CLI | Hiện trạng gửi khi bận | Phát hiện |
|---|---|---|
| claude (terminal rcc) | `TerminalQueue` bơm vào pty, chỉ khi file phiên báo idle và không có chữ gõ dở; `mode: now` = interrupt rồi gõ | Đã chạy tốt. `check_external_prompt` trả `terminal_busy`/`session_active` cho đường prompt thẳng |
| claude nền (`liveKind=bg`) | Phải bấm "Gắn điều khiển" (spawn `rcc claude attach` trong pty riêng) rồi mới có socket để bơm | Cần bridge tự gắn lúc giao tin. **Chưa thử trên phiên claude thật** (ảnh hưởng phiên đang chạy) |
| claude headless do bridge chạy | `session_busy` khi runtime busy | Hàng đợi chỉ cần chờ runtime idle rồi gọi `_prompt` |
| codex | `session_busy` (runtime busy) / `terminal_busy` (terminal giữ). **Thử thật (app-server 0.177.3):** `turn/start` khi đang bận trả về *cùng turnId*, không có turn mới → tin thứ hai không đảm bảo được xử lý riêng; `turn/steer {expectedTurnId}` được nhận (chèn vào lượt đang chạy) | Không dựa vào `turn/start` khi bận. Hàng đợi bridge giữ tin tới khi idle rồi `turn/start`. "Gửi ngay" = `turn/steer` (không cần interrupt), nếu lỗi → interrupt + start |
| antigravity (agy) | ACP `session/prompt` khi bận → `session_busy`; terminal agy **không có tín hiệu idle** nên không bao giờ được gõ (`injectable: null`) | Phiên do bridge chạy (ACP): queue chờ idle rồi prompt. Phiên mở ở terminal agy: không giao được → mục `failed` lý do rõ "agy terminal chưa hỗ trợ", không giả vờ |
| opencode | **Thử thật (serve 1.19.6):** `prompt_async` khi bận trả 204, server tự xếp hàng và chạy tin 2 ngay sau tin 1 (đúng thứ tự). Không có API huỷ tin đã xếp | Không đưa qua bridge; app giữ hàng đợi (task 174) rồi mới gọi `prompt_async` khi rảnh |

## Yêu cầu chi tiết
1. Tổng quát hoá `TerminalQueue` (`bridge/rc_bridge.py` ~7429) thành hàng đợi theo backend: cùng bảng/endpoint `GET/POST /sessions/{id}/queue`, `DELETE .../{itemId}`, `mode idle|now`, state `queued|sending|delivered|unknown|failed`. **Không đổi nghĩa field cũ**; thêm field `deliverer` (`terminal|runtime|…`) và capability `messageQueue: true` cho claude, codex, antigravity. Giữ `terminalQueue` cho app cũ.
2. Deliverer theo backend: `terminal` (claude có socket, hiện có); `bg-attach` (claude nền: tự gắn bằng đường `spawn_background_attach`/`attach_control` hiện có, có timeout, không spawn lặp, dọn khi phiên đóng; gắn thất bại → `failed` có lý do); `runtime` (claude headless, codex, agy-ACP: chờ runtime idle rồi gọi `_prompt`/`prompt`); `none` (agy terminal) → `failed` ngay với lý do rõ.
3. Codex `now`: thử `turn/steer` với `expectedTurnId` đúng turn đang chạy; lỗi hoặc không có turn → interrupt rồi `turn/start`. Không gửi `turn/start` khi runtime còn busy.
4. FIFO, mỗi phiên một mục tại một thời điểm; `unknown`/`failed` không tự gửi lại; gửi lại cùng `id` idempotent; restart bridge: `sending` → `unknown` (đã có), không giao trùng.
5. Phiên bị đóng/xoá/lưu trữ: mục còn lại chuyển `failed`/dọn, không treo. Giới hạn `LIMIT` hiện có giữ nguyên.
6. Tin có ảnh: hàng đợi nhận ảnh cho deliverer `runtime` (backend có `imageInput`); deliverer `terminal` giữ hành vi hiện tại, từ chối rõ ràng nếu chưa bơm được ảnh. Không im lặng bỏ ảnh.
7. Không log nội dung tin. Tiến trình phụ: xử lý EOF, timeout cứng, kill theo PID, kiểm tra tiến trình còn sót (memory `feedback_helper_process_hygiene`).
8. Cập nhật `docs/multi-cli/DESIGN.md` (mục điều khiển terminal/hàng đợi) và `TERMINAL_CONTROL.md` nếu liên quan.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/rcc` nếu cần, `bridge/tests/`, `docs/multi-cli/`. Không sửa `app/`, `scripts/`, `VERSION`, bootstrap, dependency.

## Tiêu chí nghiệm thu
Test bridge (fake daemon/ACP/app-server cô lập, không nối daemon thật của máy, không full suite khi tải máy ≥ 10):
1. Mỗi deliverer: tin vào khi bận → `queued`, giao đúng thứ tự khi rảnh; Huỷ `queued` thì không bao giờ giao; `now` đúng ngữ nghĩa từng backend (claude interrupt+gõ; codex steer, fallback interrupt+start; agy-ACP interrupt+prompt).
2. claude nền chưa có socket: tự gắn rồi giao; gắn lỗi/timeout → `failed`, không spawn lặp, không tiến trình sót.
3. agy terminal → `failed` lý do rõ, không gõ vào terminal.
4. `unknown`/`failed` không tự gửi lại; idempotent theo `id`; restart bridge không giao trùng; phiên đóng không treo mục.
5. Gửi thường không còn trả `session_busy`/`terminal_busy` qua đường queue; endpoint cũ vẫn chạy với app cũ.
6. Kiểm tra tiến trình sót sau test; báo rõ phần chưa thử trên máy thật.

## Ngoài phạm vi
App/giao diện (174), opencode, sửa thứ tự/nội dung tin đã xếp, deploy/restart bridge thật.
