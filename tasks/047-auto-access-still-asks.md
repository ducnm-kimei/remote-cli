---
id: "047"
title: Bật Auto access rồi mà vẫn hiện thẻ xin quyền — nới lọc quá chặt và luôn nói rõ vì sao chưa tự duyệt
phase: 6
depends: ["019", "040"]
---
## Bối cảnh (người dùng 2026-12-06)
"thẻ xin quyền bật rồi vẫn xin" — đã bật Auto access (019) nhưng session vẫn hiện thẻ xin quyền.

**Nguyên nhân đã xác nhận trong code** (`app/lib/features/chat/permission_automation_policy.dart`):
- `_requiresUserInput` coi **mọi lệnh chứa** `$(…)`, dấu backtick, `eval` hoặc heredoc `<<` là "cần người dùng" → `AutomatedPermissionKind.manual` → không bao giờ tự duyệt, kể cả khi Auto access bật. Kiểm tra mẫu: `git commit -m "$(cat <<'EOF' …)"`, `cat > a.txt <<'EOF' …`, `echo "$(date)"`, `ls \`pwd\`` đều bị đưa về duyệt tay; `ls -la`, `npm test`, `git status` thì tự duyệt. Claude Code dùng heredoc/`$(…)` rất thường xuyên (commit, ghi file) nên người dùng thấy "bật rồi vẫn xin".
- Mục đích ban đầu của bộ lọc là tránh để Auto merge/ranh giới nhạy cảm lọt qua lệnh được che trong thay thế lệnh. Nhưng nó cũng chặn cả Auto access của người dùng đã chủ động bật, mà không báo lý do.
- Các điều kiện khác cũng làm thẻ ở lại, và người dùng **không được biết vì sao**: app đang ở nền (`automationForegroundProvider`), đang chờ đồng bộ sau mất kết nối (040), `pending.directory.isEmpty`, lệnh là merge nhưng Auto merge tắt, là câu hỏi/secret/đăng nhập (đúng thiết kế), hoặc `capabilities.permissions=false`.

## Yêu cầu
1. **Nới bộ lọc cho Auto access** nhưng giữ an toàn:
   - Thay thế lệnh (`$(…)`, backtick), `eval`, heredoc **không còn tự động là manual**. Thay vào đó phân tích: (a) nội dung bên trong `$(…)`/backtick và thân heredoc **dùng làm đầu vào của shell** (`bash <<EOF`, `sh <<EOF`, `eval`, `source`) được phân tích như lệnh; thân heredoc chỉ là dữ liệu (cat/tee/git commit message…) thì **không** quét như lệnh và không bị coi là merge chỉ vì chứa chữ "merge"; (b) nếu bên trong có lệnh merge thật (`git merge`, `gh pr merge`, `scripts/ship.sh`, tương đương) → phân loại là `merge` (cần Auto merge, như hiện nay); (c) nếu không phân tích được an toàn (cú pháp lỗi/độ sâu vượt giới hạn/`eval` biến) → manual **kèm lý do**.
   - Vẫn **luôn manual**: câu hỏi sản phẩm, yêu cầu nhập secret/mật khẩu/đăng nhập (`read`, `passwd`, `login`, `gh auth login`…), `effect/decision == deny`.
   - Quyết định có chủ ý: người dùng đã bật Auto access nghĩa là chấp thuận công việc trong session; không chặn các lệnh phổ biến chỉ vì cú pháp.
2. **Luôn hiện lý do khi không tự duyệt** dù cờ đang bật: thẻ xin quyền hiện một dòng nhỏ "Chưa tự duyệt: <lý do>" bằng tiếng Việt, ví dụ: "app đang ở nền", "đang đồng bộ lại sau mất kết nối", "lệnh merge — Auto merge đang tắt", "cần bạn trả lời câu hỏi", "yêu cầu nhập mật khẩu/đăng nhập", "không phân tích được lệnh một cách an toàn", "thiếu thư mục làm việc". Không bao giờ để thẻ ở lại im lặng khi một cờ đang bật.
3. **Thư mục rỗng không chặn bridge**: điều kiện `pending.directory.isEmpty` chỉ áp dụng cho backend thật sự cần `directory` để trả lời (opencode); với backend bridge (Claude/Antigravity) `replyPermission` không cần thư mục → không dùng nó làm lý do bỏ qua. Kiểm tra mọi nơi so khớp `sessionId` giữa yêu cầu và khoá cờ (`serverId+backend+sessionId`, kể cả tiền tố tài khoản `account:uuid` của 037) để đảm bảo cờ đã bật đúng session thì áp dụng cho yêu cầu của chính session đó.
4. **Tăng khả năng tự chẩn đoán**: trong thanh/nút Auto access của session hiện trạng thái sống: "Đang tự duyệt" / "Tạm dừng: app ở nền" / "Tạm dừng: mất kết nối" / "Bật nhưng chưa duyệt N yêu cầu (xem lý do)".
5. Không đổi quyền `once`; không đổi dependency; giữ toàn bộ hành vi và test của 019/040 (tự duyệt khi mất kết nối vẫn không gửi, 404 vẫn gỡ, chống trả lời trùng).


## Bổ sung sau phép thử (2026-12-06, "Claude vẫn xin quyền khi đã bật")
Đã chạy bộ phân loại của 019 trên payload quyền đúng như bridge Claude phát (cùng `permissionData`) với Auto access bật: **tự duyệt được** Bash đơn giản (ls, npm test, cd && …, pipe, `2>&1`, `$HOME`, curl), Edit, Write, Read, Grep, Glob, WebFetch, WebSearch, Task, TodoWrite, ExitPlanMode, công cụ MCP thường; **vẫn hỏi**: heredoc/`$(…)` (nghi phạm đã nêu ở trên), `AskUserQuestion`, công cụ có tên chứa authenticate/login (đúng thiết kế). Vậy nếu người dùng vẫn bị hỏi với Edit/Write/Bash đơn giản của Claude thì nguyên nhân nằm **sau khâu phân loại** (định tuyến sự kiện → bộ tự duyệt, khớp khoá session `serverId+backend+sessionId`, `automationForegroundProvider`, `_client`/`capabilities.permissions`, hoặc cờ chưa được bật đúng session). Vì vậy yêu cầu thêm:
6. **Kiểm thử đầu cuối cho Claude (bắt buộc)**: dựng `BridgeSessionClient` + `SessionAutomationHub` + `SessionAutomationController` thật với bridge giả (HTTP/SSE) phát `permission.requested` cho một session Claude có tài khoản mặc định (`default:uuid`) rồi chứng minh: bật Auto access cho **đúng session đó** → app gửi `POST /permissions/{id}/reply` với `decision=once` **đúng một lần**, thẻ biến mất; với session khác/cờ tắt → không gửi. Phủ các tình huống: yêu cầu đến khi chat chưa mở, đến sau reconnect, đến cùng lúc bật cờ, ID session có tiền tố tài khoản. Test đỏ nào chỉ ra lỗi định tuyến thì sửa và nêu rõ trong báo cáo.
7. Khi một yêu cầu đến mà **không tìm thấy bộ tự duyệt/cờ** cho session của nó, ghi (không chứa nội dung) và hiển thị lý do tương ứng trên thẻ, để lần sau không phải đoán.

## Phạm vi file
`app/lib/features/chat/permission_automation_policy.dart`, `session_automation.dart`, `session_automation_controls.dart`, `request_cards.dart`, `chat_controller.dart` (chỉ nối lý do), test tương ứng.

## Kiểm thử
- Bộ lệnh mẫu bảng (Dart): tự duyệt khi Auto access bật — `git commit -m "$(cat <<'EOF' … EOF )"`, `cat > f <<'EOF' … EOF`, `echo "$(date)"`, ``ls `pwd` ``, `ls -la`, `npm test`; **vẫn manual hoặc merge** — `git merge x` (chỉ khi Auto merge), `echo $(git merge x)`, `bash <<'EOF'\ngit merge x\nEOF` (merge), `eval "$VAR"` (manual + lý do), `read -s pw` (manual), câu hỏi (manual); heredoc có chữ "git merge" trong thân dữ liệu (commit message) **không** bị coi là merge.
- Mỗi trường hợp thẻ còn lại hiển thị đúng lý do; trạng thái trên nút Auto access đúng khi app ở nền/mất kết nối.
- Bridge Claude với `directory` rỗng vẫn tự duyệt; opencode với `directory` rỗng thì hiện lý do.
- Test cũ của 019 và 040 xanh.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo nêu bảng lệnh mẫu → kết quả phân loại.

## Ngoài phạm vi
- Tự duyệt khi app đóng/ở nền (cần xử lý phía server — task khác); bỏ qua `deny`.
