---
id: "039"
title: Đã đăng xuất/đăng nhập lại Claude trên server nhưng app vẫn báo không kết nối được CLI
phase: 6
depends: ["034", "035", "041"]
---
## Bối cảnh (người dùng 2026-12-06)
"không đăng nhập được claude cli khi dùng app, báo là không kết nối được cli mặc dù tôi vừa đăng xuất và đăng nhập lại claude ngay trước đó."

**Cần làm rõ**: người dùng cũng nói (2026-12-06) rằng lúc gặp lỗi chat app "không kết nối được server". Có thể "không kết nối được CLI" thực ra là SSH/bridge không tới được chứ không phải chưa đăng nhập — bước 1 phải phân biệt (SSH tới được? bridge `/health` trả lời? `claude` chạy được? đăng nhập?). Nếu là lỗi kết nối, sửa ở tầng kết nối/thông báo và liên hệ 040.

Giả thuyết đã xác định từ code (chưa tái hiện trên máy thật — bước 1 phải xác nhận):
- **A. Hai nơi lưu đăng nhập (xem 035)**: đăng nhập lại trong Terminal trên Mac ghi vào Keychain; bridge chạy qua SSH nên `claude auth status`/prompt dùng `~/.claude/.credentials.json` (tài khoản cũ/hết hạn) → app vẫn thấy chưa đăng nhập dù Terminal đã đăng nhập. 035 (hiện tài khoản, "Đổi tài khoản" qua PTY) chưa được làm; task này không được tạo logic trùng với 035 mà phải dùng lại khi có.
- **B. Bridge sống lâu giữ trạng thái cũ** (`bridge/rc_bridge.py`): `info()` cache 30 giây và chỉ so `signature` của `~/.config/remote-cli/credentials/claude.json` (không phải credential của chính Claude); `ClaudeProcess` đang chạy được tái dùng (`auth_signature` cũng chỉ so file bridge) nên process cũ giữ token cũ sau khi đăng nhập lại; `fail("auth_required")` đặt `reusable=False` nhưng runtime nhàn rỗi trước đó thì không.
- **C. Kiểm tra lỗi bị nuốt thành "không kết nối"**: `credentials.status()` timeout 20s/JSON lỗi → `loggedIn` vắng → app hiểu là không kết nối thay vì `unknown` (034). Cần phân biệt: bridge không tới được / CLI không chạy / chưa đăng nhập / không xác định.

## Yêu cầu
1. **Chẩn đoán trước, ghi vào báo cáo** (không dùng tài khoản thật của người dùng để test destructive): trên Mac này đối chiếu `claude auth status --json` trong shell đăng nhập thường với cùng lệnh qua môi trường SSH không tương tác (`ssh localhost` nếu bật được, hoặc `env -i HOME=$HOME PATH=... claude auth status --json`), và với HOME tạm trống. Nêu giả thuyết nào đúng, không đoán.
2. **Thông báo lỗi đúng nguyên nhân** trên màn kết nối/Cài đặt server: tách bốn trạng thái ở mục C bằng mã lỗi/trạng thái bridge rõ ràng (không lộ output auth/URL/token trong log), kèm hướng dẫn tiếng Việt ngắn cho từng trạng thái; luôn có nút "Kiểm tra lại" (bỏ qua cache 30s).
3. **Bridge nhận biết đổi đăng nhập**: khi đăng nhập thay đổi (nút "Kiểm tra lại", `--auth-action status`, hoặc lượt chạy trả `auth_required`), bridge xoá `info_cache`, dừng các `ClaudeProcess` nhàn rỗi của backend đó để lần gửi sau khởi động process mới với đăng nhập hiện tại. Không ngắt process đang `busy`.
4. **Kết nối lại sau đăng nhập lại**: sau khi `status` báo `loggedIn`, mọi session Claude hiện có gửi tin được mà không phải tạo lại session; tin đã bị `auth_required` giữ ở "Gửi lại" (outbox 026).
5. Nếu giả thuyết A đúng: hiển thị đúng lời giải thích macOS của 035 mục 4 tại lỗi này và dẫn tới "Đổi tài khoản" (035) — chỉ làm phần nối, không làm lại 035.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/core/agents/cli_login.dart`, `app/lib/core/agents/cli_auth_controller.dart`, `app/lib/core/bridge/**`, `app/lib/features/servers/cli_login_steps.dart`, `app/lib/features/servers/server_cli_settings.dart`, `docs/multi-cli/DESIGN.md`, test tương ứng. Không đụng `features/chat/**` ngoài chỗ hiển thị lỗi `auth_required` đã có.

## Kiểm thử
- Python: đổi file credential giả / gọi status lần hai → cache bị bỏ, process nhàn rỗi bị dừng và process mới dùng env mới; process `busy` không bị dừng; timeout/JSON lỗi → `unknown`, không phải "chưa đăng nhập".
- Dart: bốn trạng thái hiện bốn thông báo khác nhau; "Kiểm tra lại" gọi lại không qua cache; sau `loggedIn` có thể gửi tin vào session cũ (fake bridge).
- Thật (HOME tạm, không đụng tài khoản người dùng): HOME trống → loggedOut; `ANTHROPIC_API_KEY=dummy` → loggedIn; ghi kết quả đối chiếu bước 1.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo nêu nguyên nhân thật (A/B/C hoặc khác) kèm bằng chứng.

## Ngoài phạm vi
- Đọc/ghi Keychain trực tiếp hoặc lưu token Claude trong app.
