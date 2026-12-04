---
id: "015"
title: Sửa lỗi phát hiện khi test máy thật (vòng lặp — mở cho tới khi hết lỗi)
phase: 5
depends: ["013"]
---
## Cách làm việc của task này
Task này **mở liên tục**: mỗi vòng Claude ghi thêm lỗi người dùng phát hiện khi test máy thật (iPhone 14 Pro, iOS 27; iPhone 16 Pro Simulator) vào `.runs/015/review-K.md`. Mỗi vòng chỉ sửa đúng các lỗi được liệt kê, giữ thay đổi nhỏ, có test cho từng lỗi.

## Lỗi vòng 1
1. **Bàn phím không ẩn**: khi đang gõ (ô nhập chat, form server, ô tìm kiếm…) mà chạm ra ngoài vùng nhập, chuyển tab (Connect/Chat/Usage), đổi màn (push/pop), hoặc kéo danh sách → bàn phím vẫn hiện. Yêu cầu:
   - Chạm ra ngoài ô nhập → ẩn bàn phím (một cơ chế toàn cục ở shell/app, vd. `GestureDetector`/`TapRegion` `onTapOutside` → `FocusManager.instance.primaryFocus?.unfocus()`), không làm hỏng chạm vào nút/ô khác.
   - Chuyển tab hoặc điều hướng sang màn khác → unfocus trước.
   - Danh sách cuộn (chat, session, server) dùng `keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag`.
   - Test widget: focus ô nhập → chạm ra ngoài → không còn focus; focus → đổi tab → không còn focus.
2. **Sai tên người dùng bị báo nhầm "Không tới được host"**: với host dùng Tailscale SSH, user không hợp lệ → server đóng kết nối ngay **sau** khi đã xác minh host key. Khi socket đóng/handshake lỗi **sau** bước host key (đã nhận host key từ server), phân loại là lỗi đăng nhập: "Server đóng kết nối khi đăng nhập — kiểm tra tên người dùng hoặc quyền SSH." (step = đăng nhập SSH), không phải `hostUnreachable`. Test đơn vị cho cả hai trường hợp (trước/sau host key). Đã kiểm chứng: `RC_SSH_USER=no-such-user-x` tới 100.127.166.37 hiện báo sai.

## Phạm vi file
`app/lib/**` và `app/test/**` liên quan trực tiếp tới lỗi của vòng; không đổi dependency.

## Tiêu chí nghiệm thu (mỗi vòng)
1. `scripts/verify.sh` xanh.
2. `flutter build ios --simulator --debug` thành công.
3. Không test nào chờ vô hạn (dùng `pump(Duration)` khi có spinner/stream).
