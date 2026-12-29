---
id: "062"
title: Mở lại các phiên bị đứt khi bridge đóng/khởi động lại (đánh dấu "bị ngắt", không auto-archive, nút Tiếp tục)
phase: 6
depends: ["057", "050"]
---
## Bối cảnh (người dùng 2026-12-06)
"Cần có cơ chế để mở lại các session bị đóng khi bridge đóng và mở lại."

Hiện `Bridge.close()` (`bridge/rc_bridge.py` ~3628) gọi `runtime.stop()` cho mọi runtime; bridge mới lên với `self.runtimes` rỗng. Phiên Claude/agy đang giữa lượt bị giết, không để lại dấu hiệu nào. Hệ quả đã thấy: sau restart 18:37, lúc 18:42 `auto_archive` (057) coi phiên đó là nhàn rỗi (không runtime, không process, mtime > 5 phút) và ẩn nó đi; người dùng tưởng phiên "biến mất". Cũng có trường hợp bridge bị kill -9/crash/mất điện: không có cơ hội ghi gì lúc đóng → dấu "đang chạy" phải được ghi **trước**, không chỉ lúc đóng.

## Mục tiêu
1. Biết phiên nào đang chạy lúc bridge dừng (kể cả dừng bất thường).
2. Sau khi bridge lên lại: các phiên đó hiện là **"Bị ngắt"**, không bị auto-archive, và người dùng mở lại bằng một chạm (**Tiếp tục**), hoặc tự động nếu bật.

## Yêu cầu
1. **Bridge — sổ "đang chạy" bền** (SQLite, bảng mới `active_turns(session TEXT PRIMARY KEY, backend, account, model, started_at, prompt_id)`, migrate an toàn): ghi khi một lượt bắt đầu (cùng chỗ commit `prompts` ~3452), xoá khi lượt kết thúc bình thường/bị người dùng dừng/lỗi đã báo (`turn_done`, `stop` do người dùng). Chỉ lưu ID/metadata — **không lưu nội dung prompt, argv, env, token**.
2. **Khởi động**: trước tick auto-archive đầu tiên, đọc `active_turns`; mọi dòng còn sót mà không có runtime/process sống tương ứng ⇒ chuyển thành `interrupted` (cột `interrupted_at`, giữ dòng) thay vì xoá. Phiên có transcript cho thấy lượt đã xong (kết quả cuối đã ghi) ⇒ xoá dòng, không đánh dấu. Tool dang dở (`orphaned_tools`, ~3445) đã có đường `claude_resume_incomplete` — tái dùng, không viết lại.
3. **Trạng thái phiên**: `GET /sessions` và `GET /sessions/{id}` trả `interrupted: true` + `interruptedAt` cho các phiên đó; `status` không phải `running`. Cờ tự xoá khi: người dùng Tiếp tục, gửi tin mới, hoặc bấm Bỏ qua (`PATCH {interrupted:false}`).
4. **Chặn auto-archive (057)**: `archive_protected` coi phiên `interrupted` là được bảo vệ — không archive. Giới hạn an toàn: sau 24 giờ (hằng số) mà không ai đụng tới thì cho phép archive như thường, để không giữ mãi.
5. **Tiếp tục**: endpoint `POST /sessions/{id}/resume` (hoặc tái dùng gửi tin có cờ) khởi chạy lại runtime với `--resume` (Claude) / conversation cũ (agy) và gửi một prompt cố định ngắn ("Tiếp tục công việc đang dở"), áp dụng đủ kiểm tra hiện có (`session_busy`, `session_active`/`confirmActive`, `auth_required`, `claude_resume_incomplete` → dùng đường "Tiếp tục phiên (bỏ lượt chờ quyền)"). Idempotent: bấm hai lần không chạy hai tiến trình. Phiên đang do terminal/workflow điều khiển (liveKind `headless`/`liveOnTerminal`) thì không resume tự động.
6. **Tự động tiếp tục (tuỳ chọn, mặc định TẮT)**: cờ bridge `--auto-resume-interrupted` (và `autoResumeInterrupted` trong `GET /info`). Khi bật: sau khi bridge lên và sau khi login hợp lệ, resume tuần tự (tối đa 3 song song, cách nhau vài giây để không dồn tải — máy hay có load cao) chỉ các phiên bị ngắt trong **vòng 30 phút** và chỉ phiên do app khởi chạy (có `active_turns`), không bao giờ phiên workflow/headless. Mỗi phiên tự resume tối đa **1 lần cho mỗi lần restart** (chống vòng lặp crash–resume). Log một dòng tổng (`sessions.auto_resume count=N`), không log tiêu đề/nội dung.
7. **Đóng bridge êm**: trong `close()`, phiên đang `busy` được ghi `interrupted` (có `reason: "bridge_stop"`) *trước* khi stop runtime; phân biệt với crash (`reason` suy ra lúc khởi động = `"bridge_crash"`). Không đổi hành vi dọn dẹp tiến trình con hiện có.
8. **App**: (a) phiên `interrupted` có nhãn "Bị ngắt khi bridge khởi động lại · HH:mm" trong danh sách và đầu chat, kèm nút **Tiếp tục** và **Bỏ qua**; (b) nhóm riêng ở đầu danh sách khi có ≥ 1 phiên bị ngắt, có nút "Tiếp tục tất cả" (tuần tự, hiện tiến độ); (c) màn server hiện công tắc/nhãn chỉ-đọc "Tự tiếp tục phiên bị ngắt: bật/tắt" theo `/info`; (d) server cũ không có `interrupted` → hành vi cũ, không lỗi.
9. **Riêng tư/an toàn**: sổ chỉ lưu ID/metadata; endpoint resume cần cùng xác thực như gửi tin; không tự chạy lệnh nào ngoài khởi động lại runtime của chính phiên đó; không động transcript của CLI.

## Phạm vi file
`bridge/rc_bridge.py` (bảng `active_turns`, `close()`, khởi động, `archive_protected`, resume, `/info`), `bridge/tests/**`, `app/lib/core/bridge/**`, `app/lib/features/lanes/**`, `app/lib/features/chat/**`, `docs/multi-cli/DESIGN.md`, test tương ứng.

## Kiểm thử
- Python (đồng hồ giả, không `sleep` thật): bắt đầu lượt → có dòng `active_turns`; kết thúc/dừng → dòng mất; mô phỏng restart có dòng sót + không process → `interrupted`; mô phỏng kill -9 (không chạy `close()`) → vẫn `interrupted` sau khởi động; transcript đã xong → không đánh dấu; phiên `interrupted` không bị `auto_archive` trước 24 giờ, sau đó thì có; resume gọi 2 lần chỉ tạo 1 runtime; resume bị chặn khi `session_busy`/headless/`auth_required`; auto-resume tắt mặc định, bật thì giới hạn 3 song song, cửa sổ 30 phút, mỗi phiên 1 lần/restart, bỏ qua phiên workflow; log không chứa tiêu đề/prompt; DB không chứa nội dung prompt.
- Dart: nhãn + nút Tiếp tục/Bỏ qua; nhóm "Bị ngắt" và "Tiếp tục tất cả"; server cũ không lỗi.
- Thật (Mac này): bắt đầu một lượt dài trong phiên Claude từ app → restart bridge → phiên hiện "Bị ngắt", **không** bị archive sau 5 phút → bấm Tiếp tục → chạy tiếp với transcript cũ; lặp lại với `kill -9` bridge. Nêu kết quả từng bước.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Phiên đang chạy lúc bridge restart/crash hiện "Bị ngắt", không bị auto-archive và Tiếp tục được bằng một chạm. 4. Tự tiếp tục mặc định tắt, khi bật không tạo vòng lặp và không dồn tải. 5. Không lưu/log nội dung prompt.

## Ngoài phạm vi
- Khôi phục tiến trình con đang chạy dở (lệnh shell/tool đang thực thi giữa chừng): chỉ resume hội thoại, không cố nối lại tiến trình.
- Sửa lỗi "Không tải được danh sách lane" khi tải cao (task riêng).
- Đổi cách 057 tính "nhàn rỗi" ngoài việc bảo vệ phiên `interrupted`.
