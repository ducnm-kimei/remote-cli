---
id: "021"
title: Tự dừng lane treo (không phản hồi quá 1 giờ), giữ lane đang làm việc thật
phase: 5
depends: ["018"]
---
## Bối cảnh (người dùng, 2026-12-05)
"bản thân app phải đóng được những lane đang bị treo luôn để tránh việc quá nhiều session treo còn những session nào đang thực sự làm việc thì giữ lại session nào không phản hồi gì quá 1h thì tắt". Chạy song song với task 020 (020 sửa `core/opencode/**`, `core/connection/**`, `connection_screen.dart` — task này **không sửa** các file đó, chỉ gọi API client sẵn có).

## Định nghĩa
- **Hoạt động** của một session = bất kỳ sự kiện SSE nào của session đó làm thay đổi nội dung/trạng thái: `message.updated`, `message.part.updated`, `message.part.delta`, `session.status`, `todo.updated`, tool chuyển trạng thái, v.v. (không tính `session.updated` chỉ đổi tiêu đề/thời gian). Khi app (re)connect, lấy mốc từ snapshot: thời điểm cập nhật cuối của message/part mới nhất của session.
- **Lane treo** = trạng thái đang chạy (`busy`/`retry`) **và** không có hoạt động nào trong **≥ 60 phút** (ngưỡng chỉnh được trong Cài đặt: 15/30/60/120 phút, mặc định 60; có công tắc tắt tính năng).
- **Không bao giờ** coi là treo: lane đang chờ người dùng (câu hỏi/xin quyền đang mở), lane rảnh/idle, session tạm, session con của một lane còn hoạt động. Một lane chạy lâu nhưng vẫn có sự kiện (tool đang stream output, text đang stream, todo cập nhật) là **đang làm việc thật** → giữ.

## Yêu cầu
1. **Tự dừng**: khi app đang kết nối một server, một bộ giám sát (một timer mỗi server, ~1 phút/lần, hủy khi ngắt kết nối) phát hiện lane treo → gọi `POST /session/{id}/abort` qua client sẵn có. Không xoá, không lưu trữ session — chỉ dừng lượt chạy. Mỗi lane chỉ tự dừng một lần cho mỗi lượt chạy.
2. **Báo cho người dùng**: một thông báo gọn "⏹ <tên lane>: đã tự dừng vì không phản hồi 60 phút" (đi qua bộ chống trùng hiện có, loại mới `stale` mặc định bật); trong chat của lane chèn một dòng hệ thống tương tự.
3. **Hiển thị trước khi dừng**: trong danh sách session và tiêu đề chat, lane không có hoạt động ≥ 15 phút khi đang chạy hiện nhãn vàng "Không phản hồi 23 phút" (cập nhật theo phút).
4. **Dừng thủ công hàng loạt**: tab Chat có hành động "Dừng các lane không phản hồi (N)" khi N > 0, xác nhận một lần rồi abort tất cả lane đang có nhãn trên.
5. Cài đặt → mục "Lane treo": công tắc tự dừng (mặc định bật), ngưỡng (mặc định 60 phút).

## Phạm vi file
`app/lib/features/lanes/**`, `app/lib/features/chat/**` (chỉ dòng hệ thống + nhãn tiêu đề), `app/lib/features/settings/**`, `app/lib/core/notify/**` (chỉ thêm loại `stale`), test tương ứng.

## Kiểm thử (dùng đồng hồ giả, không chờ thật)
- busy + không sự kiện 61 phút → abort đúng 1 lần, 1 thông báo, 1 dòng hệ thống.
- busy + sự kiện delta mỗi 10 phút trong 3 giờ → không abort.
- Đang chờ câu hỏi/xin quyền 5 giờ → không abort.
- Ngắt kết nối → timer dừng; reconnect → mốc lấy từ snapshot, không abort nhầm lane vừa có hoạt động.
- Tắt tính năng → không abort; nhãn vẫn hiện.
- Không test chờ vô hạn.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công.
