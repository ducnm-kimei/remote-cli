---
id: "161"
title: Thẻ tiến trình viết code (logo CLI + trạng thái + %) cũng hiện cho opencode và Antigravity, không chỉ Claude/Codex
phase: 5
depends: []
---
## Mục tiêu
Task 157/158/160 chỉ biến tiến trình viết code của **Claude** (và Codex theo 157) thành thẻ `workerTask` trong khung chat của phiên cha. Người dùng thấy Claude hiện đúng, còn các CLI khác (**opencode**, **Antigravity**) thì phiên con vẫn là dòng phiên riêng / không có thẻ. Muốn: cùng một trải nghiệm cho mọi CLI — phiên con viết code hiện thành thẻ (logo CLI + trạng thái + % khi có) trong tin nhắn của phiên cha.

## Đã thấy (11/12/2026, simulator + điện thoại, bản `integrate/158-160`)
- Claude: thẻ hiện đúng trong chat. Các CLI khác: chưa thấy thẻ.
- `_worker_card` (bridge/rc_bridge.py) trả `None` khi `backend` không phải `claude`/`codex`.
- opencode có quan hệ cha→con sẵn trong bridge (`parentID` của phiên → `session_links.add("opencode:<cha>", con)`), và app đã đọc todo của opencode qua `GET /session/{id}/todo`.
- Chưa rõ nguồn bước/%/trạng thái của Antigravity: phải khảo sát dữ liệu bridge đã có (transcript/state của `agy`).

- **Bằng chứng trên HP (11/12/2026, workflow cook2):** người triển khai là tiến trình `opencode run --dir <thư mục task> --format json --auto -m <model> "You are the IMPLEMENTER…"` do `cook2-runner.sh` mở trong `bwrap` (PPID là bwrap/bash, không có phiên cha trong sổ). Toàn bộ 9006 cạnh cha→con trong `relations.sqlite3` là Claude→Claude; không có cạnh Claude→opencode. Task 160 chỉ nhận `claude -p`, nên tiến trình `opencode run` này không thành thẻ opencode; thẻ người dùng thấy mang logo Claude trong khi phiên báo opencode viết code.
- **Ca S15-09 (HP, 12/12/2026 00:09):** phiên cha là phiên Claude `kind: bg` (`s15-09-sprint-report-resume`, pid 3689497, đang `busy` chờ log). Người viết code là chuỗi tiến trình `cook2-runner.sh S15-09 auto` → `bash -c COOK2_IMPLEMENTER=opencode … phase.sh S15-09 S15-09d <nhánh>` (PPID 1) → `phase.sh` → `workflow-stable/opencode.sh exec …` → `bwrap` ×2 → `opencode run --dir <thư mục task> --format json --auto -m xingchi/gpt-6.1-sol "You are the IMPLEMENTER…"`, đã chạy ~1160 giây. Phiên Claude cha không có thẻ nào cho nó (không `claude -p`, không `agent-*`), nên người dùng thấy phiên cha nói oc đang code mà không có thẻ. Đây là fixture chuẩn cho tiêu chí nghiệm thu: tiến trình `opencode run` có tổ tiên `bwrap`/`opencode.sh`, cwd là thư mục task, đúng một phiên Claude tương tác/bg trong thư mục đó.
- Đối chứng S15-20: phiên cha tự viết code (Claude) + một subagent Claude `general-purpose` chỉ review → thẻ Claude là đúng backend; không có `opencode run` nào. Test phải bảo đảm ca này không bị đổi thành opencode.
- Hai chỗ bridge gán cứng `"backend": "claude"` cho thẻ: `_process_worker_card` (~12878, thẻ tiến trình của 160) và nhánh transcript con `agent-*` của `_worker_card` (~13201). Thẻ phải mang đúng CLI thực sự viết code, không mặc định Claude.

## Quyết định sản phẩm (đã chốt ở 157, giữ nguyên)
- % = số bước đã xong / tổng số bước mà chính CLI báo (todo/plan), không đoán. Chưa có danh sách bước → chỉ logo + trạng thái, **không hiện %**.
- Không chắc → không ẩn phiên (fail-open): phiên người dùng tự tạo, ghim, hoặc đã mở/đổi tên không bao giờ bị ẩn.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`, `app/lib/features/chat/`, `app/lib/ui/`, `app/assets/` (logo), `app/test/features/chat/`.

## Yêu cầu chi tiết
1. **opencode.** Phiên con của opencode do phiên cha mở ra (có `parentID`, không phải người dùng tạo từ app, chưa ghim/đổi tên/mở nhiều lần) là worker theo đúng luật nhận diện của 157: ẩn khỏi `/sessions` và cây, phát `session.updated` với `worker=True`, thẻ `workerTask` (`backend: "opencode"`) trong `/sessions/<cha>/messages` + luồng sự kiện, cập nhật tại chỗ.
   - `progress` từ todo mới nhất của phiên con (pending/in_progress/completed → `{done,total}`, chỉ khi `total ≥ 1`), đọc từ dữ liệu bridge đã có hoặc qua đường đã có tới opencode; không quét nặng; giữ giới hạn thời gian/số thẻ của 158.
1b. **Tiến trình `opencode run` (headless) như 160 làm cho `claude -p`.** Tiến trình `opencode run` trong thư mục task, không có phiên cha trong sổ, không tty, không phải phiên người dùng mở → nhận diện bằng cùng luật fail-open của 160 (chỉ khi phiên task cha duy nhất và không mơ hồ), ẩn khỏi `/sessions` nếu nó xuất hiện ở đó, thẻ `workerTask` `backend:"opencode"` trong phiên task, trạng thái chuyển `finished/stopped` khi tiến trình thoát (theo luật mã thoát của 160). Dùng chung cache `lsof`/transcript và giới hạn của 160; không log prompt/lệnh (chỉ pid, backend, thư mục rút gọn). Prompt của tiến trình có thể chứa cả chuỗi "claude" — phân loại backend chỉ theo tên tệp thực thi và cờ, không theo nội dung prompt.
2. **Antigravity.** Khảo sát dữ liệu `agy` mà bridge đã có. Nếu có cha→con đáng tin và có danh sách bước → làm như opencode (`backend: "antigravity"`). Nếu chỉ có quan hệ cha→con mà không có bước → thẻ chỉ logo + trạng thái, `progress = null`. Nếu không có quan hệ cha→con đáng tin → **không** ẩn gì, ghi rõ trong báo cáo (không bịa quan hệ).
3. **Trạng thái** dùng đúng tập của 157 (`running|waiting|finished|failed|stopped`), lấy từ trạng thái phiên con đã có.
4. **Tái dùng** `worker_cards`/`publish_workers`/giới hạn M thẻ + thẻ "+K" của 158 và phần nhận diện của 157/160; không tạo đường đi thứ hai. Không giữ `Bridge.lock` khi IO (quy tắc của 158).
5. **App.** `WorkerTaskCard` hiện logo đúng CLI (thêm logo opencode/Antigravity từ bộ icon sẵn có nếu có, hoặc `app/assets/`); `WorkerTask.fromMessage` nhận `backend` mới; backend lạ → logo chung, không lỗi. Chạm thẻ mở phiên con như 157.
6. Không log nội dung chat/todo (chỉ đếm); không lộ đường dẫn đầy đủ. App cũ bỏ qua mục không hiểu, không lỗi.

## Tiêu chí nghiệm thu (kiểm tra được)
Mỗi test mới đỏ trước khi sửa, xanh sau khi sửa:
- Phiên cha opencode + 2 con `parentID` do nó mở → `/sessions` không có 2 con; `/sessions/<cha>/messages` có 2 thẻ `workerTask` `backend:"opencode"`, trạng thái đúng.
- Tiến trình `opencode run` (PPID là bwrap, cwd là thư mục task, không phiên cha trong sổ) cạnh một phiên task Claude tương tác → thẻ `backend:"opencode"` trong phiên task, không có thẻ Claude cho nó; tiến trình thoát mã 0 → `finished`. Prompt chứa chữ "claude" không đổi backend.
- Thẻ từ transcript con `agent-*`/`claude -p` vẫn `backend:"claude"` (không đổi hành vi hiện có).
- Con opencode có todo 2/5 → `progress={2,5}`; chưa có todo → `null`, app không vẽ thanh.
- Con opencode do người dùng tạo từ app / đã ghim / đã mở nhiều lần → vẫn hiện như phiên.
- Antigravity: theo kết quả khảo sát — có test cho nhánh được chọn (thẻ có/không có %), hoặc test chứng minh không ẩn gì khi thiếu quan hệ cha→con.
- Widget test: thẻ opencode và Antigravity hiện đúng logo, có/không thanh %; backend lạ không crash.
- Có > M worker opencode → thẻ "+K" như 158; 21+ phiên cha không làm publisher lặp vô hạn.
- Log không có nội dung todo/chat.
- Các test hiện có vẫn đạt; chỉ sửa test trái luật mới và liệt kê trong báo cáo.

## Ngoài phạm vi
Đổi cách phase/script mở phiên; nguồn % mới ngoài todo/plan của CLI; thay đổi 154/155/156/159.
