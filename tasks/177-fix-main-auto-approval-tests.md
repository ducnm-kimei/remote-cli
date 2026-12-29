---
id: "177"
title: Sửa 18 test Flutter đỏ sẵn trên main quanh tự duyệt quyền
phase: 6
depends: []
model: deepseek
---

## Mục tiêu

`scripts/verify.sh` trên `origin/main` đang đỏ vì 18 test Flutter, chặn mọi lần ship (task 176 bị kẹt vì vậy). Làm cho chúng xanh bằng cách sửa **đúng phía sai**: code hoặc test.

Lỗi đo ngày 2026-12-18 trên `origin/main` (cùng 18 test, không phụ thuộc task 176):

- `app/test/core/bridge/codex_parity_test.dart` (6 test: "Codex auto access=… merge=… never replies from the app", "pauses automatic approval during bridge reconnect…", "unparsed Codex operations remain available for manual approval"): `Expected: empty`, thực tế app vẫn gửi trả lời quyền.
- `app/test/features/chat/auto_approval_progress_test.dart` (11 test): `Expected: <1>`, `Actual: <0>`, tiến độ tự duyệt không được ghi.
- `app/test/features/chat/bridge_chat_golden_test.dart:270` (1 test): không tìm thấy chữ "Chưa tự duyệt: Auto access và Auto merge…".

## Phần 2: 5 test bridge đỏ sẵn trên main

`scripts/verify.sh` còn đỏ vì 5 test Python, lặp lại ổn định khi chạy riêng (`cd bridge/tests && python3 -m unittest <test>`):

- `test_automation.AutomationTest.test_relation_recorded_after_a_pending_request_rechecks_it`: `'deny' != 'allow'`.
- `test_headless.HeadlessTest.test_app_busy_and_descendants_are_excluded`: `'liveKind' unexpectedly found`.
- `test_hidden_sessions.HiddenSessionTest.test_unknown_id_still_returns_404`: PATCH trả 200 thay vì 404.
- `test_multi_account.MultiAccountTest.test_native_subagent_scan_keeps_account_and_project_ownership_without_inference`: tập kết quả thiếu phần tử.
- `test_worker_scale.WorkerScaleTest.test_one_pass_is_bounded_and_uses_batched_connections`: `8 not less than or equal to 4` kết nối.

Áp dụng đúng yêu cầu 1–4 bên dưới cho cả 5 test này (tìm commit gây đỏ, sửa phía sai, không xoá/skip/nới test, ghi bảng nguyên nhân). Đây là lỗi bảo mật/quy mô tiềm tàng (tự duyệt sai quyết định, PATCH id lạ trả 200, số kết nối vượt giới hạn): nếu là hồi quy, sửa code bridge.

## Yêu cầu chi tiết

1. Xác định nguyên nhân gốc từng nhóm bằng `git log`/`git bisect` trên `origin/main`: commit nào làm đỏ, và hành vi nào là đúng. Nguồn chuẩn về tự duyệt: đặc tả `tasks/167-auto-access-bridge-side-all-cli.md`, `tasks/170-auto-access-managed-bridge-upgrade.md`, `tasks/171-auto-access-verify-regressions.md` (đọc nếu có; nếu không có file thì theo commit message của các task đó).
2. Nếu hành vi app đã đổi **có chủ đích** theo các task trên: sửa test cho khớp hành vi mới, giữ nguyên ý kiểm tra an toàn của test (ví dụ: app không được tự trả lời khi bridge đã giữ việc tự duyệt). Không xoá test, không `skip`, không nới điều kiện chỉ để xanh.
3. Nếu là hồi quy (code sai): sửa code app tối thiểu, không đổi hành vi bridge.
4. Ghi trong báo cáo, cho từng nhóm: commit gây đỏ, kết luận "test lỗi thời" hay "hồi quy", và lý do.

## Phạm vi file

`app/lib/`, `app/test/`, `bridge/rc_bridge.py`, `bridge/tests/`. Không sửa `scripts/`, `VERSION`. Golden image chỉ cập nhật nếu thay đổi giao diện là có chủ đích và nói rõ trong báo cáo.

## Tiêu chí nghiệm thu

1. 18 test app và 5 test bridge trên xanh; `flutter analyze` không lỗi.
2. Toàn bộ `flutter test` không có test đỏ nào khác.
3. `scripts/verify.sh` xanh.
4. Báo cáo có bảng nguyên nhân theo yêu cầu 4.
