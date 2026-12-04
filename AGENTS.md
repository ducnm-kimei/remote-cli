# Hướng dẫn cho agent thực thi (opencode)

Bạn là agent viết code cho dự án **remote-cli**: app Flutter điều khiển opencode qua SSH.
Bối cảnh đầy đủ: `PLAN.md`. Quy trình: `WORKFLOW.md`.

## Luật bắt buộc

1. Chỉ làm đúng task được giao trong prompt. Chỉ sửa file thuộc "Phạm vi" của task.
2. Bạn đang ở trong một git worktree riêng. **Không** chạy `git push`, `git checkout` sang nhánh khác, `git reset --hard`, `gh pr …`, hay đọc/sửa file ngoài thư mục hiện tại (kể cả bằng đường dẫn tuyệt đối tới checkout chính của repo).
3. **Không commit** — script điều phối sẽ commit.
4. **Kiểm tra tiết kiệm lượt** (mỗi lượt model rất chậm và provider giới hạn ~100 lượt/phiên):
   - Trong lúc sửa: chỉ chạy `flutter analyze` và **test của file liên quan** (`flutter test test/<đường dẫn>`), không chạy cả bộ.
   - Chạy `scripts/verify.sh` **một lần ở cuối**; chỉ chạy lại nếu nó đỏ và bạn đã sửa. Smoke/build iOS: mỗi thứ một lần ở cuối (sau verify xanh).
   - Đọc file một lần, nhớ nội dung; không đọc lại file vừa sửa để "kiểm tra".
   - Dùng todowrite lập danh sách bước ngay từ đầu và cập nhật khi xong mỗi bước.
   - Nếu không thể xanh, ghi rõ lý do.
5. Không đưa secret (API key, private key, mật khẩu) vào code, test hay log.
6. Không thêm dependency ngoài danh sách trong `PLAN.md` mục 6 trừ khi task cho phép; nếu bắt buộc, nêu lý do trong báo cáo.
7. Kết thúc bằng một báo cáo ngắn dạng:

```
## Báo cáo
- Đã làm: …
- File thay đổi: …
- Kiểm tra: verify.sh xanh/đỏ (kèm lỗi nếu đỏ)
- Còn lại / rủi ro: …
```

## Quy ước code

- Flutter/Dart: theo `flutter analyze` (lints mặc định + `package:flutter_lints`), null-safety, `riverpod` cho state, file `snake_case.dart`.
- Ưu tiên code nhỏ, rõ ràng; có unit test cho logic thuần (parser SSE, reducer state, backoff…).
- Shell: `#!/usr/bin/env bash`, `set -euo pipefail`, qua `shellcheck`.
- Comment và tên biến bằng tiếng Anh; chuỗi hiển thị trong app bằng tiếng Việt.
