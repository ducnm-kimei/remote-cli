---
id: "134"
title: Chỉ dựng rcc attach cho phiên leader; phiên task chỉ gắn khi người dùng yêu cầu
phase: 1
depends: ["133"]
---
## Quyết định của người dùng
Chỉ phiên leader cần `rcc`. Leader chỉ mở thêm một tầng (phiên task) rồi đóng phiên đó và mở phiên khác, nên phiên task không cần điều khiển và tốn RAM (~130 MB mỗi attach, đã đo).

## Nhận diện (theo quy ước workflow của người dùng, đã kiểm trên server thật)
- **Leader**: thư mục làm việc (basename của `cwd` trong registry) chỉ có mã sprint ở cuối, ví dụ `wcrm-cook2-S25`, `spamkt-cook2-s10`: khớp `(?i)-s\d+$`.
- **Task**: thư mục có hậu tố sau mã sprint, ví dụ `wcrm-cook2-S25-07`, `spamkt-cook2-s10-05`, `…-S16-09`, `…-S25-16c`: khớp `(?i)-s\d+-[^/]+$`.
- Không khớp cả hai (phiên nền không thuộc workflow này): coi là **không phải task**, nên vẫn gắn như leader.

## Yêu cầu
1. Chính sách gắn `attach`, đọc từ file cấu hình tùy chọn `~/.config/remote-cli/attach.json` (quyền 0600, không có thì dùng mặc định): `{"policy": "leaders" | "all" | "none", "leaderDirectoryPattern": "<regex>", "taskDirectoryPattern": "<regex>"}`. Mặc định `policy = "leaders"` với hai mẫu trên. Regex sai thì dùng mặc định và log một dòng. Chỉ so khớp trên basename của thư mục, không đọc nội dung phiên.
2. Với `policy = "leaders"`: tự động dựng attach (cả đường quét định kỳ của task 128/129 lẫn đường kích hoạt tức thì của task 133) **chỉ cho phiên không bị nhận diện là task**. Phiên task không bị attach tự động. Phiên task đã có attach sẵn (từ bản cũ) thì cho thoát khi attach của nó kết thúc, không dựng lại.
3. **Gắn theo yêu cầu:** thêm `POST /sessions/{id}/attach` (chỉ phiên bg có tiến trình sống, đúng tài khoản, qua cùng đường an toàn của `BackgroundAttachments`: id ngắn, `PATH`, tối đa một attach mỗi phiên) để người dùng gắn một phiên task cụ thể khi cần; trả trạng thái ngắn gọn; `DELETE` hoặc `POST .../detach` dừng attach của chính phiên đó (chỉ attach do bridge dựng; không động vào phiên hay daemon). Có capability `bgAttach` để app biết server hỗ trợ.
4. **App:** phiên `bg` chưa có terminal điều khiển được hiện nút "Gắn điều khiển" (khi server có capability); bấm thì gọi endpoint trên và cập nhật trạng thái; có xác nhận ngắn nêu rõ sẽ tốn thêm bộ nhớ. Server cũ không có capability thì không hiện nút.
5. Không đổi quy tắc an toàn: chỉ phiên có tiến trình sống, không `respawn`, không `rm`, không dừng daemon; không log nội dung.
6. Ghi vào `server/README.md` hoặc tài liệu bridge một đoạn ngắn giải thích chính sách và file cấu hình.

## Test
Bridge: thư mục `…-S25` -> attach; `…-S25-07` -> không attach tự động; thư mục không khớp -> attach; `policy=all` -> attach cả task; `policy=none` -> không attach; regex sai -> mặc định; `POST attach` cho phiên task dựng đúng một attach, gọi lại không dựng thêm; phiên chết/không tồn tại -> lỗi rõ; detach chỉ dừng attach của bridge. App: nút hiện đúng điều kiện và gọi đúng endpoint.

## Phạm vi file
bridge/rc_bridge.py, bridge/tests/*, app/lib/core/bridge/*, app/lib/features/chat/*, test tương ứng, tài liệu bridge
