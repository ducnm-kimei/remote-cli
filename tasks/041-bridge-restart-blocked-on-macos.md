---
id: "041"
title: Không khởi động lại được rc-bridge trên macOS ("Không xác minh được tiến trình python3 rc_bridge.py trên cổng 4097")
phase: 6
depends: ["027"]
---
## Bối cảnh (người dùng 2026-12-06, ảnh chụp màn hình app)
Màn Chat hiện "Mac: Không xác minh được tiến trình python3 rc_bridge.py trên cổng 4097.", không mở được session Claude, không đăng nhập Claude được trong app.

**Nguyên nhân đã tái hiện trên Mac này**: `python3 ~/.local/share/remote-cli/bridge/rc_bridge.py --check-listener --port 4097` → exit **73**.
- Bridge cũ (PID đang chạy từ 2026-12-05 22:48) có `ps -o command=` là `/Applications/Xcode.app/.../Python.app/Contents/MacOS/Python <script> --port 4097`: `/usr/bin/python3` của Xcode/CLT trên macOS tự re-exec sang `Python.app/.../MacOS/Python`, nên `argv[0]` không còn là `python3`.
- `is_bridge_command()` (`bridge/rc_bridge.py` ~2161) chỉ chấp nhận `Path(args[0]).name` khớp `python3(\.\d+)?` → từ chối → `manage_listener` trả 73 → app (`app/lib/core/bridge/bootstrap.dart` `restartSafely`) ném `port_occupied`.
- Hệ quả: bridge trên server khác bản trong repo (file triển khai ≠ repo) nhưng app không thể dừng bridge cũ để chạy bản mới → bridge cũ (chưa có sửa 034 về đăng nhập, v.v.) vẫn chạy mãi, app báo lỗi, không thao tác được Claude. Đây là nguyên nhân chính của lỗi "không đăng nhập/không mở được phiên Claude" người dùng gặp.

## Yêu cầu
1. `is_bridge_command` nhận diện đúng bridge khi `argv[0]` là interpreter Python bất kỳ của macOS/Linux: `python3`, `python3.N`, `python`, `Python` (macOS `Python.app/Contents/MacOS/Python`), đường dẫn tuyệt đối tuỳ ý. **Giữ chặt điều kiện an toàn**: đối số thứ hai phải đúng đường dẫn tuyệt đối của script này, tuỳ chọn còn lại chỉ `--port <port>` (hoặc rỗng với 4097); không khớp đường dẫn script/tiến trình lạ trên cổng → vẫn trả 73, không kill. Không dùng pkill/pattern rộng.
2. Ưu tiên định danh bằng cách chắc hơn nếu có thể (vd so `cwd`/đường dẫn thực qua `lsof -p`), nhưng chỉ khi không làm yếu điều kiện ở mục 1.
3. App (`bootstrap.dart`): khi `check-listener` trả 73, thông báo hướng dẫn rõ (có cổng, nguyên nhân khả dĩ, cách xử lý thủ công an toàn) thay vì chỉ nêu "không xác minh được"; không tự kill tiến trình lạ.
4. Sau sửa, kết nối lại tới Mac này tự thay bridge cũ bằng bản mới (upload → restart → health), giữ nguyên phiên bản/giao thức.
5. Ghi cơ chế (macOS re-exec sang `Python.app`) vào `docs/multi-cli/DESIGN.md`.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/**`, `app/lib/core/bridge/bootstrap.dart`, test tương ứng, `docs/multi-cli/DESIGN.md`.

## Kiểm thử
- Python: `is_bridge_command` với `"/Applications/Xcode.app/.../Python.app/Contents/MacOS/Python <script> --port 4097"`, `python3`, `python3.9`, `/usr/bin/python3` → True; script khác, port khác, thêm đối số lạ, `sh -c "... rc_bridge.py ..."`, `vim rc_bridge.py` → False. Tiến trình thật: chạy bridge bằng `/usr/bin/python3` trên cổng thử (khác 4097, HOME tạm) rồi `--check-listener`/`--stop-listener` thành công trên macOS.
- Dart: `restartSafely` với exit 73 → thông báo hướng dẫn; exit 0 → dừng và tiếp tục.
- Thật: trên Mac này đưa bản bridge mới lên và thay bridge cũ **chỉ sau khi báo người dùng** (đang có phiên chạy); nếu không, kiểm thử bằng cổng/HOME tạm.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo xác nhận `--check-listener` trả 0 trên tiến trình bridge macOS chạy bằng `/usr/bin/python3`.
