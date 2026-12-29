---
id: "101"
title: Cài provider phải kèm giới hạn ngữ cảnh để OpenCode tự nén
phase: 6
depends: []
---

## Mục tiêu

App ghi model vào `opencode.json` mà không có `limit`, nên OpenCode không tự nén. Đo trên máy dev: 0 lần nén, ngữ cảnh trung vị 157k, p90 262k mỗi request. Mọi server cài provider qua app phải được giới hạn.

## Phạm vi

`app/lib/features/servers`, `app/lib/features/onboarding`, `app/test`. Không thêm dependency.

## Yêu cầu chi tiết

1. Model ghi mới có `limit: {context: 162000, output: 32000}` (nén ở khoảng 130k); người dùng chỉnh được hai số này khi cài provider, nhập đúng cửa sổ thật nếu model nhỏ hơn.
2. Config có thêm `compaction: {auto: true, prune: true}` nếu chưa có khoá `compaction`.
3. Cài lại hoặc sửa provider phải giữ `limit` và các trường khác mà người dùng đã đặt cho model; không ghi đè `compaction` có sẵn.
4. Màn xem trước hiển thị đúng những gì sẽ ghi.
5. Provider đã cài từ trước được bổ sung `limit` khi người dùng lưu lại; không tự sửa config server khi chỉ kết nối.

## Tiêu chí nghiệm thu

- Test: cài mới; cài lại giữ `limit`/`compaction` tuỳ chỉnh; preview khớp nội dung ghi.
- `scripts/verify.sh` xanh.
