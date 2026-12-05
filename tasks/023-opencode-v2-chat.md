---
id: "023"
title: Hỗ trợ opencode v2 — chat đầy đủ (tin nhắn, gửi, dừng, quyền/form, model)
phase: 5
depends: ["022"]
---
## Bối cảnh
Task 022 đã có `OpencodeV2Client` (Basic auth, `/api/info`, session list/create, SSE `/api/event`) và lỗi `UnsupportedOnV2` cho phần còn lại. Task này lấp toàn bộ phần còn lại để một server v2 dùng được như v1 trong app. Tài liệu: `docs/opencode-v2/NOTES.md`, spec `docs/opencode-v2/openapi-2.4.4.json` (nguồn sự thật cho schema — tra `components.schemas`, không đoán).

## Yêu cầu
Cài đặt trong `OpencodeV2Client` (và adapter map sang model hiện có của app, không đổi UI trừ chỗ ghi rõ) mọi method mà V1 có, theo bảng:
| Chức năng app | v2 |
|---|---|
| Lịch sử tin nhắn | `GET /api/session/{id}/message` (phân trang `cursor`, `order`, `limit`) + `GET …/message/{messageID}` |
| Gửi tin | `POST /api/session/{id}/prompt` — luôn gửi `id` do app sinh (idempotent, retry an toàn), `text`, file đính kèm nếu app có |
| Dừng lượt chạy (cả task 021 dùng) | `POST /api/session/{id}/interrupt` |
| Trạng thái session / đang chạy | `GET /api/session/active` + sự kiện SSE |
| Quyền | `GET /api/permission/request`, `GET /api/session/{id}/permission`, trả lời `POST …/permission/{requestID}/reply` với `decision` theo schema `Permission.Reply` |
| Câu hỏi (v1 `question`) | v2 "form": `GET /api/form`, `GET /api/session/{id}/form`, `POST …/form/{formID}/reply`, huỷ `DELETE …/form/{formID}` — map sang UI câu hỏi hiện có |
| Agent / model / provider | `GET /api/agent`, `GET /api/model`, `GET /api/model/default`, `GET /api/provider`, đổi model của session `POST /api/session/{id}/model`, đổi agent `POST …/agent` |
| Config | `GET /api/config`, `PATCH /api/experimental/config` (chỉ dùng nếu app cần đổi model mặc định) |
| Đăng nhập provider (onboarding) | v2 dùng `integration`/`credential` (`/api/integration/...`, `/api/credential`). Nếu luồng onboarding hiện tại không map gọn được: trên v2 hiện thông báo "Cấu hình provider bằng CLI trên server: `opencode auth`" thay vì nút đăng nhập — ghi rõ trong báo cáo |
| Todo, diff, các tính năng khác V1 đang có | tìm endpoint tương đương trong spec; nếu không có → ẩn tính năng đó trên v2 (không crash), liệt kê trong báo cáo |

Sự kiện SSE: liệt kê mọi `type` mà v2 phát (từ spec, schema của `/api/event`), map đầy đủ sang `OpencodeEvent` hiện có để chat stream mượt như v1 (text delta, tool, trạng thái, quyền/form mới, session idle). Sự kiện không biết → bỏ qua có log debug, không crash.

## Phạm vi file
`app/lib/core/opencode/**`, `app/lib/features/**` (chỉ chỗ cần rẽ nhánh v1/v2 hoặc ẩn tính năng không có trên v2), test tương ứng, `app/tool/` (smoke v2), `docs/opencode-v2/NOTES.md`.

## Kiểm thử
- Unit cho từng mapping với fixture JSON **thu từ v2 thật** (không tự bịa shape): chạy v2 cô lập theo NOTES.md, ghi lại response/SSE vào `app/test/fixtures/opencode_v2/` — rà để không có secret/đường dẫn home thật (thay bằng `/home/user`).
- Muốn có fixture cho lượt chạy model thật (text delta, tool, permission): cấu hình provider cho v2 cô lập bằng biến môi trường / API credential **trong lúc chạy**, đọc key từ cấu hình v1 sẵn có của máy dev nếu cần, **không** ghi key vào repo, fixture hay báo cáo. Nếu không làm được thì dùng session không cần model (tạo session, permission/form tạo qua API `POST …/permission`, `POST …/form`) và ghi rõ trong báo cáo.
- Smoke `tool/chat_smoke.dart` (hoặc bản v2 mới) chạy được với v2 cô lập khi có `OC_V2_BIN` (máy dev: `$HOME/.cache/remote-cli/opencode-v2.4.4/opencode`).
- v1 không đổi hành vi: mọi test cũ xanh, smoke v1 OK.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Smoke v2 cô lập: tạo session → gửi prompt (nếu có provider) → thấy câu trả lời stream → dừng được; báo cáo kèm output. 4. Báo cáo liệt kê tính năng nào trên v2 bị ẩn/khác v1.

## Ngoài phạm vi
PTY/terminal, automation, artifacts, machine, voice, push của v2.
