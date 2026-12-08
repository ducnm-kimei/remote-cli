---
id: "122"
title: Nút "Đóng phiên" cho phiên bị treo hoặc hết token (mọi CLI)
phase: 1
depends: ["117"]
---
## Vấn đề
Phiên hết token hoặc bị treo vẫn còn tiến trình/trạng thái đang chạy nên lưu trữ tay bị từ chối (`409 session_busy`, `own_archive_protected`).

## Quyết định của người dùng
Không dùng model nào. Người dùng bấm tay, có xác nhận. Áp dụng cho Claude, OpenCode, Codex, Antigravity. Không tự động đóng.

## Yêu cầu bridge
1. `PATCH /sessions/{id}` nhận thêm `force: true` (chỉ cùng `archived: true`, không kết hợp `reason`). Bridge: dừng runtime của chính nó; từ chối các yêu cầu quyền đang chờ của phiên; huỷ tin trong hàng đợi terminal của phiên; dừng tiến trình CLI ngoài của **đúng phiên đó** (SIGTERM, chờ, rồi SIGKILL); lưu trữ như thao tác tay. Không xoá transcript hay file.
2. An toàn khi dừng tiến trình: chỉ dừng PID gắn chắc chắn với đúng ID phiên (registry/tham số dòng lệnh) và khớp thời điểm khởi động (chống PID dùng lại), cùng người dùng. **Không bao giờ** dừng: bridge, `opencode serve`, `codex app-server`, tiến trình dùng chung nhiều phiên, hay tiến trình không xác định được. Không xác định được thì vẫn lưu trữ và trả `warning: "process_not_identified"`.
3. Phiên đã đóng bằng force không bị coi là đang chạy lại chỉ vì dữ liệu trạng thái cũ; hoạt động mới thật sự thì vẫn khôi phục như hiện nay.
4. Không đóng phiên con hay phiên khác.
5. Capability `forceArchive`. Log một dòng không chứa nội dung phiên hay đường dẫn.

## Yêu cầu app
- Phiên đang chạy/chờ/hết token có thao tác "Đóng phiên" trong menu phiên và màn chat; khi lưu trữ thường bị `session_busy` thì đề nghị "Đóng phiên".
- Xác nhận ghi rõ: tiến trình của phiên bị dừng, việc đang chạy dở bị cắt, lịch sử vẫn giữ.
- Hiện cảnh báo khi không dừng được tiến trình.
- OpenCode: đi qua đường của OpenCode server (abort phiên rồi lưu trữ); không dừng server.
- Server cũ không có capability thì không hiện nút.

## Test
Dùng tiến trình giả trong test, không dừng tiến trình thật của máy. Có ca: PID dùng lại, tiến trình dùng chung, không xác định được tiến trình, quyền đang chờ.

## Phạm vi file
`bridge/rc_bridge.py`, `bridge/tests/`, `app/lib`, `app/test`. Task 121 đang sửa `TerminalQueue` và hàng đợi trong app: **không sửa** phần đó ngoài việc gọi hàm huỷ.
Không chạy `scripts/verify.sh` (script tự chạy sau khi bạn xong).
