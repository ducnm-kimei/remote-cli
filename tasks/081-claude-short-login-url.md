---
id: "081"
title: Đăng nhập Claude trong app báo link hỏng — CLI mới in link ngắn mà app coi là bị cắt
phase: 6
depends: ["046", "075"]
---
## Bối cảnh (người dùng 2026-12-07: "bấm vào thì link báo hỏng")
Đã tái hiện với Claude Code 2.1.337: `claude auth login` trong PTY 120 cột in (kèm OSC 8):
```
Opening browser to sign in…
If the browser didn't open, visit:
ESC]8;;<URL>BEL ESC[94m<URL>ESC[39m ESC]8;;BEL
Paste code here if prompted >
```
`<URL>` = `https://claude.ai/oauth/authorize?<45 ký tự [A-Za-z0-9_-]>` — dài 79, **không có** `client_id`/`response_type`/`redirect_uri`, không có `=` hay `&`. `isCompleteLoginUrl` (`app/lib/core/agents/cli_login.dart` ~dòng 45) bắt buộc ba tham số đó nên loại link và báo "Liên kết đăng nhập bị cắt". Binary CLI còn chứa `https://claude.com/cai/oauth/authorize` và `https://platform.claude.com/oauth/authorize`; host `claude.com` hiện không nằm trong danh sách cho phép.

## Phạm vi
`app/lib/core/agents/cli_login.dart` và test tương ứng (kèm fixture output). Chỉ đổi thêm `app/lib/features/servers/cli_login_steps.dart` nếu cần để hiển thị.

## Yêu cầu
1. Chấp nhận dạng link ngắn: host Claude được phép, path đúng `/oauth/authorize` (hoặc `/cai/oauth/authorize` với `claude.com`), query là **một** chuỗi mờ `^[A-Za-z0-9_-]{43,128}$`, không fragment.
2. Thêm đúng host `claude.com` chỉ cho path `/cai/oauth/authorize` (không mở cả domain/subdomain).
3. Vẫn nhận dạng link dài cũ và vẫn từ chối link bị cắt: link dài bị cắt giữa chừng (còn `=`/`&` nhưng thiếu tham số) không được lọt qua nhánh link ngắn; query ngắn hơn 43 ký tự bị từ chối.
4. Không nới danh sách host khác; không log URL đầy đủ.
5. Kiểm tra luồng sau khi mở link: ô dán mã vẫn hiện (`Paste code here if prompted >`) và mã được gửi vào đúng PTY.

## Kiểm thử
- Fixture đúng định dạng output thật ở trên (token giả) → `canOpenUrl` đúng, URL nguyên vẹn, `awaitingCode` đúng.
- Link dài cũ và các test cắt dòng của task 046 vẫn xanh.
- Từ chối: query 20 ký tự, path khác, host lạ, `claude.com` path khác, link dài bị cắt.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo ghi rõ chưa thử đăng nhập thật hết luồng (người dùng sẽ thử trên iPhone).

## Bổ sung 2026-12-07 (thay thế quy định về host/query ở trên)
Người dùng quyết định: đăng nhập Claude thì link CLI in ra được mở luôn, không kiểm tra host/path/tham số; chỉ giữ `https` + giới hạn độ dài. Ưu tiên đích OSC 8. Backend khác giữ nguyên. Chi tiết: `.runs/081/review-1.md`.
