---
id: "119"
title: Hỗ trợ giao thức Codex 0.174.0 và không coi mọi phiên Codex là đang chạy
phase: 1
depends: ["116"]
---
## Vấn đề (server thật)
1. Bridge chỉ bật phiên Codex khi SHA-256 của `codex_app_server_protocol.v2.schemas.json` đúng bản 0.161.0 (`CODEX_SCHEMA_SHA256`). Server chạy 0.174.0 nên app không thấy phiên Codex nào.
2. `CodexProvider.external` coi một tiến trình `codex` không rõ ID phiên là đang giữ **mọi** thread. Server luôn có `codex app-server daemon ...` và `codex app-server --listen unix://...` thường trực cùng nhiều `codex exec` không rõ ID, nên mọi thread bị coi là đang chạy và không bao giờ được lưu trữ.

## Dữ liệu
Schema của cả hai phiên bản nằm ngoài worktree, chỉ được đọc:
`/Users/nguyenduc/Workspace/remote-cli/.runs/119-input/schema-0.161.0/` và `.../schema-0.174.0/`
SHA-256 của file v2: 0.161.0 `62f227e897351f20fe8b8984341512d1cc4ebf42def4487bc65d36fb7c40bba6`, 0.174.0 `d60a49a16685d533adca034f43a5782668c1fc67f752fd774482dd5b838adea6`.
Máy này chỉ có codex 0.161.0.

## Yêu cầu
1. Đối chiếu **từng** method, tham số, trường trả về, notification và server request mà bridge đang dùng giữa hai schema; ghi bảng khác biệt vào `docs/multi-cli/CODEX.md`.
2. Chấp nhận cả hai phiên bản (danh sách hash đã khảo sát, mỗi hash gắn tên giao thức); sửa chỗ khác nhau. Hash lạ vẫn bị từ chối như cũ. Không nới lỏng chính sách quyền/sandbox (`approvalPolicy`, `sandbox`); nếu 0.174.0 đổi ý nghĩa của chúng thì chọn giá trị chặt hơn và ghi rõ.
3. `external`: tiến trình `codex app-server` (daemon/listener) không giữ thread nào. Tiến trình không rõ ID chỉ giữ các thread cùng thư mục làm việc; không đọc được thư mục thì mới coi là giữ tất cả. Áp dụng nhất quán cho hiển thị, quyền ghi và tự lưu trữ.
4. Test cho cả hai hash và cho từng trường hợp tiến trình ở mục 3 (dùng `fake_codex.py`).

## Ngoài phạm vi
App Flutter, quản lý tài khoản Codex (task 107), đăng nhập Codex.

## Phạm vi file
`bridge/rc_bridge.py` (chỉ phần Codex), `bridge/tests/`, `docs/multi-cli/CODEX.md`. Task khác đang sửa phần quan hệ phiên trong cùng file: **không đụng** `SessionLinks` hay đường dò quan hệ.
Không chạy `scripts/verify.sh` (script tự chạy sau khi bạn xong). Không đưa địa chỉ máy hay secret vào code, tài liệu, test.
