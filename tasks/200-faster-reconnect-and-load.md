---
id: "200"
title: "Nối lại và tải danh sách session nhanh hơn"
phase: 6
depends: []
---
## Bối cảnh
iPhone nối tới server qua DERP (50–190 ms, có lúc một request mất 4 s). Đo ngày 25/12 trên HP: mở lại app lúc 16:52:15, lệnh SSH đầu tiên 16:52:25, request đầu tiên tới bridge 16:52:43, danh sách về 16:52:55–16:53:07. App dò từng CLI lần lượt, `POST/GET /session-links` trả ~2 MB không nén. Banner đỏ "luồng sự kiện bị gián đoạn / không tải được danh sách" hiện ngay khi còn đang nối.

Nhánh này đã cherry-pick task 199 (`c1d8be1`); `app/test/core/bridge/bootstrap_test.dart` đang xung đột với `main`.

## Phạm vi
`app/lib/**`, `app/test/**`, `app/assets/rc_bridge.gz`, `bridge/**`.
**Không** thêm lại định vị, `UIBackgroundModes` mới hay bất kỳ cơ chế giữ app chạy nền nào. Không đổi host key/xác thực, không đổi số liệu keepalive 30+30 giây.

## Yêu cầu
1. Giải quyết xung đột cherry-pick, giữ test của cả hai phía.
2. Bridge: `respond()` nén gzip khi request có `Accept-Encoding: gzip` và thân ≥ 1 KiB (đặt `Content-Encoding`, `Content-Length` đúng, `Vary: Accept-Encoding`). Không đổi SSE/stream; client không gửi header (curl trong lệnh bootstrap) nhận như cũ. Kiểm tra mọi client app đọc đúng thân nén (kể cả đường hầm/replay). Log `response_bytes` là số byte thật gửi đi. `VERSION` = `1.6.4`, cập nhật test phụ thuộc, đóng gói lại `app/assets/rc_bridge.gz` bằng `gzip -n -9`.
3. App: dò/chuẩn bị các CLI đã bật chạy song song (lỗi một CLI không chặn CLI khác). Khi nối lại cùng server trong cùng phiên app, dùng lại kết quả dò thành công lần trước thay vì dò lại; nếu mở bằng kết quả cũ thất bại thì dò lại một lần.
4. App: các probe kiểm tra sau khi resume (`_isTunnelResponsive`) chạy song song, một probe đạt là đủ, không cộng dồn 3 s mỗi probe.
5. App: trong 10 giây đầu sau khi resume hoặc khi đang nối lại, hiện một dòng trung tính "Đang nối lại…" thay cho các lỗi tạm thời (luồng sự kiện, không tải được danh sách); giữ danh sách đang có. Lỗi còn lại sau đó, và lỗi xác thực/cấu hình, hiện như cũ.
6. App: "Lịch sử kết nối lại" ghi thêm mỗi dòng app đang ở trước hay nền, và ghi sự kiện app resume (kèm thời gian đã ở nền) và nối lại toàn bộ server (kèm lý do). Không ghi dữ liệu nhạy cảm. Hiển thị giờ theo múi giờ máy.

## Nghiệm thu
1. Test bridge: có/không `Accept-Encoding`, thân nhỏ, SSE không nén.
2. Test app: dò song song; nối lại không dò lại; probe song song; banner không hiện trong cửa sổ nối lại và hiện sau đó.
3. `flutter analyze` sạch; chạy test liên quan. Baseline đang đỏ sẵn (vài golden/layout test Flutter, ~49 test Python): không sửa, chỉ ghi rõ và không thêm lỗi mới. Test Python dùng HOME tạm, không đụng `~/.local/state/remote-cli`, không chiếm cổng 4097.
4. Chỉ format file bạn sửa. Không commit thư mục tạm của test.
