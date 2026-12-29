---
id: "075"
title: Quản lý tài khoản Claude trên server — thẻ tài khoản đẹp ở màn kết nối, thêm mới, đăng xuất, ẩn/bỏ tài khoản
phase: 6
depends: ["037"]
---
## Bối cảnh
Hiện danh sách tài khoản Claude ở màn kết nối (`ClaudeAccountsLogin` trong `app/lib/features/servers/cli_login_steps.dart`) chỉ là dòng chữ `label · email · plan` + đường dẫn config + thẻ đăng nhập. Không có thêm/bỏ tài khoản; tài khoản chỉ xuất hiện nếu bridge tự phát hiện được (`discover_claude_accounts`: `~/.claude`, `$CLAUDE_CONFIG_DIR`, thư mục `~/.claude*` có `projects/` hoặc `.credentials.json`, alias trong shell).

**Đã xác minh (2026-12-07, Claude Code 2.1.337):** `claude auth logout` tồn tại (không tham số); `CLAUDE_CONFIG_DIR=… claude auth status --json` trả `loggedIn/authMethod/subscriptionType` theo từng thư mục (acc2 và acc3 hiện trả `loggedIn:false`). 073 và 075 cùng sửa `bridge/rc_bridge.py` ở vùng khác nhau — khi rebase giữ cả hai; hợp nhất chỗ `/info`/`/accounts` cẩn thận.

**Phát hiện đã xác minh trên Mac của người dùng (2026-12-07):** `~/.claude-acc2` và `~/.claude-acc3` **không có** `.credentials.json` hay `projects/` (macOS giữ token trong Keychain); chúng chỉ được thấy nhờ alias `claude2/claude3` trong `~/.zshrc`. Hệ quả: tài khoản mới tạo bằng app trên macOS sẽ **không** được tự phát hiện → cần sổ đăng ký tài khoản riêng do bridge giữ, không dựa vào việc dò thư mục.

## Mục tiêu
1. Giao diện thẻ tài khoản rõ ràng, thay cho chữ thuần.
2. Thêm tài khoản mới trên server từ app.
3. Bỏ tài khoản khỏi app và/hoặc đăng xuất, **không phá dữ liệu mặc định**.

## Phạm vi
`bridge/rc_bridge.py`, `bridge/tests/test_accounts_registry.py` (mới), `app/lib/features/servers/**` (thẻ tài khoản, form thêm, menu), `app/lib/features/lanes/claude_accounts.dart`, `app/lib/core/bridge/**` (client API tài khoản), `app/lib/core/agents/cli_login.dart` (chỉ khi cần tham số cho tài khoản mới), test tương ứng. Không đổi luồng danh sách session của 059/067, không đổi logic handoff của 073/074.

## Yêu cầu

### A. Bridge — sổ đăng ký tài khoản
1. Lưu bền (SQLite hoặc JSON 0600 trong state bridge) `accountRegistry = {added: [{id, label, configDir, createdBy:"app"}], hidden: [id]}`. `discover_claude_accounts` hợp nhất: tài khoản phát hiện tự động + `added` − `hidden`. Tài khoản `added` luôn hiện kể cả chưa có `projects/` hay `.credentials.json`. `id` ổn định như cũ (hash đường dẫn).
2. `POST /accounts {label}` → tạo `~/.claude-<slug>` (slug từ label: chữ thường, số, `-`, ≤ 24 ký tự; trùng thì thêm hậu tố số; từ chối nhãn/đường dẫn có `/`, `..`, ký tự lạ; không bao giờ ghi ngoài `$HOME`), quyền `0700`, ghi sổ đăng ký, trả `{id,label,configDir}`. Idempotent theo nhãn (gọi lại không tạo thư mục thứ hai).
3. `DELETE /accounts/{id}`:
   - `?mode=hide` (mặc định): thêm vào `hidden` (với tài khoản `added` thì bỏ khỏi `added` nhưng **giữ thư mục**). Không đụng thư mục, transcript hay alias trong shell. Từ chối nếu là tài khoản hiển thị cuối cùng, hoặc đang có session chạy (`409 account_busy`).
   - `POST /accounts/{id}/restore` bỏ khỏi `hidden`.
   - **Không có chế độ xoá thư mục trong task này** (xem "Ngoài phạm vi").
4. `POST /accounts/{id}/logout` → chạy `claude auth logout` với `CLAUDE_CONFIG_DIR` của tài khoản (xác minh lệnh tồn tại ở bản CLI trên server; không có thì trả `501 unsupported` kèm hướng dẫn, không tự xoá file token). Từ chối khi đang có session chạy. Không ghi token/đầu ra thô vào log. Sau đó `/info` báo `loggedIn=false`.
5. `/info` và `/accounts` trả thêm cho mỗi tài khoản: `createdBy` (`auto|alias|app`), `hidden`, `sessionCount` (rẻ, từ cache metadata, có thể `null`), và `limit` nếu 073 đã có. Danh sách `?includeHidden=1` cho màn quản lý.
6. Session của tài khoản bị ẩn không hiện trong danh sách chính; khôi phục tài khoản thì hiện lại. Không xoá/ghi vào các session đó.
7. Tài khoản mặc định `~/.claude` được ẩn được (như mọi tài khoản) nhưng không xoá được thư mục; luôn còn ít nhất một tài khoản hiển thị.
8. Mọi endpoint dùng cùng xác thực bridge như hiện có; kiểm tra đầu vào chặt (nhãn, id); không đọc/ghi secret; không chạy alias.

### B. App — thẻ tài khoản (màn kết nối)
9. Mỗi tài khoản là một **thẻ**: avatar chữ cái đầu + màu ổn định theo `id`, tên (`label`), email, **chip plan** (Pro/Max/…), **chấm trạng thái**: đã đăng nhập (xanh) · cần đăng nhập (cam) · không xác định (xám) · hết limit đến HH:mm (đỏ, khi 073 trả `limit.blocked`), nhãn nhỏ "mặc định" / "alias" / "tạo bởi app", số session (nếu có). Đường dẫn config thu gọn trong phần chi tiết (mở ra mới thấy), không hiện mặc định.
10. Thẻ có nút chính theo trạng thái ("Đăng nhập" khi cần đăng nhập) và menu `⋮`: **Đăng nhập lại / Đổi tài khoản** (luồng 029 hiện có qua `forConfigDir`), **Đăng xuất** (xác nhận), **Ẩn khỏi app** (xác nhận, nói rõ: không xoá dữ liệu, không đổi alias trong shell). Nút/mục bị vô hiệu hoá kèm lý do khi tài khoản đang chạy session, hoặc là tài khoản cuối cùng.
11. Nút **"Thêm tài khoản"**: form nhập nhãn (kiểm tra ngay: trống, trùng, ký tự không hợp lệ) → gọi `POST /accounts` → thẻ mới hiện với trạng thái "Cần đăng nhập" và **tự mở luồng đăng nhập** (link/code như 046) → xong thì thẻ cập nhật email/plan. Huỷ giữa chừng: thẻ vẫn còn ở "Cần đăng nhập" và có thể **Ẩn** hoặc đăng nhập lại sau; không để trạng thái treo.
12. Mục "Tài khoản đã ẩn" (thu gọn) cho phép **Khôi phục**. Hiển thị gọn khi server chỉ có một tài khoản (không bắt người dùng thấy bộ lọc/menu thừa; vẫn có "Thêm tài khoản").
13. Trạng thái tải/lỗi rõ ràng (đang kiểm tra đăng nhập → skeleton nhỏ; lỗi bridge → thông báo + Thử lại, không thành danh sách trống im lặng). Trạng thái cập nhật khi vừa đăng nhập/đăng xuất không cần thoát màn.
14. Giao diện theo theme hiện có (light/dark), chạm tối thiểu 44px, nhãn truy cập (Semantics) cho chấm trạng thái và nút; không thêm dependency.
15. Danh sách Chat/Session (task 037) tự cập nhật theo tài khoản thêm/ẩn khi quay lại; chọn tài khoản trong "Session mới" chỉ liệt kê tài khoản hiển thị và đã đăng nhập.

## Ngoài phạm vi (ghi lại để làm sau nếu cần)
- **Xoá hẳn thư mục config + transcript**: phá dữ liệu, khó hoàn tác; để task riêng với xác nhận gõ tên + đếm session.
- Sửa/xoá alias trong `~/.zshrc` của server.
- Tài khoản cho CLI khác (antigravity/opencode).

## Kiểm thử
- Python: sổ đăng ký sống qua restart; tài khoản `added` hiện dù thư mục rỗng (mô phỏng macOS Keychain); hợp nhất với auto/alias không trùng; `hide` giữ nguyên thư mục và file bên trong; từ chối nhãn `../x`, `a/b`, rỗng, quá dài; không tạo ngoài `$HOME`; idempotent; không ẩn tài khoản cuối; `409` khi session chạy; `logout` chạy đúng env `CLAUDE_CONFIG_DIR` (fake claude ghi lại), `501` khi CLI không hỗ trợ và không xoá file nào; không ghi secret/đầu ra thô vào log; session tài khoản ẩn biến mất khỏi danh sách rồi hiện lại sau restore.
- Dart: thẻ hiển thị đúng từng trạng thái (đăng nhập/cần đăng nhập/không xác định/limit), chip plan, nhãn nguồn; đường dẫn chỉ hiện khi mở chi tiết; thêm tài khoản → thẻ mới → mở đăng nhập → cập nhật; huỷ giữa chừng không treo; ẩn/khôi phục; đăng xuất có xác nhận; nút bị vô hiệu đúng lý do; server một tài khoản không hiện bộ lọc thừa; lỗi bridge hiện thông báo thay vì rỗng; widget test light/dark và Semantics.
- Test cũ xanh.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo kèm ảnh/mô tả thẻ ở các trạng thái và kết quả thêm/ẩn/đăng xuất; nếu chưa thử được trên máy thật có 2 tài khoản (Mac của người dùng) thì ghi rõ phần chưa kiểm chứng.
