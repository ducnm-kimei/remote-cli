---
id: "058"
title: Chat giật lag và hay "Đang kết nối lại" — đo rồi đưa SSH/SSE ra khỏi main isolate, bớt rebuild khi stream dày
phase: 6
depends: ["036", "051"]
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

## Yêu cầu
1. **Đo trước** (`app/test/perf/**` hoặc integration test, profile mode): fake SSH/SSE phát ~50 sự kiện/giây trong 30s vào một chat có 200 tin; ghi số frame > 16ms, frame tệ nhất, số lần rebuild transcript, CPU main isolate dành cho decrypt/parse. Lưu bảng trước/sau.
2. **Giảm rebuild khi stream**: gộp (coalesce) sự kiện SSE theo khung ~100ms trước khi cập nhật state; chỉ dựng lại item tin nhắn thay đổi (key theo message/part id), không dựng lại cả danh sách; bỏ cập nhật state khi dữ liệu không đổi.
3. **Nếu số đo cho thấy SSH/crypto là thủ phạm chính**: chạy `SSHClient` + local forward trong một isolate riêng (`Isolate.spawn`), main isolate giao tiếp bằng cổng loopback/`SendPort`; không đổi API `SshManager` phía trên. Nếu số đo không cho thấy, **không làm**, chỉ báo cáo số liệu.
4. **Một thông báo mất kết nối duy nhất**: khi banner "Đang kết nối lại…" đang hiện thì ẩn khối "Mất kết nối server…" (hoặc gộp vào banner). Nội dung theo backend của session (opencode/Claude/Antigravity), chỉ nhắc "có thể đang chờ bạn duyệt quyền" khi thực sự có yêu cầu quyền chưa trả lời hoặc auto-approve đang tắt.
5. **Khôi phục nhanh**: khi app quay lại foreground (`AppLifecycleState.resumed`) hoặc đổi mạng (connectivity), kiểm tra tunnel ngay (một request `/global/health` timeout ~3s) và nếu hỏng thì reconnect tức thì thay vì chờ keepalive/backoff. Ghi log lý do mỗi lần reconnect (resume / network / keepalive timeout / EOF) để lần sau biết nguyên nhân thật.
6. Không đổi hành vi chức năng, không đổi bảo mật SSH (host key TOFU, keepalive có hạn), mọi test cũ xanh.

## Phạm vi file
`app/lib/features/chat/**` (controller, chat_screen, transcript widget), `app/lib/core/ssh/**`, `app/lib/core/opencode/**` (SSE), `app/lib/core/connection/**`, test tương ứng và `app/test/perf/**`. Không đụng logic tự duyệt (task 051).

## Kiểm thử
- Perf: bảng trước/sau như yêu cầu 1; sau sửa, số frame > 16ms giảm rõ rệt (ghi mục tiêu thực đo, không đặt số tuỳ ý).
- Controller: 500 sự kiện SSE trong 1s → số lần emit state bị giới hạn theo khung gộp; trạng thái cuối đúng.
- Widget: mất kết nối khi đang reconnect chỉ hiện đúng một thông báo; session opencode không nhắc "Claude".
- Lifecycle: resumed + tunnel chết → reconnect ngay không chờ backoff; tunnel còn sống → không reconnect.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo số đo trước/sau, kết luận có/không cần isolate cho SSH, và nguyên nhân mất kết nối đã log được.
