---
id: "059"
title: Danh sách session báo "Không tải được danh sách lane" và thiếu phiên Claude đang chạy ở terminal — lộ nguyên nhân thật, không để một nguồn lỗi làm hỏng cả danh sách
phase: 6
depends: ["048", "052", "056"]
---
## Bối cảnh (người dùng 2026-12-06 18:51, iPhone, tab Chat, server "Mac")
Phiên Claude `a28750c8-…` đang chạy ở terminal Mac (PID 9085, cwd `remote-cli`) **không hiện** trong app dù đã kéo làm mới. Ảnh chụp cho thấy:
- Dòng đỏ/trắng "Mac: Không tải được danh sách lane. Kéo xuống để thử lại." (chuỗi chung chung ở `lanes_controller.dart` ~dòng 464: không phải `RcBridgeException`, không phải `TimeoutException`).
- "Đã kết nối · 2 session · Cập nhật lúc 18:48" — app đang hiện snapshot cũ; chỉ có phiên Claude của app và một phiên opencode.
- Chưa chọn bộ lọc nào ("Mọi CLI", "Mọi tài khoản").

**Bổ sung 18:52 (ảnh 2)**: sau khi app điện thoại cập nhật bản mới nhất, server **VC** (Linux, `/home/vctech`, "Đã kết nối SSH", opencode "Sẵn sàng") vẫn báo ở màn Session mới: Claude Code "Không mở được kết nối CLI." (nút Thử lại). Chuỗi này nằm ở `session_cli_picker.dart` ~dòng 228 và thay thế **mọi** lỗi của `bridge` (cài/upload/khởi động/kết nối rc-bridge), nên không biết VC thiếu `python3`, Python < 3.8, bridge cũ không thay được (exit 73), cổng 4097 bị chiếm hay thư mục không ghi được. Mac cũng lỗi ở bước tải danh sách (ảnh 1).

Đã kiểm tra phía bridge (chạy `Bridge.sessions` trên bản sao DB thật): phiên terminal có mặt trong danh sách chưa lưu trữ (`origin: terminal`, `state: running`, `liveOnTerminal: true`, `archived: false`); JSON cả 3 phiên Claude hợp lệ với `BridgeSession.fromJson`; `permissions()` rỗng; opencode `:4096` đang nghe. Vì vậy lỗi nằm ở app/đường truyền, và app **giấu mất nguyên nhân**.

## Yêu cầu
1. **Lộ nguyên nhân**: khi `refresh` thất bại, banner phải nêu loại lỗi và nguồn (ví dụ "bridge /sessions: FormatException …", "opencode /session: kết nối bị đóng", "SocketException …") thay vì câu chung chung; ghi cùng thông tin vào log chẩn đoán của app (không chứa secret/mật khẩu/token).
2. **Một nguồn lỗi không được làm hỏng cả danh sách**: trong `_loadSnapshot` (`Future.wait` theo từng source, và các lời gọi `sessionStatus` / `pendingPermissions` / `pendingQuestions` / `todos`), lỗi của opencode hoặc của một lời gọi phụ chỉ được hạ cấp thành cảnh báo cho nguồn đó; danh sách Claude/Antigravity vẫn phải hiện. Lỗi của chính `bridge.sessionPage` mới được coi là lỗi toàn danh sách.
3. **Không giữ snapshot cũ im lặng**: nếu refresh thất bại và đang hiện snapshot cũ, ghi rõ "Dữ liệu cũ từ HH:mm" cạnh banner lỗi.
4. **Tái hiện và sửa nguyên nhân gốc**: dựng test với phản hồi mô phỏng (bridge OK + opencode lỗi / bridge trả trường lạ / kết nối bị đóng giữa chừng) để tìm đúng chỗ ném lỗi chung chung; sửa nếu là lỗi parse/giả định trong app. Nếu nguyên nhân là đường truyền SSH tunnel chập chờn trên 5G, báo cáo bằng log chứ không đoán.
5. Không đổi giao thức bridge, không đổi logic lưu trữ/auto-archive.

6. **Lỗi bridge theo từng server**: ở `session_cli_picker.dart` và nơi hiển thị `bridge.hasError`, thay "Không mở được kết nối CLI." bằng nguyên nhân cụ thể từ bước bootstrap (`app/lib/core/bridge/bootstrap.dart`): thiếu python3 / phiên bản Python quá cũ kèm số phiên bản / helper exit code / cổng bận / không ghi được thư mục / không kết nối được cổng bridge, kèm gợi ý hành động. Nút "Thử lại" phải chạy lại cả bootstrap, không chỉ gọi lại request. Log chẩn đoán (đã lọc secret) ghi stderr cuối cùng của helper.

## Phạm vi file
`app/lib/features/lanes/lanes_controller.dart`, `app/lib/features/lanes/global_lanes_screen.dart` (banner), `app/lib/core/bridge/bridge_session_client.dart`, `app/lib/core/bridge/bootstrap.dart`, `app/lib/features/lanes/session_cli_picker.dart`, `app/lib/core/agents/multi_agent_client.dart`, test tương ứng. Không sửa `bridge/` trừ khi test cho thấy bridge trả dữ liệu sai.

## Kiểm thử
- Controller: opencode ném lỗi, bridge trả 3 phiên Claude → state có đủ 3 phiên + cảnh báo opencode, không có `error` toàn cục.
- Controller: `bridge.sessionPage` ném `FormatException` → banner chứa tên lỗi và nguồn.
- Controller: refresh thất bại sau một snapshot thành công → hiện nhãn "Dữ liệu cũ từ …".
- Widget: banner hiển thị đúng nội dung, không lộ URL kèm token/mật khẩu.

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. Phiên terminal đang chạy hiện trong danh sách ngay cả khi opencode lỗi. 3. Lỗi làm mới luôn nêu nguồn và loại lỗi cụ thể. 4. Màn Session mới trên VC nêu đúng nguyên nhân bridge lỗi thay vì câu chung chung.
