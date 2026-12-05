---
id: "030"
title: Adapter Antigravity (agy) trong rc-bridge
phase: 6
depends: ["028"]
---
## Bối cảnh
Xem `docs/multi-cli/DESIGN.md`. Antigravity CLI `agy` (cài `curl -fsSL https://antigravity.google/cli/install.sh | bash` → `~/.local/bin/agy`) có headless `agy -p ... --output-format json`, cần đăng nhập tương tác một lần, headless cần luật quyền tường minh.

## Yêu cầu
1. **Khảo sát trước khi code** (cài `agy` vào HOME tạm trên máy dev nếu được; nếu không đăng nhập được thì chỉ khảo sát `--help`, cấu trúc thư mục, định dạng output): session lưu ở đâu, có resume/stream không, cách cấu hình quyền headless, cách kiểm tra đăng nhập. Ghi kết quả vào mục Antigravity của `docs/multi-cli/DESIGN.md`.
2. Cài adapter `antigravity` trong bridge theo đúng giao thức v1: phát hiện/phiên bản/đăng nhập, danh sách + lịch sử session (nếu CLI lưu được), gửi (stream nếu CLI hỗ trợ, nếu không thì phát sự kiện theo khối khi xong), dừng, quyền (map theo cơ chế của agy; nếu không có cơ chế hỏi quyền thì dùng luật quyền cấu hình sẵn và báo trong `/info` `capabilities`).
3. `/info` báo `capabilities` từng backend (`stream`, `resume`, `permissions`, `history`) để app ẩn tính năng không có.

## Phạm vi file
`bridge/**`, `docs/multi-cli/DESIGN.md`, `app/lib/core/bridge/**` (chỉ model capabilities), test.

## Kiểm thử
- Unittest với `agy` giả theo định dạng khảo sát được (fixture thu từ agy thật nếu có, đã rà thông tin cá nhân).
- Nếu có agy thật đã đăng nhập: smoke có điều kiện `RC_BRIDGE_AGY_SMOKE=1`.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. DESIGN.md cập nhật kết quả khảo sát. 3. Báo cáo nêu rõ tính năng nào của Antigravity không hỗ trợ.
