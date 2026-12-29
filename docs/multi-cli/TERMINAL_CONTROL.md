# Điều khiển phiên terminal từ app (queue + rcc) — Ubuntu và macOS

Chốt 2026-12-07. Không tmux, không daemon chung.

## Thành phần
- `rcc <claude|agy|opencode> [args]`: một file Python, mỗi phiên terminal một tiến trình. claude/agy chạy trong pty, mở unix socket riêng. `opencode` thì exec `opencode attach` vào server chung. Lệnh không tương tác (`-p`, `run`, subcommand) hoặc stdin không phải tty: exec thẳng.
- Queue trong bridge: SQLite, trạng thái queued → sending → delivered / cancelled / failed. Không tự gửi lại khi không biết đã giao hay chưa (hỏi người dùng).
- App: "Gửi khi rảnh" (mặc định), "Dừng và gửi ngay" (xác nhận), xem/huỷ tin chờ.
- Không gõ khi chờ quyền/câu hỏi, có chữ gõ dở, hoặc không chắc trạng thái.

## Khác biệt nền tảng
| Mục | Ubuntu | macOS |
|---|---|---|
| Python | `python3` hệ thống, >= 3.8 | `python3`; kiểm tra bằng lệnh không bật hộp thoại cài Command Line Tools |
| Cài file | `~/.local/share/remote-cli/rcc/rcc.py`, lệnh `~/.local/bin/rcc` | như Ubuntu |
| PATH | `~/.profile` chỉ thêm `~/.local/bin` khi đăng nhập lại | zsh không tự thêm |
| Alias (chỉ khi đồng ý) | `~/.bashrc`, `~/.zshrc` nếu có | `~/.zshrc`, `~/.bash_profile` |
| Socket | `~/.local/state/remote-cli/rcc/` (0700), tên ngắn; đường dẫn < 108 byte | như Ubuntu; < 104 byte; quá dài thì `/tmp/rc-<uid>/` kiểm tra chủ sở hữu và quyền |
| Chống PID tái dùng | `/proc/<pid>/stat` | `ps -o lstart=` với `LC_ALL=C`, chú ý UTC (task 052) |

Alias dùng khối đánh dấu `# >>> remote-cli >>>` sẵn có trong `server/install.sh`; chạy lại không nhân đôi; không đè alias/lệnh `rcc` của người khác. Alias không áp dụng cho shell không tương tác nên script `claude -p` không đổi.

## Thứ tự
| Task | Nội dung | Phụ thuộc |
|---|---|---|
| 071 | Chặn gửi khi terminal bận (hết lỗi "CLI đã đóng"), tiếp quản khi nghỉ | — |
| 072 | `rcc` lõi + queue và API trong bridge | 071 |
| 087 | Phát hành theo app, cài/cập nhật/gỡ trên Ubuntu và macOS | 072 |
| 088 | UI app: hai nút gửi, tin chờ, bật alias | 072, 087 |

## Nghiệm thu chung (chạy trên cả Ubuntu và macOS)
Gửi một dòng/nhiều dòng/tiếng Việt; gửi khi bận; Dừng và gửi; đang chờ quyền; đang gõ dở; đổi cỡ cửa sổ; Ctrl+C; thoát trả lại terminal; đóng cửa sổ/rớt SSH; bridge restart giữ queue; `rcc` bản cũ với bridge mới; cài hai lần; gỡ sạch; RAM <= 15 MB, CPU rảnh < 0,1%.

## Rủi ro và điều chưa kiểm chứng
- Nhận biết "đang gõ dở" chưa có cách chắc chắn; làm thử trước trong 072, không đạt thì giữ tin và để người dùng bấm gửi.
- Esc để dừng chưa thử trên claude/agy.
- agy chưa kiểm được trả lời (tài khoản không đủ điều kiện).
- Mới đo bản tối giản trên macOS; chưa thử gì trên Ubuntu.
- Phiên mở không qua `rcc` chỉ xem/tiếp quản.
