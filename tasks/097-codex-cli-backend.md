---
id: "097"
title: Codex CLI: khảo sát, phát hiện, cài đặt và đăng nhập
phase: 6
depends: ["096"]
---

## Mục tiêu

Thêm Codex CLI làm backend thứ tư (`AgentBackendId`). Phần 1/3: khảo sát giao thức, rồi để người dùng cài và đăng nhập Codex từ app.

## Phạm vi

`app/lib`, `app/test`, `app/assets/cli`, `bridge/rc_bridge.py`, `bridge/tests`, `docs/multi-cli`. Không thêm dependency.

## Yêu cầu chi tiết

1. Khảo sát trước khi viết code: `codex app-server` (CLI ghi là experimental; sinh schema bằng `generate-json-schema`), `codex exec --json`, resume, lịch sử phiên, approval, đăng nhập. Máy phát triển có `codex-cli 0.161.0`. Ghi vào `docs/multi-cli/CODEX.md`: giao diện chọn cho 098/099, phiên bản tối thiểu, cách xử lý khi phiên bản cũ hơn hoặc giao thức lạ (báo rõ và tắt điều khiển, không đoán).
2. Phát hiện Codex đã cài, phiên bản và trạng thái đăng nhập (`codex login status`).
3. Tự cài khi server chưa có, chỉ khi người dùng bấm: nguồn chính thức của OpenAI; ưu tiên cách không cần Node và sudo nếu nguồn chính thức có, nếu không thì dùng npm và báo rõ khi thiếu Node. Hiện tiến độ và lỗi, chạy lại an toàn, kiểm tra `codex --version` sau cài, không ngắt phiên của CLI khác.
4. `installable_backend.dart` đang chọn binary/script bằng phép "Claude hoặc Antigravity": đổi sang `switch` đủ nhánh. Rà các chỗ tương tự trong app và bridge.
5. Đăng nhập chỉ bằng tài khoản ChatGPT qua mã thiết bị (`auth.openai.com/codex/device`); xử lý huỷ, hết hạn, thử lại.
6. Có logo, nhãn; Codex hiện ở onboarding và cài đặt CLI. Chức năng phiên chưa có thì tắt qua `BackendCapabilities`.
7. Server không có Codex, bridge cũ với app mới, và bridge mới với app cũ đều không làm hỏng CLI khác.

## Tiêu chí nghiệm thu

- Test fake cho phát hiện; cài thành công, lỗi, thiếu điều kiện, chạy lại; đăng nhập thành công, huỷ, hết hạn.
- Test tương thích bridge/app cũ và mới.
- Hành vi opencode, Claude Code, Antigravity không đổi; `scripts/verify.sh` xanh.
- Chỉ dùng fixture/fake; không đọc credential hay transcript thật; không đưa secret hoặc mã đăng nhập vào log, test.

## Ngoài phạm vi

Danh sách phiên và chat (098), quyền và tính năng nâng cao (099), đăng nhập API key, nhiều tài khoản, bàn giao phiên với CLI khác.
