---
id: "048"
title: Xác định phiên Claude/Antigravity đang chạy hay đã xong bằng tín hiệu chính thức của CLI + tự làm mới danh sách
phase: 6
depends: ["037", "042"]
---
## Bối cảnh (người dùng 2026-12-06)
"làm sao để xác định được phiên claude hay agy nào đang chạy hay đã xong việc?" và "khi terminal hoặc tôi mở claude session ở chỗ khác thì app có get để show được không?"

Hiện tại (037/042) bridge **suy luận**: `running` nếu bridge đang `busy` hoặc mtime transcript <2 phút (macOS không có `/proc` nên không kiểm tra tiến trình), `finished/stopped` đoán từ dòng cuối transcript; Antigravity hầu như luôn `idle`. Danh sách app **không tự làm mới** (chỉ khi kết nối/kéo làm mới/SSE từ lượt do bridge quản lý), nên phiên mở ở terminal không tự hiện và nội dung phiên đang chạy ở terminal không cập nhật.

Tín hiệu chính thức đã kiểm chứng trên Mac (Claude Code 2.1.337, agy 1.5.25), bridge chưa dùng:
- **Claude** `~/.claude/sessions/<pid>.json` (sổ phiên sống do Claude ghi): `pid`, `procStart`, `pidDomain`, `sessionId`, `cwd`, `kind` (interactive…), `entrypoint`, **`status`** (đã thấy `busy`), `statusUpdatedAt`, `updatedAt`, `name`. Có thêm file `<pid>.<hash>.key` (chứa `peerToken` — **bí mật, không đọc/không log**). Chỉ phiên đang sống có file; file mồ côi có thể tồn tại.
- **Claude** `~/.claude/jobs/<id>/state.json` (tác vụ nền): `state` ∈ `done|stopped|blocked|…`, `detail`, `needs` (câu đang chờ người dùng), `tempo`, `tokens`.
- **Antigravity** `agy conversations list`: cột `STATUS` = **`active`** khi đang chạy (đã quan sát với lượt chạy `sleep 25`), `idle` khi nghỉ; kèm ID, SIZE, MODIFIED, TITLE. Không có cờ JSON trong help (bảng text, cần parse chắc tay).

## Yêu cầu
1. **Bridge — nguồn trạng thái chính thức cho Claude**: mỗi lần liệt kê/đọc session, đọc `<configDir>/sessions/*.json` (mọi tài khoản của 037; bỏ qua `*.key`, KHÔNG đọc/lưu/log `peerToken`). Một bản ghi chỉ tính là **phiên sống** khi: `sessionId` khớp, tiến trình `pid` còn sống (`kill 0`) **và** `procStart` khớp thời điểm khởi động thật của pid đó (`ps -o lstart= -p`) để tránh pid tái sử dụng. Khi sống: `status` busy→`running`, idle→`idle` (nhưng đang chạy ở terminal), thêm cờ `liveOnTerminal: true` + `liveKind` (interactive/…), thay thế phỏng đoán mtime 2 phút; không sống → bỏ phỏng đoán `active` và dùng trạng thái đã kết thúc. Giữ phỏng đoán mtime làm **phương án dự phòng** chỉ khi thư mục `sessions` không tồn tại/đọc lỗi (CLI cũ). Cache theo mtime thư mục để không chậm với 10.000 transcript (ngưỡng 037).
2. **Bridge — job nền Claude**: đọc `<configDir>/jobs/*/state.json` (chỉ các khoá `state`, `detail`, `needs`, `tempo`), ghép vào session nếu liên kết được (qua `sessionId`/`linkScanPath` nếu có; không liên kết được thì bỏ qua, không đoán). `blocked`/`needs` → `state: waiting` kèm `waitingFor` (cắt ≤200 ký tự, che chuỗi giống token/URL); `done`→`finished`, `stopped`→`stopped`. Không đọc nội dung ngoài các khoá đó.
3. **Bridge — Antigravity**: chạy `agy conversations list --limit 0` (hoặc giới hạn hợp lý, timeout ngắn ≤5s, chạy ngoài khoá chung, cache ngắn ~3s) và parse cột STATUS theo vị trí cột an toàn (ID là UUID); `active`→`running`, `idle`→giữ như hiện nay. Lỗi/timeout/định dạng lạ → không thay đổi trạng thái (không báo sai). Dùng cùng `agy` binary/env như `credentials.environment("antigravity")`; không gọi khi `agy` chưa đăng nhập (tránh treo chờ OAuth — xem DESIGN: thử không đăng nhập có thể chờ OAuth). Không tốn token model.
4. **App — tự làm mới danh sách nhẹ**: khi tab Chat đang mở và app ở foreground, làm mới danh sách session (một request/backend theo 037, tận dụng cache bridge) mỗi 15 giây; dừng khi app ở nền/tab khác; backoff khi lỗi; không gây nháy/mất vị trí cuộn; không làm mới chồng lên lần đang chạy. Phiên mới mở từ terminal/Desktop hiện lên trong tối đa ~15–30 giây.
5. **App — phiên đang chạy ở terminal**: dòng session hiện "Đang chạy ở terminal" khi `liveOnTerminal`; khi mở chat của phiên đó, hiện banner "Phiên đang chạy ở terminal — chỉ xem" và **đọc lại lịch sử định kỳ 3–5 giây** (chỉ khi phiên còn `running`/live) để thấy tin mới; không gửi tin nếu chưa xác nhận (giữ `confirmActive` hiện có, nhưng căn cứ trạng thái chính thức, không mtime). Dừng poll khi phiên hết live/rời màn.
6. **Hiển thị trạng thái rõ**: `running` / `waiting` (kèm `waitingFor` nếu có) / `stopped` / `finished` / `idle` có nhãn/biểu tượng riêng; đếm đầu màn ("N đang chạy · M chờ bạn") dùng trạng thái mới; không đếm `finished`/`idle`.
7. **An toàn & riêng tư**: không đọc/log `peerToken`, `messagingSocketPath`, nội dung hội thoại hay output job; đọc file chỉ trong gốc cấu hình Claude đã biết (realpath, không theo symlink ra ngoài); mọi lỗi đọc/parse bỏ qua, không làm hỏng danh sách; không dùng `rm`/ghi vào các thư mục này (chỉ đọc).
8. Tương thích: server bridge cũ không có trường mới → app dùng hành vi hiện tại; client cũ bỏ qua trường mới; giữ phân trang/cache/hiệu năng 037 và nhóm "Đã xong" 042.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/core/bridge/**`, `app/lib/core/agents/**` (model trạng thái), `app/lib/features/lanes/**` (danh sách, đếm, tự làm mới), `app/lib/features/chat/**` (banner, poll lịch sử khi live), `docs/multi-cli/DESIGN.md`, test tương ứng. Task 045 (dọn session) đang chạy song song cũng sửa bridge liệt kê/lanes: giữ thay đổi tối thiểu trong `session_page`/`classify_session`, rebase cẩn thận.

## Kiểm thử
- Python: thư mục `sessions` giả với bản ghi sống (pid của tiến trình thật chạy `sleep` + `procStart` khớp), bản ghi pid chết, bản ghi pid sống nhưng `procStart` khác (pid tái sử dụng → không tính sống), file `.key` (không bao giờ đọc nội dung — kiểm tra bằng cách đặt token giả và khẳng định không xuất hiện trong response/log), thư mục thiếu (dự phòng mtime); job `done/stopped/blocked` → state đúng, `waitingFor` bị cắt/che; `agy` giả in bảng với `active/idle` (cả định dạng lạ/timeout/chưa đăng nhập → không đổi trạng thái); 10.000 transcript không vượt ngưỡng 037.
- Dart: tự làm mới 15s chỉ khi foreground + tab Chat, không chồng lần, backoff; phiên live hiện nhãn + banner + poll 3–5s và dừng khi hết live; đếm đầu màn đúng; server cũ → hành vi cũ; gửi vào phiên live vẫn cần xác nhận.
- Thật (Mac này, chỉ đọc): chạy trên `~/.claude` thật và `agy conversations list` thật, nêu số phiên theo trạng thái trong báo cáo (không nêu nội dung/token); xác nhận phiên Claude đang chạy (PID hiện tại) được nhận là live.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo nêu độ chính xác trên dữ liệu thật và xác nhận không đọc/log dữ liệu bí mật.

## Ngoài phạm vi
- Điều khiển phiên terminal (gửi/dừng) ngoài luồng xác nhận hiện có; theo dõi trực tiếp luồng token; thay đổi cách Claude/agy lưu trạng thái.
