# 113: Test bridge không được đọc/ghi dữ liệu tài khoản thật của người chạy

## Bối cảnh
Chạy `scripts/verify.sh` từ một phiên do Claude Code hoặc rc-bridge khởi chạy thì
môi trường có `CLAUDE_CONFIG_DIR` trỏ vào `~/.claude` thật. Test dùng HOME tạm
nhưng vẫn theo biến này, nên hàng chục test fail (riêng `test_session_links`:
6 failure, 22 error) và có thể ghi vào dữ liệu thật. Trong môi trường sạch,
toàn bộ suite trên `main` (a11339e) pass.

Ngoài ra `CLAUDE_CODE_SESSION_ID` đè lên `RC_OPENER` làm sai quan hệ cha–con trong
test nohup, và `PATH` của phiên chứa `link-bin` với wrapper trỏ tới CLI thật.

## Yêu cầu
- Trước khi chạy, test gỡ biến `ANTHROPIC_*`, `CLAUDE*`, `CODEX_*`, `RC_*` (giữ
  `RC_BRIDGE_*` để bật smoke test thật) và bỏ `link-bin` khỏi `PATH`.
- Không đổi hành vi của bridge: sản phẩm vẫn tôn trọng `CLAUDE_CONFIG_DIR`.

## Tiêu chí nghiệm thu
- `scripts/verify.sh` xanh khi chạy trong phiên có `CLAUDE_CONFIG_DIR`.
- Có test chứng minh import helper chung sẽ gỡ các biến đó.
