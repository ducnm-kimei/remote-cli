---
id: "022"
title: Hỗ trợ opencode v2 — nhận diện phiên bản, xác thực Basic, kết nối và health qua /api
phase: 5
depends: ["020"]
---
## Bối cảnh (test máy thật 2026-12-05)
Một server của người dùng chạy **opencode v2.4.4** (`~/.opencode/bin/opencode`). App báo "opencode không healthy" vì v2 trả HTML web UI (HTTP 200) cho `/global/health`; API thật của v2 nằm dưới `/api/...` và bắt buộc HTTP Basic. Toàn bộ khảo sát: **`docs/opencode-v2/NOTES.md`** và spec **`docs/opencode-v2/openapi-2.4.4.json`** — đọc trước khi code. App phải hỗ trợ **cả v1 (giữ nguyên hành vi hiện tại) và v2**.

Task này làm phần nền: phiên bản, xác thực, khởi động, health, luồng sự kiện, lớp trừu tượng client. Phần chat đầy đủ trên v2 là task 023.

## Yêu cầu
1. **Nhận diện phiên bản** trong bootstrap: sau khi tìm được binary, chạy `<binary> --version` qua SSH, parse `v?MAJOR.MINOR.PATCH` (dùng `semver.dart`). `major >= 2` → giao thức v2, ngược lại v1. Lưu `protocol` + `version` vào kết quả kết nối và hiện ở Chi tiết server.
2. **Mật khẩu server v2**: app sinh một mật khẩu ngẫu nhiên (≥ 32 byte, base64url) **riêng cho mỗi server**, lưu trong secure storage (cùng chỗ với secret SSH hiện có), không bao giờ ghi vào log/`rc.connect`/báo lỗi/Chi tiết (che thành `***`).
3. **Khởi động v2**: `startCommand` cho v2 truyền mật khẩu qua **stdin**, không đặt trên dòng lệnh (tránh lộ qua `ps`), ví dụ `/bin/sh -c 'IFS= read -r OPENCODE_SERVER_PASSWORD; export OPENCODE_SERVER_PASSWORD; … nohup <binary> serve --hostname 127.0.0.1 --port 4096 …'` với mật khẩu ghi vào stdin của lệnh exec. Log của serve (có dòng `server password …` nếu v2 tự sinh) — không bao giờ đọc/hiện trong app; nếu cần trích stderr cho Chi tiết thì lọc bỏ dòng chứa `password`.
4. **Health v2**: `GET /api/info` kèm `Authorization: Basic base64("opencode:<pw>")` → JSON có `version` là healthy. Kết quả phân loại:
   - 200 JSON có `version` → ready.
   - **401** → tiến trình v2 trên 4096 dùng mật khẩu khác (vd do lần chạy trước/không phải app khởi động với mật khẩu hiện tại). Nếu tiến trình trên 4096 là `opencode … serve … 4096` (cùng quy tắc an toàn của task 020) → khởi động lại một lần với mật khẩu của app rồi kiểm tra lại; nếu không phải → lỗi rõ "Cổng 4096 có opencode v2 với mật khẩu khác" + Chi tiết.
   - 200 nhưng `content-type` là HTML (gặp ở v1-client gọi v2 hoặc ngược lại) → lỗi rõ "phiên bản opencode không khớp giao thức" thay vì "không phản hồi".
   - Timeout → luồng tự phục hồi của task 020 (dùng chung giới hạn 1 lần).
5. **Lớp trừu tượng**: tách `OpencodeClient` thành giao diện chung (các method app đang dùng) + `OpencodeV1Client` (code hiện tại, hành vi không đổi) + `OpencodeV2Client`. Mọi request HTTP và SSE của V2 gắn header Basic; tuân thủ timeout/đóng request của task 020. Trong task này V2 cài đặt: `health/info`, danh sách session (`GET /api/session`, bóc `{"data":[…],"cursor"}` và phân trang theo `cursor.next`), tạo session (`POST /api/session`), luồng sự kiện `GET /api/event` (bỏ qua `: heartbeat`, coi `server.connected` là đã nối; map `session.created/updated/deleted` sang model sự kiện hiện có). Các method còn lại của V2 ném lỗi có kiểu `UnsupportedOnV2` → UI hiện "Chưa hỗ trợ trên opencode v2 (đang làm)" thay vì crash.
6. Không dùng dịch vụ nền `opencode serve --service` của v2; không đụng `~/.config/opencode/service.json`.

## Phạm vi file
`app/lib/core/opencode/**`, `app/lib/core/connection/**`, `app/lib/core/storage/**` (nếu cần cho secret), `app/lib/features/servers/**`, test tương ứng, `app/tool/ssh_smoke.dart`, `docs/opencode-v2/NOTES.md` (bổ sung phát hiện mới).

## Kiểm thử
- Unit (fake transport): parse `--version` (`opencode v2.4.4`, `1.19.6`, rác); v2 health 200 JSON/401/HTML/timeout → đúng nhánh; 401 + tiến trình là `opencode serve 4096` → restart đúng 1 lần; 401 + tiến trình lạ → không kill.
- Unit: header Basic có mặt trên mọi request V2 và SSE; mật khẩu không xuất hiện trong bất kỳ chuỗi log/diagnostic nào (assert trên toàn bộ log thu được).
- Unit: bóc envelope `data`/`cursor`, phân trang; parse SSE v2 (dùng mẫu trong NOTES.md).
- **Tích hợp với v2 thật trên máy dev** (test có điều kiện, bỏ qua nếu không có biến môi trường `OC_V2_BIN`; trên máy dev binary v2.4.4 đã có tại `$HOME/.cache/remote-cli/opencode-v2.4.4/opencode`): khởi động v2 cô lập theo NOTES.md (HOME riêng trong thư mục tạm, cổng ngẫu nhiên), V2 client: info → tạo session → thấy `session.created` qua SSE → list có session đó. Ghi cách chạy vào báo cáo. Không chạy v2 với HOME thật.
- v1: toàn bộ test hiện có vẫn xanh; smoke thật `tool/ssh_smoke.dart` (v1) vẫn OK.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Test tích hợp v2 chạy xanh với `OC_V2_BIN` trỏ tới binary v2.4.4 (báo cáo kèm output). 4. Không secret nào trong repo/log/test fixture.

## Ngoài phạm vi
Tin nhắn, gửi prompt, dừng, quyền/form, provider/model trên v2 (task 023). Tự nâng cấp/hạ cấp opencode trên server.
