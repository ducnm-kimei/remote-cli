---
id: "058"
title: Chat giật lag — gộp sự kiện stream, chỉ vẽ lại khối markdown cuối, thôi tải lại lịch sử mỗi 5 giây
phase: 6
depends: ["051", "077", "080"]
---
## Bối cảnh (người dùng 2026-12-06 16:24, iPhone, bản release)
Session opencode "cook2-S8-16 (tiếp 1)", agent đang chạy (nút dừng hiện). Người dùng nói đây là tình trạng gặp **thường xuyên**, app hay giật và nghi do phải giữ SSH liên tục. Ảnh cho thấy:
- Banner hồng "Đang kết nối lại… (lần 1)" **và** khối "Mất kết nối server — có thể Claude đang chờ bạn duyệt quyền" cùng lúc: hai thông báo trùng nhau, và chữ "Claude" sai vì đây là session opencode (`chat_screen.dart` ~dòng 995, hardcode).
- Hơn 10 dòng "Đã tự duyệt: external_directory" (đã có task 051 xử lý, không làm lại ở đây).
- Nghi vấn mất kết nối: iOS treo socket khi app nền/đổi mạng; keepalive 15s (`dartssh_connector.dart`) chỉ phát hiện chậm, không khôi phục nhanh.

Nghi vấn giật (cần đo, không đoán) — task 036 mới xử lý lúc *đang kết nối*, chưa xử lý lúc *đang chạy ổn định*:
- dartssh2 thuần Dart: mã hoá/giải mã mọi byte SSE + HTTP qua tunnel trên main isolate; stream dày (agent chạy nhiều tool) cạnh tranh với khung hình UI.
- Mỗi sự kiện SSE `message.part.updated` có thể dựng lại cả transcript (`chat_controller.dart` `_withAutomation`/`revision + 1`).
- Parse JSON từng sự kiện và sync lại state trên main isolate.

## Kết quả điều tra (2026-12-07)
- Chat 200 tin, thời gian mỗi lần cập nhật tin đang stream (debug, Mac — chỉ tin xu hướng): ~300 ký tự 10 ms; ~2.000 ký tự 22 ms (markdown 71 ms); ~5–6.000 ký tự 51 ms (markdown 223 ms, p95 1,7s). Số tin cũ gần như không ảnh hưởng.
- `chat_controller.dart` `_startPolling` gọi `refresh()` (tải cả trang lịch sử) mỗi 5s khi bận/đang chờ, kể cả khi SSE khoẻ.
- Phần cipher SSH → task 080; phần đóng SSH/thông báo mất kết nối → task 077. Không làm lại ở đây.

## Yêu cầu
1. Đo trước và sau (`app/test/perf/**`): cùng kịch bản ở trên, ghi bảng; đo một lần, không gây tải nhân tạo kéo dài.
2. Gộp (coalesce) sự kiện SSE theo khung ~100 ms trước khi cập nhật state; bỏ cập nhật không đổi gì.
3. Chia markdown của tin đang stream thành khối, chỉ dựng lại khối cuối (giữ đúng với code fence, danh sách, bảng chưa đóng); chỉ dựng lại item tin thay đổi. Cần cả 2 và 3.
4. (Đã chuyển sang task 077 mục 11 — không làm lại.) Trước đây: Không tải lại cả trang lịch sử mỗi 5s khi SSE đang khoẻ; chỉ tải khi SSE mở lại, phát hiện lỡ sự kiện, hoặc SSE im lặng quá ngưỡng trong lúc bận. Vẫn không được mất yêu cầu quyền/câu hỏi đang chờ.
5. Isolate riêng cho SSH: **chưa làm**; ghi đề xuất sau khi đo lại trên iPhone.
6. Không đổi hành vi chức năng; không đụng logic tự duyệt (051).

## Phạm vi file
`app/lib/features/chat/**`, `app/lib/core/opencode/**` (SSE), test tương ứng và `app/test/perf/**`.

## Kiểm thử
- 500 sự kiện SSE trong 1s → số lần emit bị giới hạn theo khung gộp; trạng thái cuối đúng.
- Markdown chia khối render giống hệt render nguyên khối (code fence/danh sách/bảng dở dang).
- SSE khoẻ → không có request lịch sử định kỳ; SSE rớt/im lặng → có tải bù; quyền đang chờ vẫn hiện.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo số đo trước/sau; ghi rõ phần chưa đo trên iPhone.
