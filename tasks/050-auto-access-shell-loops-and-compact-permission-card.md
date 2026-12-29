---
id: "050"
title: Auto access vẫn xin quyền với lệnh có vòng lặp/`read -r` — nới bộ phân tích; thẻ xin quyền không được làm trôi chat
phase: 6
depends: ["019", "040", "047"]
---
## Bối cảnh (người dùng 2026-12-06 15:00)
Session Claude "Dọn dẹp worktree đã xong…" (spamkt · HP): Auto access **Bật** và Auto merge **Bật**, nhưng vẫn hiện thẻ "Đang chờ duyệt quyền (1)" với nút "Cho phép lần này / Luôn cho phép / Từ chối". Menu hiện "Bật nhưng chưa duyệt 1 yêu cầu (xem lý do)". Ngoài ra thẻ in **nguyên lệnh Bash dài hàng chục dòng** ra màn hình nên khung chat bị đẩy/trôi, đang đọc dở thì mất vị trí.

Lệnh bị chặn (rút gọn, đúng dạng ảnh chụp):
```
cd /home/.../workshopman-crm && git rev-parse -q --verify origin/dev-bsnb >/dev/null && echo ok;
git worktree list --porcelain | awk '/^worktree /{sub(/^worktree /,"");print}' | tail -n +2 |
while IFS= read -r w; do h=$(git -C "$w" rev-parse HEAD); b=$(git -C "$w" branch --show-current);
  m=$(git merge-base --is-ancestor $h origin/dev-bsnb && echo merged || echo no);
  d=$(git -C "$w" status --short | wc -l); pr="";
  [ -n "$b" ] && pr=$(gh pr list --head "$b" --state all --json state -q '[.[].state]|join(",")' 2>/dev/null);
  up=$(ls "$w"/.cook2/*/runner/*.pid 2>/dev/null | head -1); echo "$m|dirty=$d|pr=$pr|$b|${w#/home/nguyenduc-kimei/}";
done | grep -v 'pr=MERGED' ; ps aux | grep -c '[c]ook2-runner'; scripts/cook2-lanes.sh list | awk -F'\t' '$4=="alive"'
```
Lệnh này **chỉ đọc** (git/gh/ps/ls/awk/grep), không có merge thật (`merge-base --is-ancestor` không phải merge).

## Nguyên nhân (đã đối chiếu `app/lib/features/chat/permission_automation_policy.dart`, hàm phân tích shell ~dòng 190–235)
1. `read` bị liệt vào nhóm "nhập mật khẩu/đăng nhập" (`read`, `login`, `signin`, `passwd`, `getpass`) → `PermissionManualReason.credentials`. Nhưng `while IFS= read -r w; do …; done` là **cách đọc từng dòng từ pipe**, hoàn toàn phổ biến, không hỏi người dùng gì cả. Chỉ `read -s`/`read -p` đọc từ terminal tương tác mới đáng nghi.
2. Các từ khoá điều khiển `if/then/else/fi/for/while/until/do/done/case/esac/function` bị coi là "cần cú pháp shell đầy đủ, không đoán vị trí executable" → bộ phân tích trả về manual. Claude dùng `for`/`while`/`if` trong lệnh một dòng rất thường xuyên, nên Auto access gần như vô dụng với các lệnh kiểu này.
3. Thẻ chỉ hiện lý do trong menu "xem lý do", không nổi bật trên thẻ; và thẻ in lệnh đầy đủ nên rất dài.

## Yêu cầu
1. **Phân tích được cấu trúc điều khiển shell** thay vì từ chối: `if/elif/else/fi`, `for … in … do … done`, `while/until … do … done`, `case … esac`, nhóm `{ …; }`, `( … )`, hàm `f() { … }`, `&&`/`||`/`;`/`|`/xuống dòng. Cách làm đề xuất: coi các từ khoá điều khiển là dấu phân cách, rồi phân tích **từng lệnh đơn** bên trong như hiện nay (executable đầu mỗi lệnh sau từ khoá/dấu phân cách; bỏ qua `[ … ]`/`[[ … ]]`/`test`, phép gán `x=$(…)`, `IFS=`, `local`, `export`, `!`). Thay thế lệnh `$(…)`/backtick lồng bên trong vẫn được phân tích đệ quy (giữ giới hạn độ sâu của 047). Chỉ trả về manual **kèm lý do** khi thật sự không phân tích được (cú pháp lỗi/chưa đóng, quá độ sâu, executable là biến/`eval`).
2. **`read` không còn tự động là credentials.** Chỉ coi là cần người dùng khi `read` có cờ tương tác đọc từ terminal: `-s` (silent), `-p` (prompt), hoặc tên biến gợi ý secret (`pass|password|token|secret|key`), và **không** nằm trong vòng `while … read … done` đọc từ pipe/redirect (`<`, `<<<`, `|`). `while IFS= read -r line; do …; done` → bình thường. `read -s pw` vẫn manual (giữ test của 047). Giữ nguyên `login/signin/passwd/getpass` và `gh/glab/claude/gcloud/az/aws … login`.
3. **Phát hiện merge vẫn đúng trong cấu trúc điều khiển**: `for b in x; do git merge $b; done`, `if cond; then gh pr merge 1; fi` → `merge` (cần Auto merge, như hiện nay); `git merge-base`, `git branch --merged`, `echo "git merge x"` trong thân dữ liệu **không** phải merge (giữ test 047). Lệnh trong ảnh phải phân loại là **`access`** (tự duyệt khi Auto access bật).
4. **Thẻ xin quyền gọn, không làm trôi chat**:
   - Lệnh/đối số dài: hiện tối đa **4 dòng** (hoặc ~300 ký tự) kèm nút "Xem đầy đủ" mở rộng tại chỗ (ExpansionTile/sheet); mặc định thu gọn. Không in toàn bộ lệnh ở cả phần thân lẫn dòng chú thích "“Luôn cho phép” áp dụng cho …" — chú thích dùng bản rút gọn 1 dòng.
   - Thẻ nằm trong thanh "Đang chờ duyệt quyền (N)" cố định (không nằm trong danh sách cuộn của chat); mở/đóng/cập nhật thẻ **không** được làm đổi vị trí cuộn của transcript hoặc kéo xuống đáy khi người dùng đang đọc phía trên (chỉ auto-scroll khi người dùng đã ở sát đáy).
   - Khi **tự duyệt**, không thêm khối log/lệnh dài vào transcript; không thêm dòng nào vào transcript (chỉ chỉ báo tạm khi agent đang chạy, xem task 051). Không in nội dung đầy đủ của lệnh/đối số vào chat.
5. **Lý do không tự duyệt hiện ngay trên thẻ** (không chỉ trong menu): dòng "Chưa tự duyệt: <lý do>" đã có từ 047 nhưng phải nằm **trên nút**, màu nổi bật vừa phải (không bị khung dài đẩy ra ngoài màn hình). Lý do mới cho trường hợp cấu trúc điều khiển không phân tích được: "lệnh có cú pháp shell phức tạp chưa phân tích được an toàn".
6. Không đổi quyền `once`; không đổi dependency; giữ hành vi và test của 019/040/047 (chống trả lời trùng, 404 gỡ thẻ, mất kết nối không gửi).

## Phạm vi file
`app/lib/features/chat/permission_automation_policy.dart`, `request_cards.dart`, `session_automation.dart`, `session_automation_controls.dart`, `chat_view.dart`/`chat_controller.dart` (chỉ phần cuộn và dòng "đã tự duyệt"), test tương ứng.

## Kiểm thử
- Bảng lệnh (Dart) — **tự duyệt (access)**: lệnh nguyên văn trong ảnh; `for f in *.txt; do wc -l "$f"; done`; `while read -r l; do echo "$l"; done < file`; `if [ -f a ]; then cat a; else echo no; fi`; `case $x in a) ls;; *) pwd;; esac`; `f() { ls; }; f`; `git worktree list | while IFS= read -r w; do git -C "$w" status --short; done`.
- **merge**: `for b in a b; do git merge $b; done`; `if true; then gh pr merge 1; fi`; `git worktree list | while read -r w; do git -C "$w" merge x; done`.
- **manual + lý do**: `read -s pw`; `read -p "Password: " p`; `while true; do read -s x; done`; `eval "$cmd"`; vòng lặp chưa đóng (`while true; do ls`); `$cmd arg` (executable là biến); độ sâu vượt giới hạn.
- Không phải merge: `git merge-base --is-ancestor a b`, `git branch --merged`, heredoc commit message chứa chữ "git merge".
- Widget: thẻ với lệnh 40 dòng hiện ≤4 dòng + "Xem đầy đủ"; mở rộng/thu gọn không đổi vị trí cuộn của transcript; người dùng đang cuộn lên đọc không bị kéo xuống khi có thẻ mới/được tự duyệt; dòng "Đã tự duyệt" một dòng, không chứa lệnh đầy đủ.
- Đầu cuối (bridge giả như 047): phát `permission.requested` Bash với lệnh trong ảnh, Auto access bật → `POST /permissions/{id}/reply` `decision=once` đúng một lần, thẻ biến mất, transcript không thêm khối dài.
- Test cũ 019/040/047 xanh.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo nêu bảng lệnh mẫu → phân loại, và ghi rõ lệnh trong ảnh được tự duyệt.

## Ngoài phạm vi
- Phân tích shell đầy đủ theo POSIX (chỉ cần đủ cho các cấu trúc điều khiển phổ biến, lỗi thì manual kèm lý do); tự duyệt khi app ở nền/đóng (task khác).
