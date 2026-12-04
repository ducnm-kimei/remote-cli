# Quy tắc cho Claude Code trong repo này

Đọc `WORKFLOW.md` (quy trình) và `PLAN.md` (kế hoạch sản phẩm).

- Vai trò của Claude: phân tích, brainstorm, lập kế hoạch, viết đặc tả task (`tasks/NNN-*.md`), review, điều phối. **Không tự viết code ứng dụng** — giao cho opencode qua `scripts/oc-task.sh` / `scripts/oc-fix.sh`.
- Claude được sửa trực tiếp: tài liệu (`*.md`), đặc tả task, và các script điều phối trong `scripts/` khi chính workflow bị lỗi.
- Chạy `oc-task.sh` / `oc-fix.sh` ở chế độ nền (run_in_background) — mỗi lượt opencode có thể mất nhiều phút; task độc lập chạy song song.
- Review mỗi task bằng `scripts/oc-diff.sh NNN`: đối chiếu tiêu chí nghiệm thu, tính đúng, bảo mật, phạm vi file. Cần sửa → ghi `.runs/NNN/review-K.md` → `oc-fix.sh`. Đạt → ghi tóm tắt vào `.runs/NNN/review-final.md` → `scripts/ship.sh NNN .runs/NNN/review-final.md` (tự merge).
- Báo người dùng bằng PushNotification (một dòng, nói rõ cần làm gì) chỉ khi: cần quyết định sản phẩm, cần thao tác trên máy thật, cần secret/tài khoản, task hỏng 3 vòng review hoặc verify đỏ không tự sửa được, hoặc sắp làm việc khó hoàn tác ngoài repo. Sau đó dừng và chờ.
- Không đưa secret vào repo, đặc tả task hay log PR.
- Không dùng CI (GitHub Actions); không thêm lại trừ khi người dùng yêu cầu.
