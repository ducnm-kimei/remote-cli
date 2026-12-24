---
id: "087"
title: Phát hành rcc theo app — tự cài, cập nhật, gỡ trên Ubuntu và macOS
phase: 6
depends: ["072"]
---
## Yêu cầu
1. Đóng gói `rcc` làm asset; khi kết nối thì tải lên theo hash, thay nguyên tử (như `app/lib/core/bridge/bootstrap.dart`) vào `~/.local/share/remote-cli/rcc/rcc.py`, lệnh `~/.local/bin/rcc`. Không đè file không do mình tạo.
2. Python >= 3.8; macOS không được làm bật hộp thoại cài Command Line Tools. Thiếu/lỗi: báo rõ, chức năng khác vẫn chạy.
3. Alias `claude`/`agy`/`opencode` chỉ khi người dùng đồng ý (API cho app gọi): Ubuntu `~/.bashrc`, `~/.zshrc`; macOS `~/.zshrc`, `~/.bash_profile`. Dùng khối `# >>> remote-cli >>>` của `server/install.sh`, không nhân đôi, không đè alias người dùng.
4. Báo khi `~/.local/bin` chưa có trong PATH. `server/uninstall.sh` gỡ rcc, alias, socket.
## Kiểm thử và nghiệm thu
Test với HOME tạm cho cả hai nền tảng: cài lần đầu, lần hai, cập nhật, file lạ trùng tên, gỡ. Thử thật trên một Ubuntu và một macOS; chưa thử được thì ghi rõ. `scripts/verify.sh` xanh.
