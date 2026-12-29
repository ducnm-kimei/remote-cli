---
id: "175"
title: Kiểm tra cây phiên chỉ truyền nhánh liên quan, không truyền toàn bộ quan hệ
phase: 6
depends: []
---

## Mục tiêu

Mỗi lượt `SessionTreeGuard._allows` hiện tải toàn bộ quan hệ (`GET /session-links`) rồi gửi ngược toàn bộ cache lên `POST /session-links/check`. Chỉ truyền phần thuộc nhánh của phiên đang xét, **không đổi quyết định đóng/giữ phiên**.

Số đo trên server thật (2026-12-14): 9281 quan hệ (~2 MB mỗi chiều, đi qua relay, ~1,85 GB trong một ngày); cây có trung vị 4 con cháu, p90 là 9, lớn nhất 311. 9240 quan hệ là của Claude (bridge tự biết), 41 của OpenCode. Riêng HP còn thấy `ListenOverflows/ListenDrops` = 3703 trong khi bridge listen với backlog 5.

## Yêu cầu chi tiết

1. Bridge: `GET /session-links?backend=<b>&id=<id>` trả `{edges, nodes, degraded, scoped: true}`:
   - `nodes`: mọi phiên thuộc nhánh của phiên được hỏi, **duyệt cùng cách với `SessionLinks.check`** (tính cả `lineage`: mọi member của một node và con đã được thay bằng bản mới nhất), cộng chuỗi opener đi lên của phiên gốc (để app còn phát hiện chu trình / đổi người mở).
   - `edges`: các cạnh thô trong ledger nối những node đó.
   - `degraded`: giữ đúng nghĩa và giá trị như snapshot đầy đủ.
   - Gọi không có tham số giữ nguyên hành vi cũ (app cũ). Tham số thiếu một nửa hoặc không hợp lệ → 400, không trả toàn bộ.
   - Truy vấn theo nhánh không được quét hết bảng `edges` vào bộ nhớ.
2. App, `session_tree_guard.dart`: `_allows` gọi bản theo nhánh với phiên gốc.
   - Bridge cũ bỏ qua tham số và trả toàn bộ (không có `scoped`): app vẫn chạy đúng.
   - Body `/session-links/check`: `edges` chỉ gồm cạnh (từ cache đã gộp) có opener thuộc nhánh, tính bao đóng bắt đầu từ phiên gốc và `nodes` bridge trả về, lặp tới khi không thêm được. Cạnh chỉ app biết (con gốc của OpenCode, `rcParent`) trong nhánh **phải vẫn được gửi**. Gồm cả cạnh liên quan `takeover`.
   - `states` và `protections` giữ như hiện tại.
3. App, `RcBridgeClient.isDirectSessionChild`: dùng truy vấn theo nhánh của `opener`; vẫn chạy với bridge cũ.
4. Cache `ui.session-tree.v1.*` giữ định dạng cũ, không xoá mục nào. Không xoá/dọn dữ liệu nào trong ledger.
5. Fail-closed như cũ: lỗi đọc, `degraded`, chu trình, đổi người mở → không đóng phiên.
6. Bridge: `BridgeHTTPServer.request_queue_size = 128`. Giữ nguyên các semaphore giới hạn kết nối.
7. Cây phiên hiển thị trên app (đi qua `/session-links/tree`) không đổi. Nếu phát hiện UI nào đang dựa vào việc `onParents` nhận toàn bộ cạnh của server, giữ hành vi đó đúng và ghi trong báo cáo.

## Phạm vi file

`bridge/rc_bridge.py`, `bridge/tests/`, `app/lib/features/lanes/session_tree_guard.dart`, `app/lib/core/bridge/rc_bridge_client.dart`, `app/test/`, `docs/`. Không sửa `scripts/`, `VERSION`, bootstrap, dependency.

## Tiêu chí nghiệm thu

1. Test bridge: với ledger nhiều cây không liên quan, truy vấn theo nhánh chỉ trả nhánh đó; có ca `lineage`/handoff, chuỗi opener đi lên, phiên không có quan hệ, tham số sai.
2. Test so sánh: cùng một ledger, kết quả `check` khi app gửi toàn bộ và khi gửi theo nhánh là như nhau (có ca con đang chạy, con chưa archive, con gốc OpenCode chỉ app biết, takeover, lineage).
3. Test app: body `check` không chứa cạnh của cây khác; chứa đủ cạnh trong nhánh; bridge cũ (không `scoped`) cho cùng quyết định; `degraded`/lỗi → không đóng.
4. Test `request_queue_size`.
5. Báo cáo: kích thước request/response trước và sau với fixture ~9000 cạnh, và phần chưa thử trên máy thật.

## Ngoài phạm vi

Dọn dữ liệu quan hệ cũ, gzip, `/session-links/tree`, `/session-links/protect`, hàng đợi `_tail` của guard, deploy/restart bridge thật.
