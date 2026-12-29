---
id: "107"
title: Quản lý tài khoản Codex trên server giống Claude (đăng xuất, thêm, đổi, ẩn/bỏ)
phase: 6
depends: ["099"]
---

## Mục tiêu

Người dùng muốn quản lý tài khoản Codex từ app như Claude (037, 075): thẻ tài khoản ở màn kết nối, thêm tài khoản mới, đăng nhập bằng mã thiết bị, đăng xuất, ẩn/bỏ, chọn tài khoản khi tạo session.

## Phạm vi

`app/lib`, `app/test`, `bridge/rc_bridge.py`, `bridge/tests`, `docs/multi-cli/CODEX.md`. Không thêm dependency.

## Yêu cầu

- Khảo sát trước cách tách tài khoản của Codex (ví dụ `CODEX_HOME`); không hỗ trợ thì chỉ làm đăng xuất/đăng nhập lại và ghi lý do.
- Đăng xuất phải xác nhận; không ngắt lượt đang chạy; không đọc hay log credential. Không đụng tài khoản mặc định của người dùng ngoài thao tác họ bấm.
- Chỉ test bằng fixture/fake.

## Tiêu chí nghiệm thu

`scripts/verify.sh` xanh; hành vi Claude/opencode/Antigravity không đổi.
