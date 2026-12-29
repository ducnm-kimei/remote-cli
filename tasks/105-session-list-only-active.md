---
id: "105"
title: Tắt mọi tự động lưu trữ session (theo thời gian im lặng và khi xong lượt)
phase: 6
depends: []
---

## Mục tiêu

Session đang mở chờ người dùng không được tự biến khỏi danh sách chính. Task nhỏ: chỉ TẮT, không viết logic phân loại mới (để 106).

## Phạm vi

`app/lib/features/lanes`, `app/test`, `bridge/rc_bridge.py`, `bridge/tests`, `docs/multi-cli/SESSION_COMPLETION.md`.

## Chỗ cần sửa (đã định vị, không cần khảo sát thêm; tìm bằng grep -n)

1. `bridge/rc_bridge.py`: mặc định `auto_archive_minutes` (`Bridge.__init__` và argparse `--auto-archive-minutes`) đổi 5 → 0. Đoạn đọc lại tuỳ chọn của bridge đang chạy (tìm `"--auto-archive-minutes"`) không được giữ giá trị 5 cũ.
2. `bridge/rc_bridge.py`: `_reap` không tự gọi `complete_session`/`poll_completed_sessions`. Vẫn dừng tiến trình rảnh như cũ.
3. App: `lanes_controller.dart` không khởi tạo `createOpencodeIdleArchiver` (085) và không tự gọi `completeSession` qua `sessionCompletionSchedulerProvider` (069). Giữ code, tắt bằng một provider mặc định false để test cũ bật lại được.

## Yêu cầu

- Lưu trữ thủ công giữ nguyên; không đổi cờ lưu trữ đã có, không xoá gì.
- Test cũ về tự lưu trữ bật tuỳ chọn tường minh. Thêm test: mặc định, session trả lời xong và idle 1 giờ vẫn ở danh sách chính.

## Tiêu chí nghiệm thu

`scripts/verify.sh` xanh (test nohup đỏ khi chạy trong phiên Claude là do môi trường).
