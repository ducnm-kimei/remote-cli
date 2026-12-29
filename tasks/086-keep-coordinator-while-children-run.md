---
id: "086"
title: Không lưu trữ phiên điều phối khi các phiên nó mở còn đang chạy (mọi CLI)
phase: 6
depends: ["085"]
---
## Yêu cầu người dùng (2026-12-07)
Phiên điều phối/cha mở các phiên khác mà các phiên đó còn chạy thì không được đóng. Áp dụng cho tất cả CLI.

## Yêu cầu
1. Áp dụng cho **mọi** đường đóng/lưu trữ tự động: quy tắc im 5 phút (bridge và OpenCode 085), hoàn tất (069), dọn hàng loạt, lưu trữ nguồn sau bàn giao (trừ khi đích chính là phiên con tiếp quản).
2. "Còn chạy" gồm busy/retry, đang chờ quyền/câu hỏi, tiến trình headless còn sống; xét cả cháu. Mọi con đã dừng thì phiên cha tính lại 5 phút từ lúc đó.
3. Quan hệ cha–con phải gồm cả phiên mở bằng lệnh (`opencode run`, `claude -p`, `agy`, `scripts/oc-task.sh`, kể cả qua nohup), cả khi khác CLI; không chỉ `parentID` gốc của OpenCode hay agent con của Claude. Khảo sát bằng chứng thật (parentID, cây tiến trình, biến môi trường id phiên, metadata job). Nếu cần, script giao việc ghi quan hệ cha–con ra metadata bền để bridge/app đọc. Không đoán theo tiêu đề hay thời gian.
4. Quan hệ bền qua restart app/bridge. Biết là cha nhưng không đọc được trạng thái con thì giữ phiên.
5. Không chặn người dùng lưu trữ thủ công.

## Phạm vi
`bridge/**` (`archive_protected`, `completion_protected`, nhận diện quan hệ), `app/lib/features/lanes/**`, `scripts/` chỉ phần ghi quan hệ, test, `docs/multi-cli/SESSION_COMPLETION.md`.

## Kiểm thử
Cha im quá 5 phút + con đang chạy → giữ; con xong → lưu trữ sau 5 phút; cháu; khác CLI (OpenCode cha–Claude con và ngược lại); con mở qua nohup; restart; lưu trữ thủ công vẫn được.

## Tiêu chí nghiệm thu
`scripts/verify.sh` xanh; `flutter build ios --simulator --debug` thành công. Báo cáo nêu rõ trường hợp nào không nhận diện được quan hệ.

## Khảo sát và thiết kế đề xuất (2026-12-07, OpenCode 1.19.6)
- `POST /session` nhận `parentID`, `metadata`; `PATCH /session/{id}` nhận `metadata`. **Không dùng `parentID`** cho worker: app coi đó là agent con và ẩn khỏi danh sách (`lane_reducer.dart`, `childSessionIds`). Dùng `metadata.rcParent = {backend, id}`.
- Id phiên cha: Claude có biến môi trường `CLAUDE_CODE_SESSION_ID` (đã thấy). OpenCode có hook plugin `shell.env` nhận `sessionID` → plugin trong `.opencode/` export `RC_PARENT=opencode:<id>` (chưa chạy thử; cần kiểm tra plugin nạp được trên server chung, kể cả có phải restart). Antigravity: chưa xác minh biến nào.
- Env được giữ qua `nohup`, còn cây tiến trình (`parentSessionId` hiện có trong bridge) thì đứt; giữ cây tiến trình làm dự phòng.
- Script giao việc ghi `~/.local/state/remote-cli/links/<child>.json` (0600): parent, child, pid của wrapper, thời điểm. PID còn sống = con còn chạy (kể cả lúc verify); kiểm tra thời điểm khởi động tiến trình để tránh PID tái dùng.
- Bridge đọc links: bảo vệ cha Claude/agy, trả `parentSessionId` cho con. App đọc `metadata.rcParent` và `parentSessionId` để bảo vệ cha OpenCode.
- Trước khi làm: thử nghiệm xác nhận hook `shell.env` và PATCH metadata (v1 và v2).

## Chốt của người dùng (2026-12-07): cây chung, đóng từ dưới lên
Mục này thay các chỗ khác nếu mâu thuẫn.
- Không CLI nào mặc định là cha hay con. Claude có thể mở Claude, OpenCode mở Claude, v.v. Chỉ ghi "session nào mở session nào": cạnh `{opener: {backend,id}, opened: {backend,id}}`, một phiên có nhiều phiên con, nhiều tầng. Một sổ quan hệ chung, không logic riêng theo cặp CLI.
- Đóng tự động theo thứ tự từ lá lên gốc: phiên chỉ đủ điều kiện khi **mọi phiên nó mở đã được đóng/lưu trữ** (không chỉ idle), rồi bản thân im đủ 5 phút tính từ lúc con cuối cùng đóng.
- Con còn bị giữ (đang chạy, chờ quyền, ghim, đang xem) thì mọi tổ tiên cũng được giữ. Con đã bị xoá tính là đã đóng; không đọc được trạng thái thì giữ cha.
- Chỉ phiên được mở mới nhận cạnh; resume phiên cũ không đổi người mở. Chặn chu trình. Người dùng vẫn lưu trữ thủ công được.
- Ghi cạnh cho mọi đường mở: script giao việc, lệnh CLI chạy trực tiếp trong một phiên (`claude -p`, `opencode run`, `agy`), agent con gốc của từng CLI. Id phiên con lấy từ chính CLI (vd. output JSON, `--session-id`), không đoán.
- Test: chuỗi 3 tầng trộn CLI, cùng CLI, nhiều con, đóng đúng thứ tự.

## Kết quả thử thật (2026-12-07, claude 2.1.337, opencode 1.19.6, agy 1.5.25)
- `claude -p --session-id <uuid>` dùng đúng uuid; shell của nó có `CLAUDE_CODE_SESSION_ID` đúng, còn qua nohup (ppid=1, cây tiến trình đứt).
- OpenCode: plugin `.opencode/plugins/` hook `shell.env` đặt được `RC_OPENER=opencode:<ses>` (server riêng cổng 4599, `run --attach`), còn qua nohup. `metadata` ghi qua POST/PATCH và còn sau khi chạy (API v1). Server chung chưa nạp thử; v2 chưa thử.
- Lồng nhau: Claude con của môi trường có `RC_OPENER=opencode:...` thấy **cả** biến cũ đó lẫn `CLAUDE_CODE_SESSION_ID` của chính nó. Không được tin `RC_OPENER` kế thừa: mỗi CLI phải tự đặt/ghi đè id của mình (Claude ưu tiên `CLAUDE_CODE_SESSION_ID`; server OpenCode khởi động từ shell Claude có thể mang biến Claude cũ).
- Antigravity: **không thử được**, `agy -p` báo tài khoản không đủ điều kiện (Eligibility check failed).

## Lưu ý khi thực hiện
- 085 đã merge. **Không khởi động lại hay đổi cấu hình server OpenCode chung (cổng 4096), bridge đang chạy (4097) hoặc shell/config thật của người dùng**; thử trên server riêng cổng khác, HOME tạm, dọn đúng PID mình tạo.
- Chạy verify/build ở nền có log; timeout công cụ 120 giây không đủ.
