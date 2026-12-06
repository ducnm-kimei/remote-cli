# Task 044 — kiểm tra ảnh thật, 2026-12-06

Worktree: `044`. Chạy một lượt:

```sh
zsh -lic 'python3 bridge/tests/image_smoke.py'
```

Script dùng CLI sẵn có qua PATH của shell đăng nhập, môi trường xác thực kế
thừa/keyring do CLI quản lý. HOME, config Claude, state bridge và mọi file thử
đều ở trong worktree; không đọc/copy credential của checkout hoặc thư mục khác,
không cài CLI và không thực hiện đăng nhập mới.

Ảnh PNG được sinh bằng thư viện chuẩn: **240 × 120, 767 byte**, nền trắng, hình
vuông đỏ bên trái và hình tròn xanh dương bên phải. Prompt chỉ yêu cầu mô tả
hình/màu từ trái sang phải, không tiết lộ các chi tiết này. HTTP chỉ gửi metadata
file, bridge xác thực rồi chuyển block base64 qua stdin CLI. Claude dùng haiku,
tắt tool và lưu transcript, giới hạn ngân sách **0,05 USD**.

| Backend | Kết quả thật | Quyết định capability |
|---|---|---|
| Claude Code **2.1.337** | Đã gửi request ảnh qua bridge thật; CLI trả `auth_required`. `loggedIn:false` trong HOME/config giới hạn ở worktree; không có câu trả lời, chưa xác nhận đọc ảnh. | Giữ `CLAUDE_IMAGE_INPUT = False`; `/info.capabilities.imageInput:false` kèm lý do chưa xác nhận. |
| Antigravity | CLI tìm được qua PATH, nhưng trong môi trường HOME tạm không nhận được version/initialize/đăng nhập hợp lệ (`version:null`, `loggedIn:null`, `imageInput:false`). **Chưa gửi prompt ảnh/model.** | Giữ cơ chế đọc `promptCapabilities.image` khi khởi tạo; không đặt cờ false cố định cho agy. Probe không trả `image:true` thì disable. |

**Chưa có backend nào được xác nhận đọc nội dung ảnh thật trong lượt này.**
Không coi lỗi xác thực/probe trong HOME giới hạn là bằng chứng CLI không hỗ trợ
giao thức ảnh. Không bật Claude khi chưa có bằng chứng smoke. Tài khoản/cấu hình
nằm ngoài worktree không được mở để khắc phục giới hạn này.

Không có lượt model thành công; Antigravity không gửi prompt. CLI không trả
usage/cost cho lượt bị chặn xác thực; ngân sách tối đa của lần thử Claude là
0,05 USD, không có số tiền thực tế để báo cáo.

Các kiểm tra bằng fake CLI xác nhận bytes và cấu trúc ảnh của cả hai backend,
prompt chỉ có ảnh, MIME/magic/size/ownership/namespace, symlink/hardlink/`..`,
digest 409, retry sau auth, lịch sử không lộ base64 và streaming từng khối. Các
test này không thay thế bằng chứng nhận diện hình/màu của model thật.
