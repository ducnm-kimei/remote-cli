---
id: "135"
title: Lưu trữ nhanh phiên đã kết thúc và đã bị phiên mới cùng thư mục thay thế
phase: 1
depends: ["132"]
---
## Vấn đề (đã điều tra trên server thật)
Workflow chuyển giao lane (ví dụ S25-07: phiên cũ ghi dòng cuối 21:32:54, tiến trình thoát; phiên mới bắt đầu 21:32:55 trong cùng thư mục) không đóng phiên cũ trong app, vì nó tự thoát. Phiên cũ vẫn hiện 10–15 phút do các lớp chờ cộng dồn của bridge: 5 phút không hoạt động, khoảng yên 5 phút (`quiet_window`) cho phiên từng có subagent, giữ phiên vừa được xem, và chu kỳ quét 5 phút. Bridge biết tiến trình cũ đã thoát và đã có phiên mới cùng thư mục ngay sau đó, nên không cần chờ.

## Yêu cầu
1. **Điều kiện "đã bị thay thế"** (tất cả phải đúng): (a) phiên Claude không còn bằng chứng tiến trình sống (không có registry `sessions/<pid>.json` hợp lệ pid sống + `procStart`, không có `rcc`/attach sống cho đúng phiên); (b) hoạt động cuối của nó cũ hơn 30 giây; (c) không có quyền, câu hỏi, hàng đợi terminal hay lượt chạy dở của chính nó; (d) trong **cùng thư mục làm việc** và **cùng tài khoản** có phiên khác **bắt đầu sau** thời điểm hoạt động cuối của nó, hoặc bắt đầu cách thời điểm đó không quá 120 giây trước; (e) không phải phiên bị lưu trữ tay, force close hay bị người dùng khôi phục gần đây (`restoreHold`); (f) không có phiên con đang chạy thuộc nó (cạnh quan hệ đã biết, đúng quy tắc task 117).
2. Phiên thoả điều kiện thì **bỏ qua lớp chờ 5 phút, `quiet_window` và chu kỳ quét**, lưu trữ trong tối đa ~30 giây, lý do `superseded`, bởi `auto`. Lớp bảo vệ phiên vừa được người dùng xem chỉ giữ **60 giây** kể từ lần xem cuối cho trường hợp này (không giữ 5 phút).
3. Chạy bằng bộ theo dõi realtime của task 130 và 133 (hoặc tick nhẹ riêng 10 giây), không thêm quét nặng; chỉ đọc registry/metadata đã có trong bộ nhớ hoặc `stat`, giới hạn số phiên xét mỗi tick.
4. Phát `session.updated` khi lưu trữ để app gỡ phiên khỏi danh sách ngay. Phiên tự khôi phục vì hoạt động mới thì theo cơ chế hiện có.
5. Thêm bộ đếm `superseded` vào dòng log `sessions.auto_archive`. Không log nội dung hay đường dẫn đầy đủ.
6. Áp dụng cho Claude; các CLI khác giữ nguyên nếu chưa có bằng chứng thay thế tương đương (ghi rõ trong báo cáo).
7. Không thay đổi quy tắc task 132 (phiên có tiến trình sống không bị lưu trữ).

## Test
Hai phiên giả cùng thư mục: cũ đã thoát + mới bắt đầu sau -> cũ được lưu trữ trong ≤30 giây với lý do `superseded`; cũ còn tiến trình sống -> không; mới bắt đầu quá 120 giây trước hoạt động cuối của cũ -> không; có quyền đang chờ -> không; vừa được xem trong 60 giây -> giữ, quá 60 giây -> lưu trữ; thư mục hoặc tài khoản khác -> không; lưu trữ tay/force close -> không đụng; phiên con đang chạy -> giữ.

## Phạm vi file
bridge/rc_bridge.py, bridge/tests/*
