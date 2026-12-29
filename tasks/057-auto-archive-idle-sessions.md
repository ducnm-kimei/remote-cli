---
id: "057"
title: Tự lưu trữ phiên Claude/Antigravity không còn hoạt động sau 5 phút (như opencode)
phase: 6
depends: ["045", "056"]
---
## Bối cảnh (người dùng 2026-12-06)
"Tôi muốn các session phải clean hơn, hiện tại đang rất lộn xộn. opencode đã được tự lưu trữ sau khi hoàn thiện task — tại sao không cho claude và agy làm thế? Sau 5 phút tiến trình không chạy và không có phản hồi gì mới thì lưu trữ nó."

Workflow tự sinh rất nhiều phiên Claude/agy (xem 056) nên danh sách đầy phiên đã xong. Hiện 045 chỉ có "Dọn dẹp" thủ công; opencode được archive khi `ship.sh` → `oc-archive.py` chạy. Bridge đã có cờ `archived` (bảng `session_flags`, `PATCH /sessions/{id}`, `GET /sessions?archived=1`) — task này thêm **bộ tự lưu trữ theo thời gian** ở bridge, dùng lại cờ đó (không xoá, không đụng transcript).

## Quy tắc
Một phiên Claude/Antigravity được **tự lưu trữ** khi đồng thời:
1. **Không có tín hiệu sống nào** (theo 048/056: sổ phiên sống, tiến trình headless, `agy` `active`, runtime bridge `busy`/đang giữ lượt, yêu cầu quyền đang chờ `waiting`). Phiên có tiến trình còn sống thì KHÔNG bao giờ archive dù im lặng lâu (build/lệnh dài không ghi transcript).
2. **Không có hoạt động mới ≥ N phút** (mặc định **5**): `max(mtime transcript hoặc MODIFIED của agy, updatedAt do bridge ghi, thời điểm tin cuối app gửi/nhận)`.
3. Chưa archive, và **không được người dùng giữ lại**: phiên mà người dùng đã *khôi phục thủ công* chỉ bị archive lại khi có hoạt động **mới hơn** thời điểm khôi phục rồi lại im lặng ≥ N phút (tránh vòng lặp archive–khôi phục).
4. Không phải phiên đang mở/đang xem trong app ở thời điểm đó: app gửi heartbeat rất nhẹ (ID phiên đang mở, khi mở phiên và mỗi 2 phút còn mở) hoặc bridge coi lần `GET /sessions/{id}`/messages gần nhất ≤ N phút là "đang xem" → chưa archive. Phiên được ghim cũng loại trừ (xem yêu cầu 5).
Gửi tin vào phiên đã archive (từ app hoặc workflow `--resume` làm transcript đổi) → **tự bỏ archive** và quay lại danh sách chính; không cần thao tác tay.

Độ trễ chấp nhận được: bộ quét chạy mỗi 5 phút (cùng tick 056) nên phiên được archive trong khoảng 5–10 phút sau lần hoạt động cuối; kéo-để-làm-mới (`refresh=1`) cũng chạy bộ quét ngay.

## Yêu cầu
1. **Bridge — bộ quét nền**: **gắn vào tick 5 phút của 056** (cùng lượt làm mới snapshot, không thêm luồng/chu kỳ riêng, không giữ khoá chung lâu; dùng snapshot của 048/056, không quét lại 10.000 transcript mỗi lượt — dựa mtime thư mục/cache hiện có). Lọc ứng viên theo quy tắc trên, ghi `archived=1` kèm `archivedBy: "auto"` và `archivedAt` vào `session_flags` (thêm cột, migrate an toàn). Idempotent, chịu được restart; lỗi từng phiên bỏ qua, không làm hỏng quét. Lần chạy đầu sau khi bật có thể archive hàng loạt phiên cũ: làm theo lô nhỏ (vd. 200 phiên/lượt) để không chặn, và ghi một dòng log tổng số (không log tiêu đề/nội dung).
2. **Cấu hình**: tham số bridge `--auto-archive-minutes N` (mặc định 5, `0` = tắt), đọc cùng cách các tuỳ chọn bridge khác; `GET /info` trả `autoArchiveMinutes` để app biết. Tuỳ chọn nhẹ: `PATCH /settings` `{autoArchiveMinutes}` lưu bền qua restart nếu bridge đã có nơi lưu cài đặt; nếu không thì chỉ cờ dòng lệnh.
3. **Khôi phục & dấu vết**: `PATCH archived:false` ghi `restoredAt`; phiên archived tự động có `archivedBy: "auto"` trả trong `GET /sessions?archived=1` để app hiển thị "Tự lưu trữ lúc …" và nút Khôi phục. Tự bỏ archive khi có tin mới (xem trên) ghi cũng `restoredAt`.
4. **Không động transcript**: tuyệt đối không xoá/sửa/di chuyển file của CLI; chỉ ghi SQLite của bridge. Archive phiên `running`/`waiting`/`busy` luôn bị từ chối (giữ nguyên chặn hiện có `archive()` ~2441).
5. **App**: (a) màn "Đã lưu trữ" phân biệt "Tự lưu trữ" và "Do bạn lưu trữ", mỗi dòng có Khôi phục; (b) phiên **được ghim** không bị giữ trong archive tự động: khi danh sách trả phiên ghim có `archivedBy: "auto"`, app gọi `PATCH archived:false` (hoặc gửi cờ pinned lên bridge nếu đã có API) — chọn cách ít thay đổi nhất, ghi lý do; (c) heartbeat "đang xem" khi mở một phiên (khi mở và mỗi 2 phút, chỉ khi foreground); (d) cài đặt đọc-chỉ `autoArchiveMinutes` hiển thị trong màn server ("Tự lưu trữ sau 5 phút không hoạt động"); (e) gỡ/thay nút "Dọn dẹp" thủ công chỉ khi còn trùng chức năng — giữ nó cho phiên cũ hơn mà bộ tự động chưa xử lý nếu cần, không phá 045. Server cũ không có `archivedBy` → hành vi cũ.
6. **Nhóm "Đã xong" (042)**: giữ nguyên làm lưới an toàn khi tự lưu trữ bị tắt (`0`) hoặc bridge cũ; khi 057 bật, phiên đã xong sẽ vào "Đã lưu trữ" sau 5 phút nên nhóm này thường rỗng. Task 055 đã huỷ — không ảnh hưởng. Phiên mở qua SSH/terminal cũng áp dụng cùng quy tắc: đang có tiến trình/`busy` thì không archive, im lặng ≥ 5 phút và không sống thì archive.
7. **opencode**: không đổi (đã archive qua `oc-archive.py`). Ghi vào `WORKFLOW.md` (điều phối tự làm) rằng opencode archive theo task, Claude/agy archive theo thời gian im lặng.
8. **An toàn & riêng tư**: bộ quét chỉ đọc metadata (mtime, ID, trạng thái); không đọc nội dung transcript, argv, env, token; không log tiêu đề.

## Phạm vi file
`bridge/rc_bridge.py` (bộ quét, `session_flags`, `/info`, `PATCH`), `bridge/tests/**`, `app/lib/core/bridge/**`, `app/lib/features/lanes/**` (Đã lưu trữ, nhãn, ghim), `app/lib/features/chat/**` (heartbeat), `docs/multi-cli/DESIGN.md`, test tương ứng.

## Kiểm thử
- Python (đồng hồ giả, không `sleep` thật): phiên im lặng ≥ N phút không sống → `archived`, `archivedBy: auto`; phiên có tiến trình sống/`busy`/`waiting`/`agy active` → không archive dù im lặng lâu; phiên mới hơn N phút → không; khôi phục thủ công → không bị archive lại cho tới khi có hoạt động mới rồi im lặng; tin mới/`--resume` vào phiên archived → tự bỏ archive; đang xem (heartbeat) → không archive; `--auto-archive-minutes 0` → không làm gì; restart giữ trạng thái; lô 200 phiên/lượt trên 10.000 transcript không vượt ngưỡng 037; transcript không đổi mtime/byte; log không chứa tiêu đề.
- Dart: "Đã lưu trữ" phân biệt tự động/thủ công + Khôi phục; phiên ghim tự khôi phục; heartbeat chỉ khi foreground và đang mở phiên; server cũ → không lỗi.
- Thật (Mac này): chạy bridge với `--auto-archive-minutes 5` trên dữ liệu thật ở chế độ dry-run đầu tiên (log số phiên sẽ archive, không ghi) rồi bật thật; nêu số phiên trước/sau; xác nhận phiên `claude` đang chạy (PID hiện tại) không bị archive.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Phiên Claude/agy xong và im lặng 5 phút tự biến khỏi danh sách chính, hiện ở "Đã lưu trữ", khôi phục được; phiên đang chạy không bao giờ bị archive. 4. Báo cáo xác nhận không động transcript và không log nội dung.

## Ngoài phạm vi
- Xoá thật transcript (vẫn là thao tác riêng của 045 có xác nhận); archive opencode theo thời gian; đổi cách workflow tạo phiên.
