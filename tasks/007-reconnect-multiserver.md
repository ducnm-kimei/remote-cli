---
id: "007"
title: Tự kết nối lại khi mất mạng/đổi mạng, bù sự kiện bị lỡ, nhiều server cùng lúc
phase: 5
depends: ["008"]
---
## Mục tiêu
Kết nối bền: mất Wi-Fi, chuyển Wi-Fi ↔ 4G, server khởi động lại, SSH bị đứt → app tự nối lại, không mất trạng thái lane/chat, không lỡ thông báo quan trọng. Nhiều server kết nối cùng lúc. (PLAN.md mục 4.6, giai đoạn 5.)

## Phạm vi
- `app/` (toàn bộ). Dependency được phép thêm: `connectivity_plus`. Không thêm gì khác.
- Tập trung ở `ConnectionManager`, tunnel/SSE, lanes/chat controller; hạn chế đụng màn hình onboarding/provider (task 010 có thể chạy song song).

## Yêu cầu chi tiết

### 1. Phát hiện mất kết nối
- SSH: lỗi/đóng socket, keepalive (15s) thất bại 2 lần liên tiếp.
- SSE: stream đóng/lỗi, hoặc **không có dữ liệu nào trong 45s** (opencode gửi heartbeat/`server.connected`; xác minh thực tế bằng cách quan sát `/global/event` trên máy này ≥ 60s và ghi lại chu kỳ heartbeat vào báo cáo; nếu không có heartbeat, dùng `GET /global/health` mỗi 30s qua tunnel thay thế).
- Mạng: `connectivity_plus` báo đổi loại mạng/mất mạng → coi kết nối hiện tại là nghi ngờ → kiểm tra health ngay; lỗi → reconnect.
- App trở lại foreground → kiểm tra health ngay.

### 2. Kết nối lại
- Trạng thái mới cho `ServerConnection`: `reconnecting(attempt, nextRetryAt, lastError)`.
- Backoff 1s, 2s, 5s, 10s, 30s (tối đa 30s), có jitter ±20%; reset khi thành công. Khi mạng vừa có lại → thử ngay.
- Reconnect chạy lại SSH → (không cần dò lại opencode, dùng binary đã biết; nếu health fail mới chạy bootstrap đầy đủ) → tunnel mới (cổng local có thể đổi — mọi client phải lấy `baseUrl` mới qua provider, không giữ URL cũ) → SSE mới.
- Không reconnect khi người dùng chủ động "Ngắt kết nối".
- UI: chấm trạng thái server vàng nhấp nháy + banner "Đang kết nối lại… (lần N)" ở màn hình lane/chat; nút "Thử ngay".

### 3. Bù trạng thái sau khi nối lại
- Lanes: tải lại snapshot (đã có ở task 004) — đảm bảo chạy sau mỗi lần reconnect.
- Chat đang mở: tải lại tin nhắn, giữ vị trí cuộn và bản nháp; tin "đang gửi" chưa có xác nhận → hiện "Chưa rõ đã gửi chưa" với nút Gửi lại (không tự gửi lại để tránh trùng).
- Thông báo bù: so snapshot trước khi mất kết nối với snapshot mới → sinh intent cho các thay đổi bị lỡ: lane mới, busy→idle, permission/question mới đang chờ (dùng lại `NotificationPolicy` task 006; không báo lại cái đã báo — theo id request / sessionId+thời điểm).

### 4. Nhiều server
- Kết nối đồng thời nhiều server, mỗi server một SSH + tunnel + SSE độc lập; lỗi của server này không ảnh hưởng server khác.
- Danh sách server hiện trạng thái từng server + số lane cần chú ý (⚠️/❓).
- Tuỳ chọn trong Cài đặt: "Tự kết nối các server khi mở app" (mặc định bật cho server đã từng kết nối thành công).

### 5. Test
- Unit: backoff + jitter + reset; máy trạng thái reconnect (fake transport: đứt SSH, đứt SSE, timeout heartbeat, đổi mạng, người dùng ngắt); diff snapshot → intent bù không trùng.
- Widget: banner reconnect, chấm trạng thái, nút Thử ngay.
- **Smoke thật** `tool/reconnect_smoke.dart`: kết nối localhost → mở SSE → **giết tunnel/SSH phía client** (đóng socket) → xác nhận tự nối lại trong ≤ 10s với cổng local mới → tạo session `smoke-reconnect-<ts>` trong lúc đang đứt (qua `curl` trực tiếp 127.0.0.1:4096) → sau khi nối lại, snapshot có session đó và diff sinh intent `created` → xoá session. Lặp 3 lần.

## Môi trường test
Như các task trước (`RC_SSH_*`, key test, opencode 4096 — **không dừng LaunchAgent opencode**; chỉ đóng kết nối phía client). Không động vào session khác.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh.
2. `reconnect_smoke.dart` OK 3/3 lần (ghi output, kèm chu kỳ heartbeat SSE quan sát được).
3. `flutter build ios --simulator --debug` thành công.

## Ngoài phạm vi
- Push APNs. Onboarding model (task 010).
