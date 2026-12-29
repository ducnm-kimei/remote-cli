---
id: "104"
title: Giữ prompt cache khi tiếp tục phiên CLI từ terminal sang app
phase: 6
depends: []
---

## Mục tiêu

Đo được: phiên Claude chuyển terminal → app sau 10 giây chỉ đọc cache 23k, ghi lại 173k. Tìm nguyên nhân và giảm; kiểm tra cả các CLI khác.

## Phạm vi

`bridge/rc_bridge.py`, `bridge/tests`, `docs/multi-cli`.

## Yêu cầu chi tiết

1. Thử trên phiên nhỏ trong thư mục tạm, bật tắt từng cờ (`-p`, `--strict-mcp-config`, `--mcp-config`, `--permission-prompt-tool`), so `cache_creation`/`cache_read`. Giới hạn số lần gọi thật.
2. Chỉ sửa nếu không làm mất khả năng duyệt quyền hay nới quyền. Không sửa được thì ghi kết quả vào docs.

## Tiêu chí nghiệm thu

- Bảng số liệu trước/sau trong docs; `scripts/verify.sh` xanh.
