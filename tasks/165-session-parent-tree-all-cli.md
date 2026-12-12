---
id: "165"
title: Hiện cây phiên cha–con cho mọi CLI và giữ leader khi còn task hoạt động
phase: 5
depends: ["162"]
---

## Mục tiêu

Cây phiên của một server hiển thị quan hệ cha–con giữa OpenCode, Claude, Codex và Antigravity. Người dùng thấy đúng leader và các phiên task đang hoạt động, kể cả khi cha và con dùng CLI khác nhau hoặc người dùng khởi chạy workflow từ terminal.

## Đã xác minh trên HP

- Trong dự án `spamkt`, phiên OpenCode S15 `…3K4m2GF1` đã archive lúc 11:48:24. Một phiên OpenCode cũ hơn trong cùng thư mục sprint cũng đã archive. Phiên OpenCode S15-22 `…Klz0HNFb` vẫn hoạt động, có tiến trình `opencode run` trong thư mục task và cập nhật sau thời điểm leader bị archive.
- S15-22 chạy qua wrapper tách tiến trình. Native OpenCode không có `parent_id` hay `metadata.rcParent`, và ledger bridge chưa có node, cạnh hoặc lease cho phiên đó. Ledger biết các node leader đã đóng nhưng không có cạnh nối chúng tới S15-22. Chưa xác định thao tác nào đã archive leader.
- HP đồng thời có leader Claude của S15 trong dự án `wcrm`. Đây là đối chứng cho yêu cầu phân biệt dự án. Trùng mã S15 chưa đủ để nối các phiên thuộc hai dự án khác nhau.
- `Bridge._note_session` và phân nhóm task về sprint leader hiện giới hạn theo Claude. OpenCode lấy phiên qua đường API native. Reducer chỉ lấy `treeParentId` từ `AccountSession`, còn màn danh sách quyết định sử dụng trường này theo capability của backend. Vì vậy backend hỗ trợ lưu cạnh chưa đủ để cây hiển thị khi phiên được đọc từ nhiều đường khác nhau.

## Phạm vi

- `bridge/rc_bridge.py` và mã hook hoặc wrapper lưu quan hệ phiên nếu cần thay đổi nguồn ghi cạnh.
- `app/lib/core/agents/`, `app/lib/core/bridge/`, `app/lib/core/opencode/`, `app/lib/features/lanes/` và test trực tiếp liên quan. Giữ cấu trúc UI cây phiên đang có.

## Yêu cầu chi tiết

1. Chuẩn hoá danh tính theo server, backend và ID phiên. Thu thập quan hệ từ native `parent_id`, `metadata.rcParent`, ledger, hook hoặc wrapper đã xác minh. Tách quan hệ mở phiên thật khỏi quan hệ phân nhóm để hiển thị. Giữ cạnh cha–con qua reconnect, làm mới, phân trang và cập nhật sự kiện. Resume, fork hay compact áp dụng quy tắc lineage hiện có.
2. Hiển thị cây theo cùng một quy tắc cho cả bốn CLI ở danh sách phiên theo server và danh sách tổng. Hỗ trợ cha Claude với con OpenCode, cha OpenCode với con Claude, cùng backend và mọi cặp khác đã xác minh. Phiên chưa rõ cha tiếp tục có một vị trí truy cập độc lập cho đến khi có đủ dữ liệu. Không gắn cây xuyên server hoặc xuyên dự án chỉ vì trùng tiêu đề.
3. Với workflow tách tiến trình như S15-22, thu cạnh từ nơi biết người mở hoặc nguồn liên kết của workflow. Khi dữ liệu cũ thiếu cạnh, có thể phân nhóm hiển thị theo project và sprint nếu xác định được leader đại diện duy nhất từ dữ liệu đã kiểm chứng. Nếu có nhiều leader hợp lý, giữ các phiên nhìn thấy được và tránh ghi suy đoán vào ledger. Giữ nguyên phân biệt giữa phiên task người dùng có thể mở và worker nội bộ đã có thẻ tiến trình.
4. Leader có con hoặc cháu đang chạy hay chờ duyệt phải còn nhìn thấy trong cây, kể cả khi bản thân leader đã idle hoặc từng bị archive tự động. Giữ trạng thái archive thủ công và cho hiện nút cha làm ngữ cảnh nếu cần. Quy tắc archive tự động phải xét hậu duệ xuyên CLI để tránh lặp lại lỗi. Khi các hậu duệ kết thúc, hành vi fold, archive và hiển thị trở lại theo quy tắc hiện hành.

## Tiêu chí nghiệm thu

- Tái hiện fixture HP gồm leader OpenCode S15 đã archive và OpenCode S15-22 đang chạy qua wrapper tách nhánh. Sau sửa, S15-22 mở được, leader của `spamkt` nhìn thấy được, và leader Claude S15 của `wcrm` vẫn thuộc cây riêng. Trạng thái có hoặc thiếu bằng chứng về cha phải thể hiện đúng trong kết quả.
- Test ma trận cha–con của OpenCode, Claude, Codex và Antigravity cho mọi cặp backend có cạnh hợp lệ, cả cùng backend và khác backend. Test nêu rõ hai chiều Claude ↔ OpenCode và cháu qua ba CLI. Nhãn CLI, trạng thái và hành động mở phiên khớp đúng node.
- Test leader idle hoặc archived có con active hoặc waiting, con tới trước cha qua sự kiện, cha ở trang khác, reconnect mất một phần metadata, và hai sprint trùng mã ở dự án khác nhau. Không tạo vòng lặp, không nhân đôi phiên và không ẩn phiên task vì thiếu quan hệ.
- Kiểm tra trực tiếp S15 trên HP sau khi triển khai được phép. Đối chiếu danh sách tổng, danh sách theo server và trạng thái archive khi có hậu duệ đang làm việc.

## Ngoài phạm vi

Thiết kế lại giao diện cây phiên, thay thế sổ quan hệ, và tự khôi phục hàng loạt mọi phiên đã archive.
