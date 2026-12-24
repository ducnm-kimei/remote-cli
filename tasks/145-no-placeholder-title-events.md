---
id: "145"
title: Danh sách phiên không bị nháy về "Claude Code" do sự kiện mang tên tạm
phase: 5
depends: []
---
## Mục tiêu
Phiên đã có tên đúng không được hiện lại "Claude Code" / "Claude Code · <thư mục>" ở danh sách (mở chat vào thì đúng tên, quay ra danh sách lại sai).

## Nguyên nhân (đọc code, chưa tái hiện trên máy thật)
- App: `lane_reducer.dart` (~321) `title: jsonString(info['title']) ?? old?.title`: sự kiện `session.created`/`session.updated` nào có `title` đều đè tên cũ, kể cả tên tạm.
- Bridge (`SessionWatcher`): phát sự kiện với tên tạm ở hai chỗ:
  1. `_claude_registry` (~6567) và chỗ dựng giá trị live từ tiến trình (~6713): `title: "Claude Code"`, phát `session.created` khi phiên chưa có trong `known` của watcher (sau khi bridge khởi động lại, hoặc lần đầu thấy file registry), dù app đã có phiên đó với tên đúng.
  2. `_claude_transcript` (~6520): đọc `metadata(bounded=True)`; khi dòng tên nằm ngoài cửa sổ đọc (`titlePending`), `title` là `Claude Code · <thư mục>`.
- `ClaudeSignals.live_sessions` (~2855) cũng mang tên "Claude Code" (đường danh sách đã dùng `setdefault` nên không sao).

## Phạm vi (file/thư mục được phép sửa)
`bridge/rc_bridge.py`, `bridge/tests/`, `app/lib/features/lanes/lane_reducer.dart`, `app/test/features/lanes/`.

## Yêu cầu chi tiết
1. Bridge: sự kiện `session.created`/`session.updated` **không gửi trường `title`** khi tên chỉ là tên tạm (`Claude Code`, `Antigravity`, `Claude Code · …`, hoặc `titlePending`). Nếu đã biết tên thật (từ bảng `sessions`, cache metadata) thì gửi tên thật.
2. Bridge: khi sự kiện đầu tiên của một phiên đã có trong bảng `sessions`, dùng tên đã lưu, không phải tên tạm.
3. App: không để sự kiện mang tên tạm đè tên thật đang có; tên tạm chỉ dùng khi chưa có tên nào. Tên thật mới vẫn cập nhật bình thường, kể cả người dùng đổi tên.
4. Không đổi hành vi tên theo mã lane (task 142) và model (task 144).

## Tiêu chí nghiệm thu (kiểm tra được)
Test bridge: watcher thấy file registry/transcript của phiên đã có tên → sự kiện không có tên tạm (hoặc mang tên thật). Test app: phiên có tên "S10-01", nhận `session.updated` title "Claude Code" và "Claude Code · dir" → vẫn "S10-01"; nhận title mới thật → đổi.

## Ngoài phạm vi
Giao diện cây (141), truy vết (140).
