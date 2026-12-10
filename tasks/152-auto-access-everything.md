---
id: "152"
title: Cờ Auto access và Auto merge được đưa xuống bridge để bridge tự duyệt, không thẻ hỏi, không thông báo
phase: 6
depends: ["147", "148", "150"]
---
## Quyết định của người dùng (10/12/2026)
Giữ **hai công tắc riêng**, người dùng tự bật tay: Auto access và Auto merge. Bật công tắc nào thì app đưa xuống bridge và bridge xử lý.

| Auto access | Auto merge | Yêu cầu thường | Yêu cầu merge |
|---|---|---|---|
| tắt | tắt | hỏi | hỏi |
| bật | tắt | tự duyệt | hỏi |
| tắt | bật | hỏi | tự duyệt nếu yêu cầu **chỉ** làm merge |
| bật | bật | tự duyệt | tự duyệt |

Auto access tự duyệt **mọi** lệnh không phải merge, kể cả lệnh khó, lạ, có vẻ cần mật khẩu hay không phân tích được. Quy định này thay các luật giữ lại duyệt tay của 019/047/050. Thứ được tự duyệt thì không hỏi, không hiện màn hỏi, không thông báo.

Cờ bật theo từng phiên, và **phiên con kế thừa phiên cha**:
- Phiên con (mọi đời, theo quan hệ `session_links` bridge đã ghi) chưa được đặt cờ riêng thì dùng cờ của tổ tiên gần nhất có đặt. Từng công tắc tính độc lập.
- Kế thừa là đang sống: cha bật/tắt sau khi con đã sinh thì con đang theo cha đổi theo.
- Người dùng bật/tắt tay trên phiên con thì giá trị đó thắng, kể cả tắt khi cha bật.
- Không kế thừa ngược lên cha hay sang phiên anh em. Không có quan hệ cha-con được ghi thì không kế thừa; không đoán theo thư mục hay tên.

## Hiện trạng
Việc tự duyệt nằm hoàn toàn ở app (`shouldAutoApprove`). Bridge luôn phát `permission.requested`, nên app ở nền, mất kết nối hay đang đồng bộ thì vẫn hỏi và báo.

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `bridge/README.md`, `app/lib/features/chat/`, `app/lib/core/bridge/`, `app/lib/core/notify/`, `app/test/`.

## Yêu cầu chi tiết
1. Bridge lưu hai cờ theo phiên (bền qua khởi động lại), đặt bằng API đã xác thực, mặc định tắt, có capability để app biết bridge hỗ trợ.
2. Yêu cầu quyền được tự duyệt theo bảng trên (Claude kể cả từ subagent, Codex, Antigravity): bridge cho phép ngay, quyền một lần, không phát `permission.requested`, không vào danh sách chờ, app đóng vẫn chạy.
3. Nhận diện merge ở bridge theo đúng luật app đang dùng (`permission_automation_policy.dart`: `git merge`, `gh pr merge`, `scripts/ship.sh`, công cụ merge, lệnh lồng trong `$(…)`/shell heredoc; dữ liệu chỉ chứa chữ "merge" không tính). Bridge và app dùng chung một bộ ca kiểm thử để không lệch nhau.
4. Bật cờ lúc đang có yêu cầu chờ thuộc diện tự duyệt → duyệt luôn, gỡ thẻ và thông báo. Tắt cờ → yêu cầu kế tiếp hỏi lại.
5. App: gửi cả hai cờ lên bridge khi bật/tắt; cờ đã bật sẵn trên máy được đẩy lên khi kết nối. Gửi không được thì báo rõ, không giả như bridge đã nhận. Chuyển tài khoản/handoff giữ cờ như hiện nay.
6. Backend không đi qua bridge (OpenCode) hoặc bridge cũ: app tự duyệt theo cùng bảng khi đang mở. Màn bật cờ nói rõ trường hợp này chỉ tự duyệt khi app mở.
7. **Câu hỏi** cần người dùng chọn/trả lời (AskUserQuestion, question) không phải yêu cầu quyền: vẫn hiện như cũ. Luật `deny` của chính CLI giữ nguyên.
8. Bridge chỉ log số lượng, không log lệnh hay đối số.
9. Bridge lưu mỗi công tắc ba trạng thái (bật, tắt, chưa đặt) và trả cờ **đang hiệu lực** cho app; công tắc trên phiên con hiện đúng trạng thái đó và ghi rõ "theo phiên cha". Quan hệ được ghi sau khi con đã chạy thì yêu cầu đang chờ của con được xét lại. Với backend không qua bridge, app áp cùng luật kế thừa.

## Tiêu chí nghiệm thu (kiểm tra được)
- Bridge, không có app nào kết nối, từng dòng của bảng trên cho kết quả đúng; trường hợp tự duyệt không phát `permission.requested`.
- Auto access bật, Auto merge tắt: `eval "$X"`, `read -s pw` được `allow`; `git merge x`, `echo $(git merge x)`, `gh pr merge 1` vẫn hỏi.
- Cờ tắt hoặc phiên khác không phải con cháu: vẫn hỏi như cũ.
- Cha bật → con và cháu được tự duyệt; cha tắt → hỏi lại; con tự tắt khi cha bật → con hỏi; con bật → cha và anh em vẫn hỏi.
- Hai cờ còn sau khi tạo lại Bridge trên cùng DB.
- App: yêu cầu thuộc diện tự duyệt → không thẻ, không thông báo; câu hỏi vẫn hiện.
- Test cũ chỉ được sửa ở chỗ trái với quyết định mới; liệt kê trong báo cáo.

## Ngoài phạm vi
Hộp thoại quyền hiện trong terminal của phiên nền/`claude attach`; chế độ quyền của CLI chạy ngoài bridge.
