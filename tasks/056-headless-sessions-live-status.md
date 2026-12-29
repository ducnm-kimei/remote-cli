---
id: "056"
title: Phiên headless do workflow tự sinh (claude -p, agy, opencode run) bị app báo "đã dừng" dù đang chạy
phase: 6
depends: ["048", "052"]
---
## Bối cảnh (người dùng 2026-12-06)
App này điều khiển workflow tự vận hành AI và tự tạo session. Cấu hình có thể là full Claude, Claude + opencode, Claude + agy, hoặc full opencode. **Các phiên tự gọi các phiên khác là luồng chính, xảy ra liên tục** (không phải ngoại lệ). Phiên workflow sinh ra hiện trên Cowork/Claude Desktop là đang chạy nhưng app báo "đã dừng".

Nguyên nhân đã kiểm chứng trên Mac (Claude Code 2.1.337): `claude -p` (headless, `entrypoint: sdk-cli`) **không ghi** `~/.claude/sessions/<pid>.json` — sổ đó chỉ có phiên `kind: interactive`. Trong `classify_session` (`bridge/rc_bridge.py`), nhánh `elif available and not runtime:` ép mọi phiên Claude không có trong sổ về `idle`, rồi suy ra `finished/stopped` từ dòng cuối transcript → phiên headless đang chạy bị coi là đã dừng. Phiên Cowork-local nằm ở `~/Library/Application Support/Claude/local-agent-mode-sessions/*/*/local_*/.claude` (config riêng từng phiên, sổ `sessions/` trống) cũng không nằm trong các config bridge quét.

## Ràng buộc từ người dùng: SSH + CLI trực tiếp phải thấy được
Người dùng **vẫn SSH vào server và tự gọi CLI** (`claude`, `agy`, `opencode`) trực tiếp, song song với workflow và app. App phải thấy và điều khiển được mọi phiên đó. Do đó **giữ nguyên** nhãn "Đang chạy ở terminal", banner "chỉ xem", xác nhận trước khi gửi và đọc lịch sử 3–5 giây của riêng phiên đang mở (chỉ 1 phiên, nhẹ) của 048/052; **thay** tự làm mới danh sách 15 giây bằng chính sách quét nhẹ bên dưới; task này **mở rộng** nguồn nhận diện, không bỏ gì. Nhóm nguồn hiển thị cần phân biệt đúng: `terminal` (interactive qua SSH/máy), `desktop`, `workflow` (headless `claude -p`/`agy`/`opencode run` do workflow sinh), `app`. Phiên `claude` interactive chạy trên server qua SSH được nhận bằng sổ `~/.claude/sessions` của **server đó** (bridge đọc trên chính server nó chạy); `agy`/`opencode` gọi tay qua SSH nhận bằng tín hiệu tiến trình/`conversations list`/server opencode tương ứng. Task 055 (gỡ UI terminal) đã huỷ vì mâu thuẫn ràng buộc này.

## Chính sách quét nhẹ (người dùng 2026-12-06)
"Không cần auto quét nhiều thế — sau 5 phút quét 1 lần; cần thì kéo xuống để quét thủ công và hiện loading." Quét liên tục làm app nặng và giật, nên:
1. **Bridge giữ một snapshot trạng thái sống** (sổ phiên sống, `ps`, `agy conversations list`, job) và chỉ làm mới snapshot khi: (a) **mỗi 5 phút** bằng một tick nền duy nhất; (b) client gọi `GET /sessions?refresh=1` (kéo để làm mới) — quét ngay, đồng bộ, trả khi xong; (c) lần đầu bridge chạy/app kết nối. `GET /sessions` thường **chỉ đọc snapshot**, không chạy `ps`/`agy`/quét thư mục. Trả `scannedAt` (ISO) trong header `X-RC-Scanned-At` và/hoặc `/info`. Một lượt quét tại một thời điểm (gộp yêu cầu `refresh=1` đến cùng lúc); giới hạn tần suất `refresh=1` ≥ 3 giây giữa hai lần quét thật.
2. **App bỏ tự làm mới 15 giây (048 yêu cầu 4)**. Danh sách chỉ làm mới khi: mở tab Chat/kết nối lại, **kéo xuống (pull-to-refresh)** — gọi `refresh=1`, hiện loading rõ ràng (spinner kéo-xuống + chữ "Đang quét…") cho tới khi bridge trả, và lỗi/timeout hiện thông báo nhỏ không xoá danh sách cũ. Hiện dòng nhỏ "Cập nhật lúc HH:mm" từ `scannedAt`. Không poll nền khi app ở background hoặc tab khác. Server cũ không có `refresh`/`scannedAt` → kéo xuống tải lại như hiện nay.
3. **Chỉ riêng phiên đang mở** vẫn đọc lịch sử 3–5 giây khi phiên đó live (một transcript, rẻ) và dừng khi rời màn/hết live — không quét danh sách.
4. Hệ quả chấp nhận được: nhãn "đang chạy" trong danh sách có thể trễ tới 5 phút nếu không kéo làm mới; mở một phiên thì lấy trạng thái chính xác của riêng phiên đó (đọc sổ/`ps` cho đúng 1 phiên) khi vào màn.

## Nguyên tắc
Trạng thái "đang chạy" phải đến từ **nhiều tín hiệu độc lập, tin tín hiệu mạnh nhất có được**, không phụ thuộc một nguồn:
1. Sổ phiên sống (interactive) — như 048/052, giữ nguyên.
2. **Tiến trình đang sống gắn với phiên** (mới) — cho headless.
3. Transcript/DB vừa được ghi (mtime ≤ ~2 phút) — chỉ làm tín hiệu phụ khi không có tín hiệu 1–2 và chưa có bằng chứng "đã kết thúc" rõ ràng (dòng cuối là kết quả `result`/assistant kết thúc bình thường thì KHÔNG tính chạy dù mtime mới).
Không có bằng chứng sống mới được dùng trạng thái đã kết thúc suy từ transcript.

## Ai đang điều khiển phiên? (ma trận quyền sở hữu)
Một phiên có thể được ba bên cùng chạm tới: (A) **app** mở thủ công qua bridge (`self.runtimes`, tiến trình `claude -p --resume` do bridge giữ, rảnh >10 phút thì đóng), (B) **workflow** tự gọi (`claude -p`/`agy`/`opencode run` ngoài bridge), (C) **người dùng ở terminal/Desktop** (interactive). Bridge phải xác định đúng bên nào đang cầm phiên, vì hai bên cùng `--resume` một phiên sẽ cùng ghi một transcript:

| Tình huống | Hiển thị | Gửi tin từ app |
|---|---|---|
| A busy | `running`, `origin: app` | 409 `session_busy` (hiện có) |
| A idle (tiến trình bridge còn giữ) | `idle`, `origin: app` — **không** tính là headless dù tiến trình `claude -p` còn sống | gửi bình thường |
| B đang chạy | `running`, `liveKind: headless` | **cần xác nhận** (409 `session_active`, `confirmActive`) như phiên terminal |
| C đang chạy | `running`/`idle`, `liveOnTerminal: true` | cần xác nhận (hiện có) |
| Không bên nào sống | `finished/stopped/idle` theo transcript | gửi bình thường |
| A và B cùng lúc (workflow `--resume` đúng phiên app đang giữ) | `running`, ghi `liveKind: headless` + giữ `origin: app`; cảnh báo xung đột | cần xác nhận |

Hệ quả bắt buộc: (1) quét tiến trình phải **loại trừ pid của mọi runtime bridge đang giữ** (cùng cách `excluded` của sổ phiên sống) và pid con của chúng, nếu không phiên app mở thủ công sẽ bị gắn nhầm "headless/workflow"; (2) khi workflow dùng `--resume` một phiên app đã tạo, `origin` vẫn là `app` nhưng trạng thái phải phản ánh workflow đang chạy; (3) khi bridge khởi động lại, runtime cũ mất nhưng tiến trình `claude -p` mồ côi do bridge sinh ra có thể còn sống — coi như headless (không giết, không bỏ sót), và gợi ý chờ nó tự thoát.

## Yêu cầu
1. **Bridge — nhận diện tiến trình headless Claude (macOS + Linux)**: liệt kê tiến trình của user hiện tại (`ps -axo pid=,ppid=,lstart=,command=` hoặc tương đương, timeout ngắn, chỉ chạy theo chính sách quét nhẹ ở trên, không chạy mỗi request; ngoài khoá chung), chọn tiến trình có binary tên `claude` và cờ `-p/--print`; rút **chỉ** UUID đứng ngay sau `--session-id` hoặc `--resume`/`-r`. Không bao giờ lưu/log/trả về phần còn lại của argv (prompt có thể chứa bí mật) và không đọc env. Phiên có UUID khớp + tiến trình sống → `state: running`, `liveOnTerminal: false`, thêm `liveKind: "headless"`. Trường hợp `claude -p` không có `--session-id/--resume` (phiên mới tự sinh ID): ghép bằng `cwd` tiến trình (`lsof -a -d cwd -p <pid> -Fn`, chỉ lấy `cwd`) + transcript mới nhất trong thư mục dự án tương ứng ghi sau lúc tiến trình khởi động (`lstart`); không chắc chắn thì bỏ qua, không đoán.
2. **Bridge — cây phiên gọi nhau**: với mỗi phiên headless/agy/opencode đang sống, tìm tiến trình cha (`ppid`) leo lên cho tới khi gặp phiên đã biết (sổ interactive, headless khác, hoặc `rc-bridge`/script workflow). Trả `parentSessionId?` nếu xác định chắc chắn (chỉ một bậc cha gần nhất là phiên). Không có thì bỏ trường. Mục tiêu: app gom phiên con dưới phiên gọi nó.
3. **Bridge — sửa nhánh ép `idle`**: chỉ chuyển phiên Claude về `idle`/trạng thái đã kết thúc khi **không** có tín hiệu sống nào (1, 2, hoặc 3 chưa bị phủ quyết). Giữ mọi ngữ nghĩa 042/045/048/052 còn lại (nhóm "Đã xong", `waiting` từ job `blocked`, `procStart` UTC).
4. **Bridge — Cowork-local (chỉ đọc, tuỳ chọn khi kiểm chứng được)**: nếu `~/Library/Application Support/Claude/local-agent-mode-sessions/<a>/<b>/local_<id>/.claude/{sessions,projects}` có phiên Claude hợp lệ, đưa vào như một nguồn phiên (account/label riêng, `origin: "desktop"`), trạng thái theo cùng quy tắc 1–3. Không đọc `local_*.json` ngoài `sessionId/cliSessionId/title/lastActivityAt/isArchived/error`; **tuyệt đối không đọc/log** `emailAddress`, `accountName`, `systemPrompt`, `enabledMcpTools`, `remoteMcpServersConfig` hay token. Nếu cấu trúc không ổn định/không an toàn để đọc thì bỏ yêu cầu này và ghi rõ lý do trong báo cáo.
5. **opencode**: kiểm tra phiên `opencode run` do workflow sinh (không đi qua server của app) được app nhận đúng `running/finished`; nếu đang sai thì sửa theo cùng nguyên tắc (tiến trình `opencode run` sống + session ID từ `--session`/`--continue` nếu có; không thì dựa trạng thái opencode server). Nếu đã đúng, ghi rõ bằng chứng.
6. **App**: dòng session hiện nhãn "Đang chạy (workflow)" cho `liveKind: headless`, giữ nhãn "Đang chạy ở terminal" cho `liveOnTerminal`; nguồn `terminal/desktop/workflow/app` hiển thị đúng. Gửi tin vào phiên headless cần xác nhận (mục 7) với chữ cảnh báo riêng. Đếm đầu màn "N đang chạy" gồm cả headless. Nếu có `parentSessionId`, phiên con thụt dưới phiên cha (tối thiểu nhãn "con của <tiêu đề cha>"). Làm mới danh sách theo chính sách quét nhẹ (kéo xuống + loading, "Cập nhật lúc HH:mm", bỏ tự làm mới 15 giây). Server cũ không có trường/`refresh` mới → hành vi cũ.
7. **Gửi tin vào phiên headless đang chạy**: trong `send` (cùng chỗ kiểm `liveOnTerminal`, `bridge/rc_bridge.py` ~2848) coi `liveKind: headless` như phiên đang chạy ngoài app → 409 `session_active` với thông điệp riêng ("Phiên đang do workflow điều khiển — gửi có thể ghi chồng transcript. Vẫn gửi?"), chỉ qua khi `confirmActive: true`. Loại trừ runtime của chính bridge (bảng trên) để app không tự chặn mình. App dùng đúng luồng `confirmActiveSend` hiện có, đổi chữ hộp thoại theo `liveKind`.
8. **Mở phiên thủ công & tránh tranh chấp**: tạo phiên mới từ app dùng `--session-id <uuid>` do bridge sinh, ghi ngay vào bảng `sessions` để `origin: app` ổn định trước khi tiến trình khởi động; workflow gọi sau đó vẫn thấy phiên. Khi mở xem phiên headless đang chạy từ app: đọc lịch sử định kỳ 3–5 giây (cùng cơ chế 048 yêu cầu 5), dừng khi phiên hết live. Không bao giờ tự khởi tạo `claude -p --resume` chỉ để "xem".
9. **Chuyển trạng thái không nháy**: phiên chuyển A↔B↔C (vd. workflow xong, app gửi tiếp) không được rơi tạm qua `finished`/`stopped` do khoảng trống giữa hai tiến trình; áp dụng độ trễ giữ trạng thái ngắn (vài giây, ví dụ 5–8s) trước khi hạ từ `running` xuống trạng thái kết thúc khi tín hiệu sống vừa biến mất, và chỉ khi transcript có dòng kết thúc bình thường.
10. **An toàn & riêng tư**: chỉ đọc; không log argv/env/prompt/peerToken; mọi lỗi `ps`/`lsof` bỏ qua, không làm hỏng danh sách; không giết/gửi tín hiệu tới tiến trình (không dùng `kill` với tín hiệu khác 0); `GET /sessions` thường chỉ đọc snapshot nên không tăng độ trễ với 10.000 transcript; một lượt quét chỉ gọi `ps` một lần cho cả danh sách.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/core/bridge/**`, `app/lib/core/agents/**`, `app/lib/features/lanes/**` (nhãn, đếm, nhóm con), `app/lib/features/chat/**` (cảnh báo headless), `docs/multi-cli/DESIGN.md`, test tương ứng. Giữ thay đổi tối thiểu trong `classify_session`/`ClaudeSignals`.

## Kiểm thử
- Python: tiến trình giả `claude -p --session-id <uuid> "<prompt chứa chuỗi bí mật giả>"` (script đổi tên/`exec -a` hoặc wrapper tên `claude`) chạy `sleep` → phiên `running` + `liveKind: headless`; kết thúc tiến trình → `finished`; khẳng định chuỗi bí mật giả không xuất hiện trong response/log; tiến trình cha–con (headless gọi headless) → `parentSessionId` đúng, không có cha → không có trường; `claude -p` không có session-id → ghép theo cwd + lstart, không chắc thì bỏ qua; `ps` lỗi/timeout → quay về hành vi dự phòng, không văng lỗi; sổ interactive vẫn ưu tiên; 10.000 transcript không vượt ngưỡng 037.
- Ma trận sở hữu (Python, mỗi dòng một test): app busy/idle không bị gắn headless; workflow `--resume` phiên app → `running` + cần xác nhận khi gửi; gửi có `confirmActive` thì qua; bridge khởi động lại với `claude -p` mồ côi còn sống → headless, không bị giết; tín hiệu sống mất giữa hai lượt kế tiếp → không có khoảnh khắc `finished`.
- Quét nhẹ (Python): `GET /sessions` thường không gọi `ps`/`agy` (đếm số lần gọi bằng giả); tick 5 phút làm mới snapshot; `refresh=1` quét ngay, gộp yêu cầu đồng thời, giới hạn ≥ 3 giây; có `X-RC-Scanned-At`.
- Dart: kéo xuống gọi `refresh=1` và hiện loading, lỗi giữ danh sách cũ, không còn timer 15 giây, không poll khi ở nền; nhãn headless, hộp thoại xác nhận đúng chữ theo `liveKind`, đếm đầu màn gồm headless, hiển thị phiên con, server cũ → hành vi cũ.
- Thật (Mac này, chỉ đọc + một phiên thử ngắn): chạy `claude -p ... "chạy sleep 20"` (haiku, có timeout cứng, dọn tiến trình sau khi xong) và xác nhận `/sessions` trả `running` trong lúc chạy rồi `finished`; nêu số phiên theo trạng thái trong báo cáo (không nêu nội dung/token).

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Phiên `claude -p` do chính workflow sinh ra hiện `running` trong app khi đang chạy và `finished`/`stopped` đúng khi xong. 4. Báo cáo xác nhận không đọc/log argv, env, prompt, token, thông tin tài khoản Cowork.

## Ngoài phạm vi
- Điều khiển/dừng tiến trình headless từ app; hiển thị luồng token trực tiếp; thay đổi cách workflow gọi AI; thêm lại CI.
