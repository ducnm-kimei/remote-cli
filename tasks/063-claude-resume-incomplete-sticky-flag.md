---
id: "063"
title: Gửi tin liên tục lỗi "Lượt chờ quyền bị gián đoạn" (409 claude_resume_incomplete) dù transcript đã sạch — cờ needsRecovery dính, bật nhầm
phase: 6
depends: ["050"]
---
## Bối cảnh (người dùng 2026-12-06)
Chat Claude liên tục hiện "Lượt chờ quyền bị gián đoạn… Tiếp tục phiên (bỏ lượt chờ quyền)", tin gửi đi hiện "Gửi lỗi", "Gửi lại" vẫn lỗi. Thấy trên ≥ 2 server (Mac này và một server khác). Người dùng muốn **sửa tận gốc**, không phải gỡ cờ thủ công.

Điều đã xác minh trên Mac này: `bridge.sqlite3` có 3 phiên `needsRecovery=true` (`Kiểm tra ảnh này`, `Check hai ảnh này rồi tạo task mới`, `Mở phiên để debug app`) trong khi quét transcript Claude mới nhất **không còn `tool_use` mồ côi** nào. Vậy cờ lưu trong DB lệch so với thực tế.

## Nguyên nhân (đọc code, `bridge/rc_bridge.py`)
1. `send` (~3444): `if session.get("needsRecovery") or (native and files.orphaned_tools(...))` ⇒ 409. Chỉ cần cờ bật là chặn, **không kiểm lại transcript**.
2. `session()` (~2986): `needsRecovery = bool(session.get("needsRecovery") or orphaned…)` — OR với giá trị cũ nên **một khi bật thì không bao giờ tự tắt**; chỉ tắt khi phiên "live" (~2983) hoặc người dùng Tiếp tục (~3366).
3. `consume` (~3742): bật cờ + `reusable=False` khi **bất kỳ frame lỗi nào** có cả chữ `tool_use` và `tool_result` trong JSON (kể cả lỗi API không liên quan, thông báo nhắc tên trường). Khớp quá rộng.
4. App: "Gửi lại" gửi lại đúng request nên lặp lỗi; chỉ nút "Tiếp tục phiên" mới thoát.
5. **Bằng chứng điều tra (Mac này)**: cả 3 phiên dính cờ đều có transcript kết thúc sạch và **không có frame lỗi** chứa `tool_use`/`tool_result`; `updatedAt` của phiên trùng đúng mốc ghi cuối trong transcript (08:02:08, 08:11:31, ~13:05 UTC). Nên nguyên nhân bật cờ nhiều khả năng là đường tính ở `session()` (~2984): lúc đó transcript tạm có `tool_use` chưa có `tool_result` (tool đang chạy/đang chờ duyệt, phiên chưa `busy`/`live`) ⇒ cờ được tính, rồi bị lưu xuống DB khi dict phiên được ghi lại, và dính mãi do `OR`. Vì vậy cờ **tính ra từ transcript không được ghi xuống DB**; chỉ lưu khi lỗi API ghép tool thật sự (yêu cầu 3).

## Mục tiêu
Cờ `needsRecovery` phản ánh đúng trạng thái transcript: tự tắt khi transcript sạch, chỉ bật khi thật sự có lượt dang dở; người dùng không bị kẹt vì cờ cũ.

## Yêu cầu
1. **Nguồn sự thật là transcript.** `needsRecovery` được tính lại từ `orphaned_tools` mỗi lần cần (gửi tin, `GET /sessions/{id}`, danh sách), không OR với giá trị lưu cũ. Cờ lưu trong DB chỉ là gợi ý; nếu transcript sạch thì xoá cờ (ghi lại DB) và đi tiếp. Giữ cache theo (mtime,size) hiện có để không đọc lại file lớn mỗi lần.
2. **Đường gửi tin (~3444)**: chỉ trả 409 `claude_resume_incomplete` khi `orphaned_tools` thực sự không rỗng. Cờ lưu mà transcript sạch ⇒ xoá cờ, ghi log một dòng `claude.recovery_flag_cleared` (chỉ session id rút gọn, không nội dung), rồi gửi bình thường.
3. **Bật cờ chặt hơn (~3742)**: chỉ bật khi frame lỗi là lỗi ghép tool của API (thông điệp kiểu "tool_use ids were found without tool_result blocks" / "unexpected tool_use_id found in tool_result blocks") **và** `orphaned_tools` của transcript không rỗng sau khi lỗi xảy ra. Frame lỗi khác chỉ `fail(...)` bình thường, không đặt `reusable=False` vĩnh viễn, không bật cờ.
4. **Tự chữa khi gặp lượt dang dở thật**: nếu `orphaned_tools` không rỗng lúc gửi tin, thay vì bắt người dùng bấm nút, bridge thực hiện đường "Tiếp tục phiên (bỏ lượt chờ quyền)" sẵn có (~3355-3372: dựng `recoveryContext` chỉ từ text, không replay tool call/inputs, `nativeId` mới) rồi gửi tin ngay trong cùng request. Nếu không an toàn để tự làm (phiên `busy`, live ở terminal/headless, `confirmActive` chưa có) thì giữ 409 như cũ. Giữ nguyên ngữ nghĩa bảo mật hiện có (không replay tool).
5. **Dọn dữ liệu cũ**: khi khởi động bridge, quét phiên có `needsRecovery=true` và xoá cờ nếu transcript sạch (không đụng phiên busy/live). Một dòng log tổng `sessions.recovery_flags_cleared count=N`.
6. **App**: (a) "Gửi lại" trên tin lỗi `claude_resume_incomplete` sau khi bridge đã tự chữa thì thành công, không cần bước thủ công; (b) thẻ "Lượt chờ quyền bị gián đoạn" chỉ hiện khi server thực sự trả 409/`needsRecovery` đúng, và biến mất khi phiên tải lại với `needsRecovery=false`; (c) server cũ giữ hành vi cũ.

## Phạm vi file
`bridge/rc_bridge.py` (`send`, `session()`, `consume`, khởi động), `bridge/tests/**`, `app/lib/features/chat/**`, `app/lib/core/bridge/**`, test tương ứng.

## Kiểm thử
- Python: phiên có cờ DB bật + transcript sạch ⇒ gửi tin thành công, cờ bị xoá, log đúng; cờ tắt + transcript có `tool_use` mồ côi ⇒ tự chữa (hoặc 409 nếu không an toàn) và recoveryContext không chứa tool input; frame lỗi không liên quan có chữ tool_use/tool_result ⇒ không bật cờ, runtime vẫn `reusable`; frame lỗi ghép tool thật ⇒ bật cờ; khởi động xoá cờ cũ khi sạch, giữ khi có orphan; `GET /sessions` không còn trả `needsRecovery=true` cho phiên sạch; không đọc lại transcript khi (mtime,size) không đổi.
- Dart: "Gửi lại" sau tự chữa thành công; thẻ gián đoạn tự biến mất; server cũ không lỗi.
- Thật (Mac này): 3 phiên đang dính cờ (xem Bối cảnh) gửi tin được ngay **không** cần bấm "Tiếp tục phiên"; tạo lượt dang dở thật (từ chối/ngắt tool giữa chừng) rồi gửi tin ⇒ tự chữa. Nêu kết quả từng bước.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Không còn trường hợp 409 khi transcript sạch. 4. Phiên có lượt dang dở thật gửi tiếp được không cần thao tác thủ công, không replay tool. 5. Không log/lưu nội dung prompt hay tool input.

## Ngoài phạm vi
- Cơ chế "Bị ngắt" khi bridge restart (task 062).
- Lỗi "Không tải được danh sách lane" (task 059).

## Bổ sung của người dùng (2026-12-07) — thay phần mâu thuẫn ở trên
Mọi CLI: session rơi vào trạng thái gián đoạn/chờ quyền đã chết thì khi người dùng nhắn, **tự bỏ trạng thái đó và gửi tin**, không bắt bấm "Tiếp tục phiên".

Đã hợp nhất origin/main (có 071 chưa merge, 085) vào nhánh `task/063` tại `e2bac3d`, không xung đột, **chưa verify**.

1. **Claude:** lịch sử sạch → xoá cờ, gửi bình thường vào đúng phiên. Còn `tool_use` mồ côi và không tiến trình nào đang giữ phiên → tự làm `recover()` (bỏ lượt công cụ dở, tuyệt đối không chạy lại/tự duyệt lệnh đó) rồi gửi đúng một lần. Gửi lại cùng message ID không tạo hai phiên hay hai lượt.
2. **Antigravity:** runtime lỗi/chết hoặc yêu cầu quyền đã hết hạn → dọn runtime và yêu cầu cũ, gửi tiếp trên hội thoại cũ.
3. **OpenCode:** lượt đã chết nhưng server còn busy/treo công cụ, quyền → abort rồi gửi. Chỉ khi có bằng chứng chết (không tiến triển theo `session_watchdog.dart`, không agent con đang chạy); không chắc thì giữ tin và hỏi.
4. **Không tự bỏ** khi: yêu cầu quyền/câu hỏi còn sống trả lời được (giữ thẻ duyệt); lượt đang chạy thật; phiên đang do terminal/workflow giữ (theo hành vi 071).
5. Sau khi tự bỏ: một dòng ghi chú trong chat "Đã bỏ lượt công cụ dở dang và gửi tin của bạn". Gỡ dải cảnh báo. Tự phục hồi lỗi thì giữ nguyên tin, báo lỗi, cho thử lại; không lặp vô hạn.
6. Test cho từng CLI và từng trường hợp ở mục 4.

Phạm vi mở rộng: đường gửi tin của app (`app/lib/features/chat/**`, client OpenCode). Hợp nhất lại main trước khi kết thúc vì 071, 083, 086, 089 đang sửa file chung.
