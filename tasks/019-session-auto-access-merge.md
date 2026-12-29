---
id: "019"
title: Hai nút Auto access và Auto merge theo từng session (lưu trên app, dùng cho mọi CLI)
phase: 5
depends: ["017", "018", "031"]
---
## Mục tiêu
Trong từng session chat, hai nút bật/tắt **Auto access** và **Auto merge**. Quyết định được **lưu trên app**; khi bất kỳ CLI nào (opencode, Claude Code, Antigravity) hỏi quyền trong session đó và chế độ tương ứng đang bật, app **tự trả lời** thay người dùng. Hai nút độc lập, mặc định tắt. Không cài gì lên server, không restart server/bridge, không cần Node.

## Quyết định thiết kế (người dùng 2026-12-06)
Làm đơn giản: chính sách nằm trong app, áp dụng ở lớp xử lý yêu cầu quyền chung (`permission.asked` / snapshot quyền đang chờ → `replyPermission`), dùng được cho mọi backend qua `MultiAgentClient`. **Bỏ hướng cũ** (plugin policy phía server, `server/session-policy/**`, bootstrap upload runtime qua SSH, asset `policy_runtime/`): không dùng, không để lại code chết. Hướng cũ còn lưu tại nhánh `task/019` nếu cần tham khảo; làm lại từ `main` mới.

Giới hạn đã chấp nhận: chỉ tự duyệt khi app đang chạy và kết nối; lúc app ở nền, yêu cầu chờ tới khi app mở lại (ghi rõ cho người dùng trong chú thích của nút). Không làm phía bridge/server trong task này.

## Yêu cầu
1. **Hai nút** "Auto access", "Auto merge" trong màn chat (thanh điều khiển/bảng thao tác hiện có, không làm lại bố cục). Hiện rõ bật/tắt; có chú thích ngắn "Chỉ tự duyệt khi app đang mở". Hoạt động cho mọi backend có `capabilities.permissions`; backend không hỗ trợ quyền thì ẩn/disable kèm lý do.
2. **Lưu theo `serverId` + `backend` + `sessionId`** (storage cục bộ của app, bền qua khởi động lại). Session mới/fork/handoff mặc định tắt, không thừa hưởng. Hai server cùng session ID không lẫn.
3. **Auto access (bật)**: với yêu cầu quyền của session đó, tự trả lời **`once`** (không dùng `always` vì không thu hồi được); không tự duyệt khi có quy tắc `deny` rõ ràng từ server/CLI (chúng không phát yêu cầu), không tự trả lời câu hỏi (`question`) hay yêu cầu nhập secret/đăng nhập. Không duyệt thao tác merge khi Auto merge tắt.
4. **Auto merge (bật)**: (a) yêu cầu quyền mà lệnh/công cụ là thao tác merge thật (`git merge` không phải `merge-base`/`--merged`, `gh pr merge`, `scripts/ship.sh`, tương đương) tự trả lời `once`; (b) thêm vào hướng dẫn của lượt gửi tiếp theo một đoạn ngắn: người dùng đã đồng ý merge phần việc được giao sau khi qua kiểm tra/review, không hỏi lại "có merge không?"; tắt thì bỏ đoạn đó. Bật nút không tự khởi động merge nào. Auto merge không duyệt quyền access chung.
5. **Bốn tổ hợp** (tắt/tắt, bật/tắt, tắt/bật, bật/bật) hoạt động đúng như mô tả trên.
6. **Tự trả lời an toàn**: mỗi yêu cầu (`id` đã `scoped` theo backend/server) chỉ trả lời một lần dù nhận lại qua SSE, snapshot hay reconnect; yêu cầu đang chờ khi vừa bật cũng được xử lý một lần; không trả lời nhầm session/server; lỗi trả lời → giữ thẻ xin quyền để người dùng duyệt tay (không nuốt lỗi). Không hiện thông báo "chờ duyệt"/badge cho yêu cầu đã tự xử lý; thẻ không nháy lên rồi biến mất gây rối — hiện một dòng nhỏ trong timeline "Đã tự duyệt: <tên công cụ/lệnh rút gọn>" để người dùng biết (không log input của công cụ).
7. Không đổi dependency, không đổi cấu hình quyền toàn cục của người dùng, không đụng bridge/server.

## Phạm vi file
`app/lib/features/chat/**`, `app/lib/core/storage/**` (lưu cờ), `app/lib/core/agents/**` (chỉ chỗ gửi trả lời quyền dùng chung nếu cần), `app/lib/core/notify/**` (chỉ để bỏ thông báo cho yêu cầu đã tự xử lý), test tương ứng. Làm trên `main` mới (sau 037/038); tránh đụng phần composer/ảnh của 038 và phần mất-kết-nối của 040 ngoài chỗ chung cần thiết.

## Kiểm thử
- Unit: bộ phân loại lệnh merge (đúng cho `git merge x`, `gh pr merge 12`, `scripts/ship.sh 019`; sai cho `git merge-base`, `git branch --merged`, chuỗi chỉ chứa chữ "merge").
- Controller/reducer: bốn tổ hợp trên backend giả opencode/Claude/Antigravity; trả lời `once` đúng id đã scoped; không trả lời hai lần khi SSE lặp/snapshot/reconnect; yêu cầu đang chờ khi bật được xử lý một lần; lỗi trả lời giữ thẻ; câu hỏi (`question`) không bị tự duyệt.
- Lưu trữ: theo `serverId`+`backend`+`sessionId`, bền qua khởi động lại, session mới/fork tắt.
- Widget: hai nút độc lập, mặc định tắt, chú thích; dòng "Đã tự duyệt"; backend không hỗ trợ quyền thì disable.
- Prompt: Auto merge bật thì lượt gửi có đoạn hướng dẫn, tắt thì không; text-only và ảnh (038) không bị hỏng.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo nêu rõ giới hạn "chỉ khi app mở".

## Ngoài phạm vi
- Thực thi chính sách phía server/bridge khi app đóng (có thể làm task sau).
- Tự cấp quyền toàn app/toàn server; bỏ cổng kiểm tra/review của project; tự trả lời câu hỏi sản phẩm.
