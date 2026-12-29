---
id: "199"
title: "Tự phục hồi rc-bridge và danh sách phiên sau gián đoạn SSH"
phase: 6
depends: ["153"]
---

## Bối cảnh

Build 4: HP báo cả hai đường im 30 giây gần như đồng thời lúc 08:14, rồi giữ lại cả hai socket cũ sau ~143 ms. Chat báo lỗi bridge/0 phiên dù SSH vẫn sẵn sàng; bridge HP 1.6.2 vẫn nghe cổng 4097. Trên Mac bridge đã dừng nhưng chat OpenCode vẫn hoạt động. `bridgeTransportProvider` và `bridgeBackendsProvider` tắt tự retry; đường cũ hồi phục không làm provider lỗi chạy lại. Đây là nguyên nhân cảnh báo có thể bám, không phải kết luận về nguyên nhân mạng im lặng.

## Phạm vi

Chỉ `app/lib/core/connection/`, `app/lib/features/lanes/`, `app/lib/core/bridge/bootstrap.dart` và `app/lib/core/bridge/models.dart` nếu cần giữ mã HTTP đã lọc khi báo lỗi mở bridge, cùng test liên quan trong `app/test/`. Không nhập thay đổi task 198, không sửa bridge daemon, tài nguyên iOS, logic xác thực/host key hay script điều phối.

## Yêu cầu và nghiệm thu

1. Giữ đúng 2 SSH độc lập theo task 153 và luật 30+30 giây. Mở lại đường tải không được ngắt luồng gấp. Không gửi lại prompt/write do nhánh phục hồi mới.
2. Khi đường cũ thật sự nhận dữ liệu lại hoặc đường thay thế sẵn sàng, một bridge transport/bootstrap đã lỗi tạm thời được thử lại có kiểm soát. Không chọc lại bridge/đổi HTTP client/SSE đang hoạt động nếu chỉ đường tải phục hồi; gộp tín hiệu đồng thời của hai đường và tránh retry chồng, bão retry hay xoá provider đang mở. Giữ hành vi retry SSE hiện có. Nếu lỗi tạm thời xảy ra khi SSH ngay từ đầu vẫn ready, dùng số lần/backoff có giới hạn hoặc kiểm tra lại khi app resume, không để người dùng mắc vĩnh viễn với một lỗi trong khi cả hai socket khỏe. Không tự retry lỗi xác thực/thay host key/thiếu cấu hình, không restart daemon đang chạy chỉ vì lỗi mạng, không ghi thông tin nhạy cảm.
3. Nếu đã tải được danh sách bridge, giữ snapshot đang hiển thị lúc kiểm tra lại; không biến lỗi đọc thành danh sách rỗng/phiên đã xoá. Khi chưa từng có dữ liệu, phân biệt lỗi tải với kết quả thực sự rỗng. Xoá cảnh báo sau khi lần kiểm tra/tải lại thành công; lỗi thật vẫn báo rõ là bridge/danh sách, không nói toàn server đã rớt nếu SSH vẫn ready. Native OpenCode và phiên chat đang hoạt động không bị xáo trộn.
4. Thêm test hồi quy bằng fake: lần mở bridge lỗi transport → đường cũ hồi phục và/hoặc thay thế → tự tải lại thành công không cần bấm ↻; cả hai đường hồi phục sát nhau chỉ tạo một lần mở lại; bridge khỏe + đường tải đổi không dựng lại bridge/SSE; lỗi cố định không tạo vòng lặp; snapshot danh sách không mất trong lúc hồi phục. Ghi rõ test nào kiểm từng hành vi và giới hạn chưa thử trên iPhone.
5. Chạy analyze, test liên quan và verify theo AGENTS.md. Nếu gate đỏ do baseline, ghi rõ và đối chiếu trên mã gốc; không sửa ngoài phạm vi để làm xanh.
