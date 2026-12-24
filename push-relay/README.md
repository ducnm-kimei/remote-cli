# Remote CLI APNs Push Relay (Tự host trên VPS hoặc Cloudflare Worker)

Service siêu nhẹ (**0 dependency ngoài**) giữ **APNs Auth Key (`.p8`)** trên server của bạn để gửi thông báo đẩy từ `rc-bridge` đến iPhone khi app đang tắt/ở nền, chuẩn thương mại App Store (không bao giờ để lộ `.p8` trong app hay trên máy người dùng).

---

## Bước 1: Tạo APNs Auth Key (`.p8`) trên Apple Developer
1. Vào [Apple Developer → Keys](https://developer.apple.com/account/resources/authkeys/list) → bấm **`+`**.
2. Đặt tên (ví dụ `Remote CLI APNs`) → tick **Apple Push Notifications service (APNs)** → **Continue → Register**.
3. Tải file `AuthKey_<KEY_ID>.p8` và ghi lại **Key ID** (10 ký tự).

---

## Bước 2: Deploy lên VPS riêng (không phụ thuộc Cloudflare)

### Cách A: Chạy bằng Docker Compose (khuyên dùng)
1. Copy thư mục `push-relay/` và file `.p8` lên VPS (đổi tên thành `apns.p8`, đặt quyền `600`):
   ```sh
   scp -r push-relay user@your-vps:~/push-relay
   scp AuthKey_<KEY_ID>.p8 user@your-vps:~/push-relay/apns.p8
   ```
2. Trên VPS, tạo file `.env` và chạy container:
   ```sh
   cd ~/push-relay
   chmod 600 apns.p8
   echo "APNS_KEY_ID=<KEY_ID_10_KY_TU>" > .env
   docker compose up -d --build
   ```
3. Kiểm tra service chạy cục bộ:
   ```sh
   curl -s http://127.0.0.1:8787/health
   # Kết quả mong đợi: {"ok":true,"configured":true}
   ```

### Cách B: Chạy trực tiếp bằng Node.js 20+ (không cần Docker)
```sh
cd ~/push-relay
APNS_TEAM_ID=QD7698TVHB \
APNS_BUNDLE_ID=vn.kimei.remotecli.app \
APNS_KEY_ID=<KEY_ID> \
APNS_PRIVATE_KEY_PATH=$PWD/apns.p8 \
HOST=127.0.0.1 PORT=8787 \
node server.mjs
```
*(Có thể bọc bằng `pm2` hoặc `systemd` để tự khởi động lại khi reboot VPS.)*

### Bước 3: Bật HTTPS cho tên miền (ví dụ `https://push.kimei.vn`)
Trỏ bản ghi DNS **A** của `push.kimei.vn` về IP VPS, rồi cấu hình reverse proxy:

- **Dùng Caddy** (tự cấp SSL Let's Encrypt trong 1 file `/etc/caddy/Caddyfile`):
  ```caddy
  push.kimei.vn {
      reverse_proxy 127.0.0.1:8787
  }
  ```
- **Hoặc dùng Nginx + Certbot**:
  ```nginx
  server {
      server_name push.kimei.vn;
      location / {
          proxy_pass http://127.0.0.1:8787;
          proxy_set_header Host $host;
      }
  }
  ```
  Sau đó chạy `sudo certbot --nginx -d push.kimei.vn`.

Kiểm tra HTTPS từ bên ngoài:
```sh
curl -s https://push.kimei.vn/health
# {"ok":true,"configured":true}
```

---

## Bước 4: Gắn URL VPS vào App
- **Thử nghiệm ngay trên bản TestFlight hiện tại**: mở app trên iPhone → **Cài đặt → APNs Push Relay** → nhập `https://push.kimei.vn` → bấm **Lưu**.
- **Khi build bản bán trên App Store** (khách hàng không cần tự nhập):
  ```sh
  flutter build ipa --dart-define=RC_PUSH_RELAY_URL=https://push.kimei.vn
  ```

---

## (Tuỳ chọn) Deploy lên Cloudflare Workers
Nếu muốn dùng Cloudflare Workers thay vì VPS:
```sh
cd push-relay
npx wrangler login
npx wrangler secret put APNS_KEY_ID
npx wrangler secret put APNS_PRIVATE_KEY < /path/to/AuthKey_<KEY_ID>.p8
npx wrangler deploy
```
