---
id: "160"
title: Phiên phase `claude -p` do script workflow mở (không có phiên cha trong sổ) cũng được ẩn khỏi danh sách và hiện thành thẻ trong phiên task
phase: 5
depends: ["157"]
---
## Mục tiêu
Task 157 chỉ ẩn worker khi bridge biết **phiên cha mở ra nó** (ledger `edges`/`native_children`). Phiên phase thật không có thông tin đó nên vẫn hiện trong danh sách app. Task này bổ sung bằng chứng thứ hai để nhận ra phase, mà vẫn fail-open.

## Đã thấy (11/12/2026, HP, đối chiếu với báo cáo của server)
- Danh sách app có 2 dòng `S15-03`: `bdae6d59` ("Đang chạy ở terminal", phiên lane/task, `claude` tương tác, **phải hiện**) và `wcrm-cook2-s15-03-00` ("Đang chạy (workflow)", **phải ẩn**).
- Phiên thứ hai là tiến trình `claude -p --model … --max-budget-usd 25 --no-session-persistence …` do `fix.sh` mở cho vòng sửa của phase; PPID = 1 (script `bash -c` tách ra, không con của phiên Claude nào), cwd = `/home/…/Workspace/wcrm-cook2-S15-03` (thư mục task), env có `COOK2_LANE_OF=S25`, `CLAUDE_CODE_ENTRYPOINT=cli`.
- Nó **không có transcript** (`--no-session-persistence`), bảng `launches` rỗng, không có `edges` → bridge không có phiên cha nên `hide_workers` (157) coi là "không chắc" và để hiện. Không phải lỗi app: app chỉ vẽ dòng bridge trả về.
- Mọi transcript S15 khác trên HP là `claude` terminal (`/workflow-stable`), đó là phiên task, không bị ảnh hưởng.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`. App không đổi (đã có thẻ `workerTask` từ 157).

## Yêu cầu chi tiết
1. **Bằng chứng mới cho worker:** phiên Claude do tiến trình quét thấy (live process) thoả **tất cả**: là headless (`-p`/`--print`, đã có `liveKind == "headless"`); không có transcript tương tác của riêng nó (hoặc `--no-session-persistence`); không ghim/không do người dùng mở từ app; cwd là thư mục của một task workflow (`attach_policy.is_task`) và trong thư mục đó bridge **đã biết đúng một phiên task tương tác** đang sống (phiên lane/task, ví dụ `bdae6d59`) để làm phiên cha. Thiếu một điều kiện, hoặc có nhiều hơn một ứng viên cha → không ẩn (phiên vẫn hiện như cũ).
2. Khi nhận ra: ẩn khỏi `/sessions` và cây như worker của 157, phát `session.updated` với `worker=True`, và đưa thẻ `workerTask` vào `/sessions/<phiên task>/messages` + luồng sự kiện, cùng định dạng 157 (`backend`, `status`, `progress`, `startedAt`, `updatedAt`). `progress = null` nếu không có todo (phiên không có transcript → luôn `null`).
3. Trạng thái thẻ lấy từ tiến trình: còn sống → `running`; tiến trình thoát → `finished`/`stopped` theo mã thoát đã có sẵn trong bridge, không suy đoán.
4. Phiên task cha (`claude` tương tác trong cùng thư mục) **không bao giờ** bị coi là worker; phiên người dùng mở từ app hoặc `claude` có tty cũng không.
5. Không log nội dung lệnh/prompt của tiến trình (chỉ pid, backend, thư mục rút gọn). Không lộ đường dẫn đầy đủ trong thẻ.
6. Chạm thẻ: không có phiên con để mở (không transcript) → app đã hiện thông báo ngắn theo 157; không đổi.

## Tiêu chí nghiệm thu (kiểm tra được; mỗi test mới đỏ trước, xanh sau)
- Fixture: một phiên task tương tác trong thư mục task + một tiến trình `claude -p --no-session-persistence` cùng cwd, PPID 1, không `edges` → `/sessions` chỉ có phiên task; `/sessions/<task>/messages` có 1 thẻ `workerTask` (`backend=claude`, `status=running`, `progress=null`).
- Tiến trình thoát mã 0 → thẻ `finished`, cập nhật tại chỗ (cùng id).
- Hai phiên tương tác cùng thư mục (cha không duy nhất) → phiên `-p` vẫn hiện.
- Không có phiên tương tác nào trong thư mục → phiên `-p` vẫn hiện.
- Phiên `claude` tương tác (có tty) cùng thư mục không bị ẩn; phiên ghim không bị ẩn.
- Phiên `-p` ở thư mục không phải task → vẫn hiện.
- Log không có nội dung lệnh/prompt.
- Các test hiện có (kể cả `test_worker_cards.py`) vẫn đạt; chỉ sửa test trái luật mới và liệt kê trong báo cáo.

## Ngoài phạm vi
Phiên terminal `/workflow-stable` (phiên task, vẫn hiện); thay đổi cách script mở phiên; app; task 159.
