---
id: "111"
title: Cờ Codex unsupported bị kẹt vĩnh viễn; stderr của Codex bị bỏ
phase: 0
depends: ["110"]
---
## Mục tiêu

Một lần bắt tay Codex thất bại (tiến trình thoát, timeout, phản hồi sai) đặt `CodexAdapter.unsupported = True` và không bao giờ xoá tới khi restart bridge. Lỗi thoáng qua vì thế thành lỗi vĩnh viễn. Đồng thời stderr của Codex bị gửi vào `DEVNULL`, nên không biết lý do thất bại.

## Phạm vi

`bridge/rc_bridge.py` (`CodexAdapter`, `CodexRPC`, hằng số Codex), `bridge/tests/test_codex_unsupported_retry.py`.

## Điểm bắt đầu

- `grep -n "unsupported" bridge/rc_bridge.py`: các chỗ gán `self.unsupported = True` và các điểm đọc cờ.
- `CodexAdapter.connect()`: nhánh `if self.rpc ... closed: raise` từng khoá vĩnh viễn.
- `CodexRPC.__init__`: `stderr=subprocess.DEVNULL`.

## Yêu cầu chi tiết

1. `unsupported` là trạng thái có thời hạn: `CODEX_UNSUPPORTED_COOLDOWN = 20` giây kể từ lần thất bại gần nhất, sau đó bridge thử bắt tay lại.
2. RPC đã đóng thì `connect()` tạo tiến trình mới thay vì báo lỗi mãi.
3. Stderr của tiến trình Codex được giữ một đoạn ngắn (tối đa 12 dòng, mỗi dòng 300 ký tự), đã lọc các chuỗi giống khoá/token (`sk-…`, `key-…`, `Bearer …`, chuỗi chữ-số dài 32 ký tự trở lên). Khi bắt tay thất bại, ghi `codex.connect_failed reason=… exit=… stderr=…` vào log bridge.
4. Không đổi chính sách quyền và không đổi thông điệp người dùng nhìn thấy.

## Tiêu chí nghiệm thu

- `python3 -m unittest test_codex_unsupported_retry test_codex_app_server_launch` trong `bridge/tests` xanh.
- Test chứng minh: lỗi thoáng qua không chặn mãi; sau cooldown kết nối lại thành công; log có lý do và không chứa chuỗi bí mật.
- Trên `origin/main` trước khi sửa, các test này fail.
- Không có test mới fail so với baseline `origin/main` (ngoại trừ các flaky đã biết: `test_account_change_discards_an_inflight_auth_result` khi chạy cả bộ).

## Ngoài phạm vi

Lỗi cú pháp/chính sách của Codex (task 110). Dọn tiến trình con khi cập nhật bridge (task 112).
