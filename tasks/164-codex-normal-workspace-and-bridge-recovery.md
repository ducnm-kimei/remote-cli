---
id: "164"
title: Bỏ nhãn Codex chỉ đọc, cho phép làm việc trong workspace và sửa cập nhật bridge
phase: 5
depends: ["162"]
---

## Mục tiêu

Codex xuất hiện như các CLI khác khi đã sẵn sàng. Người dùng gửi tin nhắn, chạy tác vụ và sửa file trong workspace đã chọn từ app. Với thao tác cần quyền bổ sung, app hiển thị yêu cầu duyệt tương ứng và báo lý do cụ thể khi thao tác bị chặn. App bỏ dòng trạng thái cố định “Codex dùng sandbox chỉ đọc”.

## Đã xác minh

- Build 162 gán `codexSetupOnly` vào `AgentBackendState.detail` kể cả khi phát hiện CLI thành công. Bridge đồng thời cấu hình `read-only` ở lúc chạy app-server, tạo hoặc resume thread và bắt đầu lượt, rồi kiểm tra chính sách trả về là `readOnly`. Xoá chữ trong app sẽ chưa mở được thao tác sửa file trong workspace.
- Trên Mac, Codex `0.177.3` bị bridge cũ từ chối trước khi bắt tay schema. Trên HP, Codex `0.174.0` vượt qua `initialize` và `model/list` khi kiểm tra riêng với bridge mới, nhưng bridge đang phục vụ điện thoại vẫn trả `codex_protocol_unsupported` khi app đọc phiên.
- Cả hai máy đều có file `rc_bridge.py` chứa 1.4.0, tiến trình listener vẫn là bản cũ và chưa có `rc_bridge_managed.py`. `CliLoginService._upload()` dùng đường tải của bridge cũ và có thể ghi đè file mà tiến trình đang chạy đã nạp. Đã tái hiện bước xác nhận cập nhật trả `unsafe` trước khi gọi lệnh dừng, vì hash trên đĩa khác hash của tiến trình đang chạy.

## Phạm vi

- `app/lib/core/agents/`, `app/lib/core/bridge/`, `app/lib/features/servers/`, `bridge/rc_bridge.py`, `docs/multi-cli/CODEX.md` và test trực tiếp liên quan.

## Yêu cầu chi tiết

1. Bỏ nhãn chỉ đọc cố định khỏi trạng thái Codex đã cài. Hiển thị tình trạng thực tế như cần đăng nhập, đang cập nhật bridge, chưa tương thích hoặc sẵn sàng theo kết quả phát hiện. Lỗi khi gửi hoặc khi cần quyền phải phản ánh lỗi của lượt đó.
2. Đối chiếu chế độ làm việc trong workspace và format phản hồi của các phiên bản Codex mà bridge hỗ trợ. Cho phép thao tác thông thường trong workspace đã chọn bằng chính sách tương thích, đồng nhất khi tạo phiên, resume và bắt đầu lượt. Tôn trọng giới hạn cấu hình server. Các yêu cầu vượt phạm vi hoặc cần duyệt đi qua cơ chế quyền trong app. Nếu server giới hạn quyền ghi, giải thích khi thao tác liên quan bị chặn.
3. Tách file SSH helper đăng nhập khỏi file thực thi của bridge. Luồng kiểm tra hoặc đăng nhập CLI không ghi đè bản bridge đang phục vụ hay bản dùng để phục hồi. Xử lý trường hợp legacy đã bị ghi đè bằng quy trình chẩn đoán và cập nhật có thể phục hồi. Nếu thiếu bản phục hồi đã xác minh, app phải nêu cụ thể điều kiện còn thiếu và giữ bridge hiện tại hoạt động. Một lần cập nhật có thể dừng lượt đang chạy chỉ thực hiện sau xác nhận của người dùng.
4. Khi bridge đã cập nhật, xác minh lại khả năng gửi của Codex trên cùng server. Mac dùng cơ chế tự chọn bản đã xác minh nếu schema hệ thống tiếp tục ngoài danh sách. HP ưu tiên bản hệ thống `0.174.0` đã qua kiểm tra. Lượt khôi phục không tự gửi lại prompt trước đó.

## Tiêu chí nghiệm thu

- Trang quản lý CLI và màn chọn CLI không còn dòng chỉ đọc cố định. Trạng thái đăng nhập hay lỗi bridge vẫn hiển thị đúng.
- Test cho Codex tạo mới và resume một phiên, gửi prompt, chạy tác vụ và sửa file mẫu bên trong workspace. Test quyền ngoài phạm vi kiểm tra cả đồng ý lẫn từ chối. Khi server áp chính sách chỉ đọc, app báo đúng chỗ thao tác bị chặn.
- Test tái hiện asset legacy bị ghi đè và chứng minh mở kiểm tra hoặc đăng nhập CLI không làm thay đổi hash file launcher đang hoạt động. Nhánh cập nhật thiếu bản phục hồi báo nguyên nhân, tránh dừng phiên đang chạy và giữ các CLI khác khả dụng.
- Với máy thật, sau khi cập nhật bridge ở thời điểm được phép, kiểm tra gửi tin từ app vào phiên Codex thử nghiệm trên Mac và HP. Kiểm tra thao tác ghi file trong workspace thử nghiệm và yêu cầu duyệt khi vượt giới hạn. Ghi nhận riêng kết quả theo từng máy.

## Ngoài phạm vi

Thay đổi quyền mặc định của Codex chạy trực tiếp ngoài Remote CLI và tự đưa schema chưa kiểm chứng vào danh sách hỗ trợ.
