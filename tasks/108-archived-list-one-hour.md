---
id: "108"
title: Danh sách lưu trữ chỉ giữ phiên trong 1 giờ để hết lag
phase: 3
depends: []
---
## Mục tiêu
App lag khi danh sách session lưu trữ lớn. Người dùng yêu cầu Claude xử lý trực tiếp.

## Nguyên nhân (đã đo 2026-12-08)
- Server opencode trên máy: 186 session, 185 đã lưu trữ, 8 được lưu trữ trong 1 giờ gần đây.
- `GroupedPage`/`GroupedSection` dựng mọi dòng trong `Column` (không lười).
- Widget test trên máy dev, mở mục lưu trữ: vẽ lại 17ms (8 phiên), 89ms (200), 260ms (600). Thu gọn: dưới 10ms.

## Phạm vi
`app/lib/features/lanes/{session_preferences,global_lanes_screen}.dart` và test lanes.

## Yêu cầu chi tiết
- Mục lưu trữ (kể cả khi tìm kiếm) chỉ hiện phiên có `archivedAt` cách hiện tại <= 1 giờ.
- Lưu trữ không có mốc thời gian (server cũ, cờ cục bộ) vẫn hiện.
- Chỉ ẩn trên app: không xoá, không đổi dữ liệu server.

## Tiêu chí nghiệm thu
- Test mốc 59, 60, 61 phút; `scripts/verify.sh` xanh.

## Ngoài phạm vi
Dựng danh sách lười; ngừng tải phiên lưu trữ cũ từ server.
