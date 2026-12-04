---
id: "012"
title: Agent tự chẩn đoán & sửa cấu hình provider custom cho tới khi kết nối được (vòng thử–test tự động)
phase: 1
depends: ["010"]
status: paused  # người dùng: tạm hoãn, làm sau buổi test máy thật
---
## Mục tiêu
Người dùng đưa cấu hình provider custom vào (dán config Codex, curl, tài liệu…) mà **chưa dùng được** → agent **tự tìm cách kết nối và tự test**, lặp cho tới khi chạy được rồi đề xuất áp dụng — người dùng không phải tự đoán. (Yêu cầu người dùng 2026-12-04.)

Ví dụ thật: relay `xingchi` chỉ chạy khi thêm `headers: {"User-Agent": "opencode/2.4.4"}`; thiếu thì 403 `client_not_allowed`. Hành vi relay còn **thay đổi theo thời gian** và **thông báo lỗi gây hiểu nhầm** (Claude đo 2026-12-04: cùng key hợp lệ, gọi `/models` với UA `opencode/2.4.4` / `codex_cli_rs/…` / `curl/8.4.0` → 401 "Invalid API key", UA mặc định curl 8.6.0 → 200, trong khi opencode vẫn gọi model bình thường). ⇒ Không đặt cứng luật; phải **thử thật** nhiều biến thể.

## Nguyên tắc an toàn (bắt buộc)
- **Agent không bao giờ thấy secret.** Mọi phép thử chạy **phía app/server** với key thật; agent chỉ nhận **kết quả đã che** (status, vài trăm ký tự body đã qua bộ che secret của task 010, tên header phản hồi liên quan, thời gian). Agent đề xuất cấu hình bằng placeholder `<SECRET_n>`; app thay giá trị thật khi chạy thử.
- Agent **không có tool** chạy lệnh trên server (session tạm quyền `ask` + tự `reject`, như task 010). Agent chỉ trả JSON "hành động" theo schema ở dưới; app thực hiện.
- Chỉ gọi tới `baseURL` (và biến thể đường dẫn của nó) mà người dùng cung cấp — không cho agent tự bịa host khác; host mới phải được người dùng xác nhận.
- Mỗi phiên tự sửa tối đa **8 lượt thử** do agent đề xuất + ma trận thử sẵn; người dùng có thể Dừng bất cứ lúc nào.

## Phạm vi
- `app/` (onboarding / provider). Không thêm dependency.
- Dùng lại: bộ che secret + `TemporaryPromptRunner` (010), cơ chế đẩy/kiểm tra provider (008).

## Yêu cầu chi tiết

### 1. Bộ thử (`ProviderProbe`) — chạy trên server qua SSH, key không rời server
Một phép thử = `{baseURL, apiStyle: responses|chat|anthropic, headers, endpoint: models|prompt, model?}`:
- `models`: `GET <baseURL>/models`.
- `prompt`: gọi 1 lượt tối thiểu theo `apiStyle` (Responses `POST /responses`, Chat `POST /chat/completions`, Anthropic `POST /messages`), `max_tokens`/`max_output_tokens` nhỏ, nội dung "ok".
- Thực thi bằng `curl` trên server (qua SSH exec), key đọc từ file key tạm `chmod 600` trên server hoặc truyền qua stdin — **không** đặt key trên command line (lộ qua `ps`) và không in ra output. Xoá file tạm sau phiên.
- Kết quả: `{status, ok, latencyMs, bodySnippet (đã che, ≤ 600 ký tự), errorCode?(parse code/type/message nếu JSON), modelIds? (nếu models OK)}`.
- **Phép thử cuối cùng bắt buộc**: cài cấu hình thử vào opencode (cơ chế 008, provider id tạm `rc-probe-<ts>`) và gửi prompt "Chỉ trả lời: ok" qua opencode thật (session tạm) — vì curl chạy được chưa chắc opencode chạy được (opencode tự gửi thêm header). Xong thì gỡ provider tạm, so sánh cấu hình trước/sau trùng nhau.

### 2. Ma trận thử sẵn (chạy trước khi hỏi agent, song song tối đa 3)
Từ cấu hình ban đầu, sinh biến thể theo thứ tự ưu tiên, dừng khi có biến thể qua **cả** `models` và `prompt`:
1. Như người dùng đưa.
2. `apiStyle` khác (responses ↔ chat; anthropic nếu baseURL/doc gợi ý).
3. `baseURL` có/không `/v1`.
4. `User-Agent`: không đặt · `opencode/<phiên bản opencode trên server>` · `opencode/2.4.4` · giá trị từ config gốc người dùng dán (vd. Codex gửi gì).
5. Header từ config gốc mà profile hiện thiếu (vd. `http_headers` của Codex).
Giới hạn 24 phép thử; mỗi phép timeout 20s.

### 3. Vòng agent (khi ma trận không ra kết quả, hoặc ra kết quả nhưng opencode thật vẫn lỗi)
- Gửi agent: cấu hình hiện tại (đã che) + nội dung gốc người dùng dán (đã che) + **bảng kết quả các phép thử** (đã che) + danh sách hành động cho phép.
- Agent trả **đúng một** JSON:
  - `{"action":"test","why":"…","config":{baseURL, apiStyle, headers, model?, endpoint}}` → app chạy thử, gửi lại kết quả, lặp.
  - `{"action":"propose","why":"…","config":{…}}` → app chạy **phép thử cuối bắt buộc** (mục 1); qua → sang bước xác nhận; trượt → gửi kết quả lại cho agent.
  - `{"action":"ask_user","question":"…","options":[…]}` → hiện câu hỏi dạng lựa chọn chạm-là-gửi (vd. "Relay này có tài liệu không?", "Key này cho Responses API hay Chat?"); câu trả lời đi vào lượt kế.
  - `{"action":"give_up","why":"…","hints":[…]}` → hiện lý do + gợi ý cho người dùng.
- Prompt hệ thống cho agent nêu rõ các nguyên nhân hay gặp: User-Agent/client bị chặn (403/401 kể cả khi báo "invalid key"), sai kiểu API, thiếu `/v1`, thiếu header tuỳ biến, model id sai, giới hạn vùng/IP; và rằng **thông báo lỗi của relay có thể sai** nên phải dựa vào thử nghiệm đối chứng (đổi đúng một yếu tố mỗi lần).
- Agent chạy bằng: model của người dùng nếu đã có model chạy được; nếu chưa → model miễn phí (Zen) như task 010.

### 4. Giao diện
- Ở màn provider custom (010), khi "Kiểm tra" thất bại → nút **"Để agent tự sửa"** (và tự chạy luôn nếu người dùng đã bật "Tự sửa khi kiểm tra lỗi", mặc định bật).
- Màn tiến trình dạng nhật ký thân thiện: mỗi phép thử một dòng (✓/✗ + mô tả ngắn: "Thử thêm User-Agent opencode/2.4.4 → 200 OK"), lý do agent chọn bước tiếp; nút **Dừng**.
- Thành công → thẻ **diff cấu hình** (cũ → mới, secret hiện `••••`) + giải thích ngắn ("Relay chỉ chấp nhận client OpenCode, đã thêm header User-Agent") + nút **Áp dụng** (cài vào server bằng cơ chế 008 + đặt mặc định nếu người dùng chọn).
- Lưu "công thức" đã chạy được vào hồ sơ provider (headers/apiStyle/baseURL) để lần sau đẩy lên server khác dùng ngay.

## Test
- Unit: sinh ma trận biến thể + thứ tự ưu tiên + giới hạn; parse/validate JSON hành động (từ chối host lạ, placeholder lạ, action lạ); che secret trong kết quả thử (body chứa key bị phản hồi lại, header `set-cookie`); dừng sau 8 lượt; lệnh curl không chứa key trên command line.
- Widget: nhật ký tiến trình, Dừng, câu hỏi `ask_user`, thẻ diff + Áp dụng.
- **Smoke thật** `tool/provider_autofix_smoke.dart` dùng **relay giả cục bộ** (HTTP server Dart chạy trên máy test, chỉ trả 200 khi đúng `User-Agent: opencode/<x>` **và** đúng kiểu Responses, còn lại trả 401 "Invalid API key" gây hiểu nhầm): bắt đầu từ cấu hình thiếu header + sai kiểu API → hệ thống tự tìm ra cấu hình đúng (qua ma trận hoặc agent) → phép thử cuối qua opencode thật với provider tạm → gỡ provider tạm, cấu hình opencode trước/sau trùng nhau. In nhật ký các phép thử. Có thể thêm chế độ thử với relay thật nếu đặt biến môi trường `RC_PROBE_REAL=1` (không bắt buộc; không in key).

## Môi trường test
Như các task trước (`RC_SSH_*`, key test, opencode 4096 — không dừng). Không đổi provider `xingchi` hay model mặc định thật của người dùng.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `provider_autofix_smoke.dart` OK (kèm nhật ký phép thử; chứng minh không có secret trong payload gửi agent và trong command line).
3. `flutter build ios --simulator --debug` thành công.

## Ngoài phạm vi
- Tự đăng ký tài khoản/mua key. Provider có OAuth (task 010 đã có).
