---
id: "008"
title: Tự cài/cập nhật opencode trên server + hồ sơ provider đẩy lên server
phase: 1
depends: ["005"]
---
## Mục tiêu
Thêm server mới chưa có opencode → app tự cài; server có bản quá cũ → app cập nhật. Người dùng lưu **hồ sơ provider** (vd. xingchi: baseURL, model, header, API key) trong app và **đẩy lên server** một chạm, không phải SSH vào sửa tay. (PLAN.md mục 4.2.)

## Phạm vi
- `app/` (toàn bộ). Không thêm dependency mới (`dartssh2` đã có SFTP).
- Hạn chế sửa `lib/core/opencode/bootstrap.dart`, màn hình kết nối và màn hình mới của riêng task này; **tránh sửa** các file thông báo/cài đặt (task 006 đang chạy song song). Nếu buộc phải sửa `router.dart` thì chỉ thêm route, không sắp xếp lại.

## Yêu cầu chi tiết

### 1. Cài opencode (khi bootstrap trả `opencodeMissing`)
- Màn hình kết nối hiện thẻ "Server chưa cài opencode" + nút **Cài opencode**.
- Cài: kiểm tra có `curl` hoặc `wget` → chạy `curl -fsSL https://opencode.ai/install | bash` (hoặc `wget -qO- … | bash`) qua exec, **stream output** vào khung log thu gọn được trên màn hình (giới hạn 500 dòng). Timeout 5 phút.
- Sau khi cài: tìm lại binary (đã có logic dò; đảm bảo dò cả `~/.opencode/bin/opencode`) → tiếp tục bootstrap bình thường.
- Lỗi (không có curl/wget, không ra internet, script lỗi) → thông điệp tiếng Việt rõ ràng + 20 dòng log cuối.

### 2. Kiểm tra phiên bản
- Hằng số `minSupportedOpencode = '1.19.0'`. So sánh semver với version từ `/global/health`.
- Thấp hơn → thẻ cảnh báo "opencode <v> cũ, cần ≥ 1.19.0" + nút **Cập nhật** → exec `<opencode> upgrade` (stream log) → khởi động lại server (dừng tiến trình `opencode serve` đang nghe 4096 do app khởi động bằng nohup; nếu là LaunchAgent `dev.remotecli.opencode` thì `launchctl kickstart -k gui/$(id -u)/dev.remotecli.opencode`; systemd user `remotecli-opencode` thì `systemctl --user restart`) → bootstrap lại.

### 3. Hồ sơ provider
- Model `ProviderProfile`: `id` (uuid), `name` (hiển thị), `providerKey` (khoá trong `opencode.json`, chỉ `[a-z0-9-]`), `npm` (chọn: `@ai-sdk/openai` — kiểu Responses API, `@ai-sdk/openai-compatible`, `@ai-sdk/anthropic`), `baseURL`, `models` (danh sách id, ≥ 1), `defaultModel` (một trong models, tuỳ chọn), `headers` (map, vd. `User-Agent: opencode/2.4.4`), `setAsDefault` (bool: đặt `model` mặc định của server).
- **API key là secret**: lưu riêng secure store `provider.<id>.secret`, không nằm trong model, không log.
- Màn hình **Hồ sơ provider** (vào từ menu danh sách server): danh sách, thêm/sửa/xoá; form có các trường trên (headers dạng danh sách cặp key/value), nút "Lấy danh sách model" gọi `GET <baseURL>/models` **từ server qua SSH exec `curl`** (không gọi trực tiếp từ điện thoại; kèm header đã cấu hình và Bearer key — truyền key qua stdin/biến môi trường của exec, **không đặt key trên dòng lệnh**).

### 4. Đẩy hồ sơ lên server
- Trên màn hình kết nối (khi ready) và trong menu server: **"Cài provider…"** → chọn hồ sơ → xem trước thay đổi (diff JSON ngắn) → Xác nhận.
- Thực hiện qua **SFTP**:
  1. Đọc `~/.config/opencode/opencode.json` nếu có (JSON; nếu file có comment/không parse được → dừng, báo lỗi, không ghi đè).
  2. Sao lưu thành `opencode.json.bak-<yyyyMMddHHmmss>`.
  3. Ghi key vào `~/.config/opencode/<providerKey>.key` quyền `0600`.
  4. Merge: `provider.<providerKey> = {npm, name, options: {baseURL, apiKey: "{file:~/.config/opencode/<providerKey>.key}", headers}, models: {<id>: {name: <id>}}}`; nếu `setAsDefault` → `model = "<providerKey>/<defaultModel>"`. **Giữ nguyên mọi khoá khác**. Ghi file mới (ghi file tạm rồi rename).
  5. Áp dụng: `POST /global/dispose` (hoặc `/instance/dispose`) qua tunnel; kiểm tra `GET /config/providers` (hoặc `/provider`) có `<providerKey>` với các model → báo "Đã cài provider". Không thấy → khởi động lại server như mục 2 rồi kiểm tra lại.
- Gỡ provider khỏi server: xoá khoá `provider.<providerKey>` (+ file key) với cùng quy trình sao lưu.

### 5. Test
- Unit: semver compare; merge JSON (giữ khoá khác, ghi đè đúng provider, đặt/không đặt model, gỡ provider); validate providerKey/headers; dò `~/.opencode/bin`; tạo lệnh cài (curl/wget).
- Widget: form hồ sơ provider (validate), thẻ cài opencode / cập nhật với log.
- **Smoke thật** `tool/provider_smoke.dart` trên máy này — **phải an toàn với cấu hình thật**:
  1. Ghi lại SHA256 của `~/.config/opencode/opencode.json` hiện tại.
  2. Đẩy hồ sơ giả `providerKey = rcsmoke`, `npm = @ai-sdk/openai-compatible`, `baseURL = http://127.0.0.1:9/v1`, model `smoke-model`, key `smoke-key`, `setAsDefault = false`.
  3. Kiểm tra `/config/providers` có `rcsmoke`.
  4. Gỡ `rcsmoke` → kiểm tra không còn → xoá file key `rcsmoke.key` và các file `.bak-*` do smoke tạo.
  5. So SHA256 với bước 1 — **phải trùng** (nội dung JSON tương đương; nếu formatting khác thì khôi phục từ bản sao lưu đầu tiên và kiểm tra lại). In OK.
  - Tuyệt đối không đổi `model` mặc định, không chạm `xingchi.key`.
- **Smoke cài đặt** `tool/install_smoke.dart`: qua SSH chạy script cài với `HOME` tạm (`/tmp/rc-install-test-<ts>`), kiểm tra `<tmpHOME>/.opencode/bin/opencode --version` chạy được, rồi xoá thư mục tạm. (Nếu script cài không tôn trọng HOME tạm, dừng và ghi vào báo cáo — **không** cài đè bản opencode thật.)

## Môi trường test
Như các task trước (`RC_SSH_*`, key `~/.ssh/remote_cli_test_ed25519`). opencode thật đang chạy bằng LaunchAgent ở 4096 với provider `xingchi` — sau task phải vẫn chạy và `xingchi/gpt-6.1-sol` vẫn là model mặc định. Không đụng vào các session đang có.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `provider_smoke.dart` OK và SHA256 config trùng trước/sau; `install_smoke.dart` OK (ghi output).
3. `flutter build ios --simulator --debug` thành công.
4. Sau khi chạy: `curl -s http://127.0.0.1:4096/global/health` healthy và `opencode run "ok"` vẫn dùng `xingchi/gpt-6.1-sol`.

## Ngoài phạm vi
- Thông báo, chạy nền (task 006). Server Windows.
