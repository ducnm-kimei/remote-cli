# Task 044 — kiểm tra ảnh thật, 2026-12-06

## Claude — smoke thật đã xác nhận, review vòng 1

Điều phối cung cấp kết quả smoke chạy **ngoài sandbox** bằng tài khoản Claude
sẵn có, model **haiku**, ngân sách **0,05 USD**, chi phí thực tế khoảng
**0,001 USD**. Lệnh CLI:

```sh
claude -p --input-format stream-json --output-format stream-json --verbose --model haiku --tools ''
```

Tin user có `message.content` là danh sách `[text, image]`, block ảnh đúng cấu
trúc bridge đang gửi:

```json
{"type":"image","source":{"type":"base64","media_type":"image/png","data":"…"}}
```

Ảnh PNG **240 × 120** có hình vuông đỏ bên trái, hình tròn xanh dương bên phải,
nền trắng. Claude trả lời đúng:

> hình vuông màu đỏ bên trái, hình tròn màu xanh dương bên phải, nền trắng

Kết quả xác nhận Claude thực sự đọc nội dung ảnh và định dạng block ảnh của
bridge hoạt động. Bật `CLAUDE_IMAGE_INPUT = True`; `/info` quảng bá
`capabilities.imageInput:true` khi Claude đã cài, app bật nút ảnh theo cờ này.

## Antigravity — capability từ initialize

**Chưa xác nhận đọc ảnh thật.** Theo bằng chứng điều phối cung cấp, `agy acp`
`initialize` thật đã trả `promptCapabilities.image:true`. Giữ cờ theo
`promptCapabilities.image` từ `initialize`: chỉ `image:true` bật
`capabilities.imageInput`; thiếu cờ, false hoặc probe lỗi thì disable. Không
coi initialize thành công là bằng chứng model đã nhận diện nội dung ảnh.

## Lần thử trong worktree trước review

Worktree: `044`. Đã chạy một lượt:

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
| Claude Code **2.1.337** | Đã gửi request ảnh qua bridge thật; CLI trả `auth_required`. `loggedIn:false` trong HOME/config giới hạn ở worktree; không có câu trả lời. | Lần thử này bị chặn xác thực; quyết định bật cờ dựa trên smoke thành công điều phối cung cấp ở trên. |
| Antigravity | CLI tìm được qua PATH, nhưng trong môi trường HOME tạm không nhận được version/initialize/đăng nhập hợp lệ (`version:null`, `loggedIn:null`, `imageInput:false`). **Chưa gửi prompt ảnh/model.** | Giữ cơ chế đọc `promptCapabilities.image` khi khởi tạo; không đặt cờ false cố định cho agy. Probe không trả `image:true` thì disable. |

Lần thử giới hạn HOME này không xác nhận đọc ảnh; kết quả Claude đã được bổ sung
bằng smoke thành công ngoài sandbox ở review vòng 1. Tài khoản/cấu hình nằm
ngoài worktree không được agent mở để khắc phục giới hạn này.

Trong lần thử giới hạn HOME, không có lượt model thành công; Antigravity không
gửi prompt. CLI không trả
usage/cost cho lượt bị chặn xác thực; ngân sách tối đa của lần thử Claude là
0,05 USD, không có số tiền thực tế để báo cáo.

Các kiểm tra bằng fake CLI xác nhận bytes và cấu trúc ảnh của cả hai backend,
prompt chỉ có ảnh, MIME/magic/size/ownership/namespace, symlink/hardlink/`..`,
digest 409, retry sau auth, lịch sử không lộ base64 và streaming từng khối. Các
test này không thay thế bằng chứng nhận diện hình/màu của model thật.
