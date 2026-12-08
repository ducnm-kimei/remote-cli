---
id: "110"
title: Codex 0.161 từ chối cờ approval_policy nên app không kết nối được Codex
phase: 0
depends: []
---
## Mục tiêu

Bridge khởi chạy `codex app-server` với `-c approval_policy="untrusted"`. Codex 0.161.0 (phiên bản bridge ghim) bỏ khoá này và thoát ngay, nên `initialize` không bao giờ có phản hồi. Hệ quả: Codex hiện "Giao thức Codex chưa được hỗ trợ" trên mọi máy.

## Phạm vi

`bridge/rc_bridge.py` (`CodexRPC.__init__`), `bridge/tests/test_codex_app_server_launch.py`.

## Điểm bắt đầu

- `bridge/rc_bridge.py`: `class CodexRPC`, `subprocess.Popen([binary, "-c", 'approval_policy=...'])`.
- Chính sách quyền đã được gửi theo từng request: `approvalPolicy: "untrusted"` tại `thread/start` và `turn/start` (`grep -n approvalPolicy bridge/rc_bridge.py`).

## Yêu cầu chi tiết

1. Bỏ `-c approval_policy="untrusted"` khỏi argv khởi chạy Codex. Giữ `approvals_reviewer="user"` và `sandbox_mode="read-only"`.
2. Không đổi chính sách quyền: `thread/start` vẫn kiểm tra phản hồi `approvalPolicy == "untrusted"`.

## Tiêu chí nghiệm thu

- `python3 -m unittest test_codex_app_server_launch` trong `bridge/tests` xanh.
- Test chứng minh bản cũ (argv có `approval_policy`) thất bại, bản mới kết nối được `initialize`.
- Không có test nào trong `bridge/tests` mới fail so với `origin/main` (baseline 50 FAIL, 13 ERROR đã biết).

## Ngoài phạm vi

Cờ `unsupported` bị kẹt và việc ghi stderr của Codex (task 111). Việc dọn tiến trình con (task 113).
