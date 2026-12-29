---
id: "103"
title: Nén ngữ cảnh từ app cho mọi CLI khi phiên quá lớn
phase: 6
depends: ["102"]
---

## Mục tiêu

Khi phiên vượt ngân sách, người dùng giảm được context ngay trong app, với mọi CLI.

## Phạm vi

`app/lib`, `app/test`, `bridge/rc_bridge.py`, `bridge/tests`, `docs/multi-cli`. Không thêm dependency.

## Yêu cầu chi tiết

1. Cảnh báo vượt ngân sách có hành động "Nén" bên cạnh bàn giao sang phiên mới.
2. Dùng cơ chế gốc của từng CLI (OpenCode summarize, Claude `/compact`, tương đương của CLI khác). Phải xác minh nó chạy được ở chế độ bridge dùng; không được thì ẩn kèm lý do, không giả lập.
3. Không tự nén khi người dùng chưa bấm; chặn khi phiên đang bận.

## Tiêu chí nghiệm thu

- Test fake cho từng backend được bật hoặc tắt; `scripts/verify.sh` xanh.
