---
id: "055"
title: "[HUỶ] Đơn giản hoá danh sách session — coi như chỉ thao tác trên app"
phase: 6
depends: ["048", "052"]
status: cancelled
---
## Đã huỷ (người dùng 2026-12-06)
Giả định "người dùng chỉ thao tác trên app" **sai**. Người dùng vẫn SSH vào server và tự gọi CLI (Claude, agy, opencode) trực tiếp, workflow cũng tự sinh phiên; app **phải thấy và điều khiển được cả các phiên đó**. Vì vậy KHÔNG được gỡ nhãn "Đang chạy ở terminal", banner "chỉ xem", hộp xác nhận "vẫn gửi?", poll lịch sử cho phiên live, hay các tín hiệu sống của 048/052.

Mục tiêu gốc của 055 (danh sách bớt lộn xộn, nhãn đúng) được giải quyết bằng:
- **056** — nhận diện đúng phiên đang chạy (terminal/SSH, workflow headless, app) và gửi tin có xác nhận.
- **057** — tự lưu trữ phiên Claude/agy không hoạt động sau 5 phút.

Không chạy task này. Nhánh/worktree `task/055` (bản làm dở đã gỡ UI terminal) bỏ đi, không merge.
