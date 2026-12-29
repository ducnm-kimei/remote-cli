---
id: "094"
title: Cài/gỡ provider không được ngắt session OpenCode đang chạy
phase: 6
depends: []
---

## Mục tiêu

Người dùng (2026-12-08): "khi cài provider thì không được ảnh hưởng tới opencode đang chạy". Thực tế lúc 01:56, bấm cài provider đã làm mọi session đang chạy bị `MessageAbortedError` (log server: "disposing instance" ở mọi directory), sau đó app vẫn báo cài không được.

## Hiện trạng

- `app/lib/features/servers/provider_config.dart` `_reloadAndVerify`: gọi `disposeProviders()` (huỷ mọi instance), nếu chưa thấy provider thì `restartServer()` rồi kiểm lại; không kiểm session đang chạy.
- OpenCode 1.19.6: provider mới trong `~/.config/opencode/opencode.json` không hiện sau dispose, chỉ hiện sau khi khởi động lại server.

## Phạm vi

`app/lib/features/servers/provider_*`, mọi nơi khác gọi `disposeProviders`/restart sau khi đổi provider/auth (`features/onboarding/**`), `app/lib/core/opencode/**` phần cần cho việc đó, test và fake tương ứng. Không sửa `features/handoff/**`, `chat/**`, `core/notify/**`, `features/settings/**`, bridge (task 091–093 đang chạy).

## Yêu cầu

1. Test đỏ trước: có session đang chạy thì cài/gỡ không gọi dispose và không restart.
2. Trước khi dispose/restart, kiểm session đang chạy hoặc chờ quyền/câu hỏi trên **mọi directory/project** (kể cả worktree, session do CLI `opencode run --attach` mở). Không xác định được thì coi như đang chạy.
3. Có session đang chạy: vẫn ghi config + key (có backup), không dispose/restart, báo "Đã lưu. Sẽ có hiệu lực khi khởi động lại opencode" kèm số session đang chạy. Có nút "Áp dụng": khi rảnh thì áp dụng luôn; còn chạy thì phải xác nhận rõ là sẽ ngắt N session. Không tự restart ngầm.
4. Rảnh: giữ luồng hiện tại; restart thất bại hoặc provider vẫn thiếu thì báo đúng bước lỗi, nói rõ config đã được ghi.
5. Cảnh báo trong form (không chặn): npm Anthropic mà Base URL không có `/v1`; ô "Khoá provider" trông như API key (`sk-…`). Không log hay hiển thị key.

## Tiêu chí nghiệm thu

- Test: rảnh / đang chạy ở directory khác / không kiểm được / xác nhận ép / gỡ provider / hai cảnh báo form.
- `scripts/verify.sh` xanh; `flutter build ios --simulator --debug` thành công.
- Không khởi động lại hay dispose server thật trên máy này trong khi test.
