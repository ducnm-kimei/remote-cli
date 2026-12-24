---
id: "109"
title: Bàn giao giữ đúng tên session, bỏ dòng tiếp nối, kế thừa Auto
phase: 3
depends: []
---
## Mục tiêu
Người dùng yêu cầu Claude xử lý trực tiếp.

## Yêu cầu chi tiết
- Bỏ cả hai banner "Tiếp nối từ …" và "Lane này đã chuyển sang …" trong chat.
- Phiên kế tiếp giữ tên phiên nguồn; bỏ đuôi `(tiếp N)`, `[bg:…]`. OpenCode đích vẫn tạo bằng tên có marker để khôi phục khi mất phản hồi rồi đổi lại.
- Bridge dùng `title` app gửi khi tạo phiên từ gói bàn giao.
- Phiên chưa được người dùng chọn chế độ Auto thì theo phiên cha, hoặc phiên mà nó tiếp nối; lựa chọn tại phiên luôn ưu tiên. Không rõ nguồn gốc hoặc vòng lặp thì tắt.

## Tiêu chí nghiệm thu
- Test kế thừa/ghi đè/vòng lặp, test tên phiên; `scripts/verify.sh` xanh.

## Ngoài phạm vi
Thẻ thu gọn "Bản bàn giao" (nội dung gửi cho agent) giữ nguyên.
