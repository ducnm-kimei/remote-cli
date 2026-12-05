# opencode v2 — ghi chép tích hợp (khảo sát 2026-12-05, v2.4.4)

Nguồn: server thật của người dùng (Linux, `~/.opencode/bin/opencode`, v2.4.4) + chạy thử cô lập trên Mac.
Spec đầy đủ: `openapi-2.4.4.json` (lấy từ `GET /openapi.json` của chính server).

## Khác biệt chính so với v1 (1.x, app đang dùng)
| | v1 (1.19.x) | v2 (2.4.x) |
|---|---|---|
| Phát hành | npm `opencode-ai`, script `opencode.ai/install` | **chỉ GitHub release** `anomalyco/opencode` tag `v2.x` (script install và npm chỉ có v1) |
| Đường dẫn API | `/global/health`, `/session`, `/doc`… | mọi API dưới **`/api/...`**; spec ở `/openapi.json`. Đường dẫn khác (kể cả `/global/health`, `/doc`) trả **HTML web UI với HTTP 200** |
| Xác thực | không | **HTTP Basic**, user `opencode`, mật khẩu = `OPENCODE_SERVER_PASSWORD` nếu có, nếu không **mỗi lần `serve` sinh mật khẩu ngẫu nhiên** và in ra stdout dòng `server password <pw>`. Thiếu/sai → 401 JSON `{"_tag":"UnauthorizedError",...}` |
| Health | `GET /global/health` → `{healthy:true, version}` | `GET /api/info` → `{"version":"2.4.4","pid":…,"hostname":…,"urls":[…],"paths":{…},"capabilities":{…}}` |
| Bao gói list | mảng | `{"data":[...],"cursor":{"previous":…,"next":…}}`; object đơn: `{"data":{...}}` |
| Sự kiện | SSE `/global/event` | SSE `GET /api/event` (lọc `?types=`), dòng `data: {"id","type","created","location","data":{...},"durable":{...}}`, heartbeat `: heartbeat`; sự kiện đầu `server.connected` |
| Gửi tin | `POST /session/{id}/prompt_async` | `POST /api/session/{id}/prompt` (`id` tuỳ chọn để idempotent, `text`, `files`…) |
| Dừng | `POST /session/{id}/abort` | `POST /api/session/{id}/interrupt` |
| Quyền / câu hỏi | `/permission`, `/question` | `/api/session/{id}/permission/{requestID}/reply` (`decision`), "form" thay "question": `/api/session/{id}/form/{formID}/reply` |
| Dịch vụ nền | — | `opencode serve --service` (cổng ngẫu nhiên, vd 49374) do CLI v2 tự bật; app **không** dùng nó |

Ví dụ thật:
```
GET /api/session → {"data":[],"cursor":{"previous":null,"next":null}}
POST /api/session {} → {"data":{"id":"ses_…","projectID":"…","cost":0,"tokens":{…},"time":{"created":…,"updated":…},"location":{"directory":"…"}}}
SSE: data: {"id":"evt_…","type":"session.created","location":{"directory":"…"},"data":{"sessionID":"ses_…","slug":"clever-eagle","version":"2.4.4",…},"durable":{"aggregateID":"ses_…","seq":0,"version":1}}
```

## Chạy v2 cô lập để thử (không đụng opencode v1 của máy)
```bash
gh release download v2.4.4 -R anomalyco/opencode -p 'opencode-darwin-arm64.zip' -p SHA256SUMS   # kiểm SHA256SUMS
unzip opencode-darwin-arm64.zip -d <dir>/bin
H=<dir>/home; mkdir -p $H
HOME=$H XDG_CONFIG_HOME=$H/.config XDG_DATA_HOME=$H/.local/share XDG_STATE_HOME=$H/.local/state XDG_CACHE_HOME=$H/.cache \
  OPENCODE_SERVER_PASSWORD=<pw> <dir>/bin/opencode serve --hostname 127.0.0.1 --port 4196
curl -u opencode:<pw> http://127.0.0.1:4196/api/info
```
**Không** chạy v2 với HOME thật: v2 có migration dữ liệu v1 (`/api/experimental/migration/v1`).

## Tích hợp nền trong app

- Bootstrap đọc `<binary> --version` sau khi tìm binary; `major >= 2` chọn giao thức v2.
- Mật khẩu server được sinh độc lập theo server trong secure storage. Khi chạy `serve`, shell đọc mật khẩu từ stdin rồi export `OPENCODE_SERVER_PASSWORD`; không đưa mật khẩu vào argv. Các log khởi động được lọc dòng có `password`.
- Health v2 dùng `GET /api/info` với Basic user `opencode`; lệnh dò truyền cấu hình curl qua stdin. HTTP 200 HTML là dấu hiệu giao thức không khớp. HTTP 401 chỉ được khởi động lại khi xác minh tiến trình chiếm cổng 4096 đúng là `opencode serve --port 4096`.
- `/api/project` trả mảng thô; `/api/session` trả envelope `data` và `cursor.next`. Tạo session nhận `location: {directory}`. `GET /api/event` dùng cùng Basic header; parser bỏ dòng heartbeat và chuẩn hoá các sự kiện session sang model lane hiện tại.
- Chạy kiểm thử tích hợp trong worktree bằng `OC_V2_BIN=/đường/dẫn/opencode flutter test test/core/opencode/opencode_v2_integration_test.dart`. Test đặt `HOME` và các thư mục XDG trong thư mục tạm, chọn cổng trống, truyền mật khẩu qua môi trường của tiến trình thử nghiệm, rồi dọn tiến trình/thư mục.
