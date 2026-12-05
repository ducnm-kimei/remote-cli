---
id: "020"
title: Tự phục hồi khi opencode trên server bị treo (health timeout)
phase: 5
depends: ["018"]
---
## Bối cảnh (test máy thật 2026-12-05)
App báo lỗi ở bước "Mở tunnel và kiểm tra health" với server HP (Linux, Tailscale SSH). Claude kiểm tra: tiến trình `opencode serve --port 4096` (do app/smoke khởi động ~9 giờ trước) vẫn LISTEN nhưng **treo** — 42 kết nối xếp hàng, `GET /global/health` timeout 10s. Kill và để app khởi động lại → kết nối OK sau ~2.5s. App hiện chỉ báo lỗi rồi dừng dù đã có `OpencodeBootstrap.restartCommand`.

## Yêu cầu
1. Khi bước health thất bại do **timeout/không phản hồi** (khác với "không có tiến trình"), app:
   - Tự thử **khởi động lại một lần**: dùng `restartCommand` hiện có (launchctl/systemd/lsof+kill chỉ khi lệnh là `opencode … serve … 4096`; không bao giờ giết tiến trình lạ), sau đó khởi động lại `opencode serve` như luồng hiện tại, rồi kiểm tra health lại (timeout hợp lý, vd. 20s).
   - Màn kết nối hiện bước con "opencode không phản hồi — đang khởi động lại…" rồi kết quả.
   - Nếu vẫn lỗi: bước ✗ với thông điệp "opencode trên server không phản hồi" + Chi tiết (thời gian chờ, PID/lệnh nếu có, stderr rút gọn đã che) + nút **"Khởi động lại opencode"** để thử thủ công.
2. Không vòng lặp khởi động lại vô hạn: tối đa 1 lần tự động mỗi lượt kết nối; reconnect tự động (task 007) cũng tôn trọng giới hạn này.
3. Ghi log `rc.connect` cho bước khởi động lại.

## Phạm vi file
`app/lib/core/opencode/**`, `app/lib/core/connection/**`, `app/lib/features/servers/connection_screen.dart`, test tương ứng.

## Kiểm thử
- Unit/fake: health timeout → gọi restart đúng 1 lần → health OK → ready; health timeout → restart → vẫn timeout → failure có nút thủ công; tiến trình lạ trên 4096 → không kill, báo lỗi rõ.
- Không test chờ vô hạn.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Smoke thật `tool/ssh_smoke.dart` vẫn OK.

## 4. không để kết nối treo chồng chất (BẮT BUỘC)
Khi opencode HP bị treo có **42 kết nối xếp hàng** trên 127.0.0.1:4096 (`ss` Recv-Q=42). Nhiều khả năng một phần do app: mỗi lượt kết nối/reconnect mở thêm request (health, SSE /global/event, snapshot) qua tunnel mà không đóng request cũ khi thất bại/timeout. Yêu cầu:
1. **Mọi HTTP request qua tunnel có timeout** (connect + toàn bộ; SSE: timeout kết nối ban đầu và watchdog không có dữ liệu/heartbeat) và **luôn đóng** (HttpClientRequest.abort / client.close(force: true)) khi timeout, lỗi, hủy, hay khi lượt kết nối bị thay thế.
2. **Một server = tối đa một SSE stream đang mở** và tối đa **một** health check đang bay; health/reconnect mới phải hủy cái cũ trước.
3. Khi reconnect hoặc ngắt kết nối: đóng toàn bộ request đang mở, đóng local forwarder (tunnel) cũ và các SSH channel `direct-tcpip` của nó trước khi mở tunnel mới; không để channel mồ côi.
4. Backoff reconnect (task 007) không mở request mới khi request trước còn chờ.
5. Test (fake server không bao giờ trả lời): sau N lần reconnect/health timeout, số kết nối/channel đang mở tới fake = **≤ 1 SSE + ≤ 1 health**, không tăng theo N. Test tunnel: đóng forwarder → mọi channel đã đóng.
6. Smoke thật vẫn OK; thêm vào báo cáo số channel mở tối đa quan sát được trong một lượt kết nối.
