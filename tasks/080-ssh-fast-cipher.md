---
id: "080"
title: SSH ưu tiên ChaCha20-Poly1305 — giải mã AES-GCM trên luồng UI đang làm app đứng hình
phase: 6
depends: ["007"]
---
## Bối cảnh (điều tra 2026-12-07, đo AOT trên Mac)
`dartssh2` 4.2.0 giải mã trên main isolate: AES-256-GCM 1,3 MiB/s (mặc định hiện dùng vì `SSHClient` không khai báo `algorithms`), AES-256-CTR+HMAC 11 MiB/s, ChaCha20-Poly1305 31 MiB/s. Mỗi trang lịch sử ~365 KiB làm đứng hình ~0,3s.

## Phạm vi
`app/lib/core/ssh/**` và test tương ứng. Không đổi gì khác.

## Yêu cầu
1. Truyền `algorithms: SSHAlgorithms(cipher: …)` với thứ tự: ChaCha20-Poly1305, AES-CTR (256, 128), rồi AES-GCM và các cipher mặc định còn lại. **Chỉ đổi thứ tự**: không thêm cipher yếu (CBC…) ngoài mặc định thư viện đang chào, không bỏ cipher đang có để server cũ vẫn nối được. KEX, host key, MAC, TOFU giữ nguyên mặc định.
2. Áp dụng cho mọi nơi tạo `SSHClient`.
3. Ghi cipher đã thương lượng vào log chẩn đoán nếu thư viện cho đọc (không secret); không thì bỏ, ghi trong báo cáo.

## Kiểm thử
- Test danh sách cipher: ChaCha20 đứng đầu, tập cipher bằng đúng tập mặc định (không thêm, không bớt).
- Test kết nối SSH hiện có vẫn xanh.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo số đo giải mã trước/sau (script đo tạm, xoá sau khi đo). Không gây tải nhân tạo, không để lại tiến trình/file tạm.
