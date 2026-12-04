---
id: "010"
title: Onboarding model — dùng model miễn phí ngay, đăng nhập OAuth, API key, trợ lý AI cấu hình provider custom
phase: 1
depends: ["008"]
---
## Mục tiêu
Người dùng mới SSH vào server là **dùng được ngay** với model miễn phí của OpenCode Zen, rồi được dẫn qua một màn hình "Thiết lập model" để chọn một trong ba cách: **đăng nhập tài khoản (OAuth)**, **nhập API key** cho provider có sẵn, hoặc **provider custom** được **trợ lý AI (chạy bằng model miễn phí)** tạo cấu hình từ bất kỳ thông tin nào họ dán vào. (Quyết định sản phẩm của người dùng, 2026-12-04.)

## Phạm vi
- `app/` (toàn bộ). Không thêm dependency mới trừ `webview_flutter` (chỉ nếu cần cho OAuth kiểu browser — xem mục 3.3; ghi rõ lý do).
- Dùng lại cơ chế đẩy hồ sơ provider của task 008 (SFTP + sao lưu + merge + dispose + kiểm tra). Không viết lại.

## Tham chiếu API (opencode 1.19.6 — xác minh bằng `GET /doc`)
- `GET /provider` → `{all: Provider[], default, connected: string[]}`; `Provider.models[id].cost.{input,output}` = 0 ⇒ model miễn phí. Provider `opencode` (Zen) có model miễn phí dùng không cần key (đã kiểm: `deepseek-v4.1-flash-free`, `big-pickle`, `mimo-v2.6-flash-free`…).
- `GET /provider/auth` → map `providerID → ProviderAuthMethod[]` (`type: oauth|api`, `label`, `prompts?[]` — prompt `select|text` có `when` điều kiện). **Index trong mảng = `method`** dùng cho authorize/callback.
- `POST /provider/{id}/oauth/authorize` body `{method, inputs?}` → `{url, method: "auto"|"code", instructions}`.
- `POST /provider/{id}/oauth/callback` body `{method, code?}` → `true` khi xong (kiểu `auto`: gọi không kèm code, server chờ đến khi người dùng hoàn tất — đặt timeout dài 10 phút, có nút Huỷ).
- `PUT /auth/{id}` body `{type: "api", key}`; `DELETE /auth/{id}`.
- `GET/PATCH /config` (đặt `model` mặc định) — hoặc dùng cơ chế merge file của task 008, chọn một cách và giữ nhất quán.

## Yêu cầu chi tiết

### 1. Khi nào hiện "Thiết lập model"
- Sau khi kết nối ready: nếu `connected` **không có provider nào ngoài `opencode`** (chỉ có Zen miễn phí) → hiện thẻ nổi bật trên màn hình lane: "Đang dùng model miễn phí · Thiết lập model riêng ›". Luôn vào được từ menu server ("Model & provider").
- Nếu model mặc định của server không dùng được (provider chưa kết nối) → đề xuất đặt model miễn phí làm mặc định.

### 2. Màn hình "Model & provider"
- Phần đầu: model mặc định hiện tại + nút đổi (danh sách model của các provider đã kết nối, nhóm theo provider, gắn nhãn "Miễn phí" cho model cost 0).
- Danh sách provider đã kết nối (tên, số model, nút "Đăng xuất" → `DELETE /auth/{id}` cho provider dạng auth; provider custom → gỡ bằng cơ chế 008).
- Ba thẻ hành động: **Đăng nhập tài khoản** · **Nhập API key** · **Provider custom (trợ lý AI)**.

### 3. Đăng nhập tài khoản (OAuth)
1. Danh sách provider có ít nhất một method `oauth` (từ `/provider/auth`), đưa ChatGPT (openai) và GitHub Copilot lên đầu. Chọn provider → chọn method (hiện `label`); **ưu tiên/đánh dấu "Khuyên dùng" cho method có chữ "headless"** hoặc dạng mã thiết bị.
2. Render `prompts` (select/text, tôn trọng `when`) → `inputs`.
3. `authorize` →
   - `instructions` hiển thị rõ (thường chứa **mã thiết bị** — tách mã ra hiển thị to + nút Copy nếu nhận diện được).
   - Nút **Mở trang đăng nhập** mở `url` bằng trình duyệt hệ thống (`url_launcher` nếu đã có; nếu chưa có, dùng `webview_flutter` trong app).
   - `method == "code"` → ô dán mã → `callback {method, code}`.
   - `method == "auto"` → gọi `callback {method}` ngay và chờ (spinner "Đang chờ bạn đăng nhập…", huỷ được).
   - **OAuth kiểu browser chuyển hướng về `localhost`** (vd. ChatGPT browser): mở bằng WebView trong app, chặn điều hướng tới `http://localhost:<port>/…` hoặc `127.0.0.1`, và **chuyển tiếp request đó qua SSH tunnel tới đúng cổng trên server** (mở forward tạm tới `<port>`), hiển thị trang kết quả. Nếu không làm được ổn định, ẩn method browser khi có method headless và ghi rõ trong báo cáo.
4. Xong → làm mới `/provider`, hiện model mới, đề nghị đặt model mặc định.

### 4. Nhập API key (provider có sẵn)
- Ô tìm kiếm trên catalog `/provider` (327 provider), ưu tiên phổ biến: OpenAI, Anthropic, Google, OpenRouter, DeepSeek, xAI, OpenCode Zen.
- Chọn → ô nhập key (ẩn, dán) → `PUT /auth/{id}` → kiểm tra bằng một prompt ngắn với model rẻ nhất của provider đó (session tạm, xoá sau) → báo kết quả → đề nghị đặt mặc định.

### 5. Provider custom — trợ lý AI (model miễn phí)
- Màn hình chat riêng (không phải lane thường): người dùng dán bất kỳ thông tin nào (config Codex `config.toml`, config Claude Code, lệnh curl, đoạn tài liệu, baseURL…).
- **Che secret trước khi gửi cho model** — bắt buộc, có unit test: phát hiện và thay bằng placeholder (`<SECRET_1>`…) các mẫu: `sk-[A-Za-z0-9_-]{16,}`, `Bearer\s+\S+`, giá trị của khoá có tên chứa `key|token|secret|password|bearer|authorization` trong TOML/JSON/YAML/env/header, chuỗi base64/hex dài ≥ 32 ký tự liền. Giữ map placeholder → giá trị thật **chỉ trong bộ nhớ app**; hiển thị cho người dùng biết những gì đã bị che.
- Gửi tới model miễn phí qua session tạm trên server (title `setup-assistant-<ts>`, **xoá session khi xong/rời màn hình**), với system prompt mô tả: định dạng `provider` của opencode.json (npm `@ai-sdk/openai` cho Responses API, `@ai-sdk/openai-compatible` cho `/chat/completions`, `@ai-sdk/anthropic` cho `/messages`; `options.baseURL`, `options.headers`, `models`), yêu cầu trả về **một khối JSON duy nhất** theo schema `{providerKey, name, npm, baseURL, headers, models[], defaultModel, apiKeyPlaceholder}` + giải thích ngắn tiếng Việt; không bao giờ đoán hay bịa API key.
- App parse JSON → điền vào form Hồ sơ provider (task 008) để người dùng xem/sửa → key: dùng giá trị thật từ map placeholder nếu có, nếu không thì yêu cầu nhập ở ô bảo mật.
- Nút **Kiểm tra** (dùng cơ chế 008 lấy `/models` qua server) → **Áp dụng** (đẩy hồ sơ qua 008) → gửi thử một prompt → đề nghị đặt mặc định. Lỗi (401/403/404…) → đưa lỗi (đã che secret) lại cho trợ lý để nó đề xuất sửa (vd. thiếu header `User-Agent` như trường hợp xingchi).
- Model miễn phí mặc định: model đầu tiên còn dùng được trong danh sách ưu tiên `deepseek-v4.1-flash-free`, `big-pickle`, `mimo-v2.6-flash-free`, rồi bất kỳ model Zen cost 0 nào; cho đổi.

### 6. Test
- Unit: che secret (nhiều định dạng, không che nhầm URL/tên model), parse JSON trả về của trợ lý (có/không code fence, JSON lỗi), render prompts có `when`, chọn method ưu tiên headless, nhận diện mã thiết bị trong `instructions`, lọc model miễn phí.
- Widget: thẻ "Đang dùng model miễn phí", luồng OAuth code/auto (fake client), form API key, màn hình trợ lý hiển thị phần đã che.
- **Smoke thật** `tool/onboarding_smoke.dart`:
  1. Liệt kê model miễn phí; gửi prompt "Chỉ trả lời: ok" qua model miễn phí đầu tiên → in câu trả lời.
  2. Chạy trợ lý với input mẫu là **config Codex giả** (baseURL `https://api.example-relay.test/v1`, `wire_api = "responses"`, `http_headers`, `experimental_bearer_token = "sk-fake-1234567890abcdefghij"`) → in nội dung **đã che** (không được chứa `sk-fake`) và JSON trợ lý trả về (phải có `npm = @ai-sdk/openai`, baseURL đúng). **Không áp dụng** lên server. Xoá session tạm.
  3. `GET /provider/auth` → in số provider có OAuth, có xác nhận `openai` có method headless.
  - Không đăng nhập OAuth thật, không ghi `auth.json`, không đổi model mặc định.

## Môi trường test
Như các task trước (`RC_SSH_*`, key test, opencode 4096 — không dừng). Model mặc định `xingchi/gpt-6.1-sol` và cấu hình hiện tại phải giữ nguyên sau task.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `onboarding_smoke.dart` OK, output chứng minh secret đã bị che trước khi gửi cho model.
3. `flutter build ios --simulator --debug` thành công.
4. Báo cáo kèm bước test tay: đăng nhập GitHub Copilot / ChatGPT headless trên iPhone thật.

## Ngoài phạm vi
- OpenCode Console / tài khoản tổ chức (`opencode auth login <url>`).
- Thông báo (006).
