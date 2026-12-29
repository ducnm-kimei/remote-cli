---
id: "204"
title: "Tài khoản Claude: chủ động đóng session đang chặn và xoá alias"
phase: 6
depends: []
model: glm
---
## Vấn đề
Người dùng báo (iPhone): tài khoản Claude cần đăng nhập / mất kết nối nhưng app báo "Tài khoản đang có session chạy", nên "Đăng nhập lại", "Đăng xuất", "Ẩn khỏi app" và nút "Đăng nhập" đều bị khoá. Bridge trả `409 account_busy` (`Bridge.account_busy`, có thể do trạng thái cũ: job `blocked`/`needs`, permission đang chờ). Ngoài ra không có cách xoá tài khoản tạo từ shell alias.

## Quyết định của người dùng
Được chủ động đóng kể cả khi có session, và xoá được alias. Luôn phải xác nhận; không tự đóng.

## Phạm vi
`bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/features/servers/**`, `app/lib/core/bridge/**`, `app/test/**` tương ứng. Task 203 đang sửa `rc_bridge_client.dart` (phần SSE): chỉ thêm/sửa các hàm account.

## Yêu cầu bridge
1. Mỗi dòng account (list/metadata) thêm `forceClose: true` để app biết bridge hỗ trợ.
2. `POST /accounts/{id}/close-sessions`: đóng mọi session đang làm account đó "busy" (runtime của bridge, `process_live`, permission đang chờ, job trong `signal_snapshots`) bằng `force_archive(sid, cascade=False, allow_missing=True)` sẵn có. Không đụng session của account khác, không xoá transcript. Một session đóng lỗi không chặn các session còn lại. Trả `{closed: <số>, warnings: [...], errors: [...]}`. Không gọi `force_archive` khi đang giữ `self.lock`/`signals_lock` (tránh deadlock).
3. `POST /accounts/{id}/logout` và `DELETE /accounts/{id}` nhận `force` (`?force=1`): đóng như mục 2 rồi thực hiện thao tác, **kể cả khi bằng chứng busy cũ vẫn còn**. Không `force` thì giữ nguyên hành vi `account_busy`. Đang đăng xuất (`logging_out`) thì vẫn 409.
4. `DELETE /accounts/{id}?mode=remove`: xoá tài khoản khỏi app và xoá alias.
   - Không cho tài khoản mặc định (`~/.claude`) → 409. Vẫn giữ quy tắc còn ít nhất một tài khoản hiển thị.
   - Xoá dòng định nghĩa alias trỏ đúng `configDir` đó (nhận diện bằng `claude_aliases`, đã gồm mọi tên alias trỏ tới thư mục này) trong `~/.zshrc`, `~/.zprofile`, `~/.zsh_aliases`, `~/.bashrc`, `~/.bash_profile`, `~/.bash_aliases`, `~/.profile`. Chỉ xoá dòng đơn độc lập, đúng là một lệnh `alias` (không xoá dòng ghép `;`/`&&`, dòng nối `\`, comment hay dòng khác).
   - An toàn file: sao lưu trước khi ghi (`<file>.rc-bak-<timestamp>`, mode 0600), ghi nguyên tử, giữ mode, rc là symlink thì ghi vào file đích (chỉ khi file đích thuộc user hiện tại), giữ nguyên byte các dòng khác (kể cả không phải UTF-8).
   - **Không xoá thư mục cấu hình, credential hay lịch sử session.**
   - Ghi vào registry (`removed`) để tài khoản không tự hiện lại do quét `~/.claude*`, kể cả trong "Tài khoản đã ẩn". Registry cũ không có khoá này vẫn đọc được. Nếu sau đó người dùng tạo lại alias trỏ tới thư mục đó (và lần xoá trước đã xoá hết alias) thì tài khoản hiện lại.
   - Trả `{removedAliases: [tên], filesChanged: [tên file], aliasRemaining: bool}`; `aliasRemaining=true` khi alias còn được định nghĩa ở nơi không sửa được (file được source khác…).
   - Cập nhật `accounts`, `file_accounts`, `claude_signals`, `selected_account`, `completion_watch` nhất quán, không cần khởi động lại.

## Yêu cầu app
1. Khi `account.busy` và `forceClose`: menu "Đăng nhập lại / Đổi tài khoản", "Đăng xuất", "Ẩn khỏi app", "Xoá tài khoản & alias" và nút "Đăng nhập" **vẫn bấm được**; dòng phụ ghi "Sẽ đóng session đang chạy". Bridge cũ (không `forceClose`): giữ hành vi hiện tại, không hiện mục xoá.
2. Bấm khi busy → hộp xác nhận nói rõ: các session đang chạy của tài khoản bị dừng và lưu trữ, việc dở dang bị cắt, lịch sử vẫn giữ. Đăng xuất/ẩn/xoá gọi với `force`; đăng nhập gọi `close-sessions` rồi mới mở luồng đăng nhập (kể cả khi còn warning). Huỷ thì không gọi gì.
3. Mục "Xoá tài khoản & alias" (mọi tài khoản không mặc định, khi `forceClose`): xác nhận ghi rõ xoá alias trong file cấu hình shell trên server (có sao lưu), thư mục dữ liệu và lịch sử giữ nguyên. Sau khi xoá, hiện tên alias đã xoá; nếu `aliasRemaining` thì báo cần tự xoá trên server; nhắc terminal đang mở vẫn còn alias đến khi mở lại.
4. Hiện lỗi/warning khi có session không đóng được.

## Nghiệm thu
1. Test bridge (HOME tạm, tiến trình giả, không đụng file/tiến trình thật): busy do runtime, do job `blocked`, do permission chờ → không force vẫn 409; force thì thành công; session account khác giữ nguyên. Remove: xoá đúng dòng alias, giữ nguyên dòng khác, có backup, rc symlink, dòng ghép không bị xoá (`aliasRemaining`), account mặc định bị từ chối, khởi động lại bridge không hiện lại, thư mục config còn nguyên.
2. Test app: nút bật khi busy + `forceClose`; huỷ không gọi API; xác nhận gọi đúng thứ tự; bridge cũ giữ hành vi cũ; cập nhật test hiện có ở `claude_account_management_test.dart`.
3. `flutter analyze` sạch; test liên quan pass. Lỗi đỏ sẵn có: chỉ ghi rõ, không sửa. Chỉ format file bạn sửa.

## Ngoài phạm vi
Antigravity/Codex account; xoá thư mục cấu hình; sửa cách tính `busy`.
