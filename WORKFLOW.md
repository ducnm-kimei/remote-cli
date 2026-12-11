# Workflow phát triển: Claude điều phối, opencode viết code

## Vai trò

| Ai | Làm gì | Không làm gì |
|---|---|---|
| **Claude Code** (phiên điều phối) | Phân tích, brainstorm, lập kế hoạch, chia task, viết đặc tả task, review diff, quyết định sửa / merge, báo người dùng | Không tự viết code ứng dụng |
| **opencode** (DeepSeek hoặc GLM, xem "Chọn model") | Thực thi task: viết code, test, sửa theo review | Không push, không tạo PR, không merge, không sửa file ngoài worktree của task |
| **Script** (`scripts/`) | Tạo worktree, gọi opencode, chạy kiểm tra, commit, PR, merge, dọn dẹp | — |
| **Người dùng** | Trả lời khi được hỏi, test trên máy thật | — |

## Vòng đời một task

```
 Claude: viết tasks/NNN-ten.md (mục tiêu, phạm vi, tiêu chí nghiệm thu)
   │
   ▼
 scripts/oc-task.sh NNN        → git worktree .worktrees/NNN trên nhánh task/NNN
   │                             → opencode run (log: .runs/NNN/run-1.jsonl, lưu sessionID)
   │                             → scripts/verify.sh  → commit
   ▼
 Claude review: scripts/oc-diff.sh NNN  (đối chiếu tiêu chí nghiệm thu, đọc kết quả verify)
   │
   ├─ cần sửa → viết .runs/NNN/review-K.md → scripts/oc-fix.sh NNN .runs/NNN/review-K.md
   │            (tiếp tục đúng session opencode cũ) → verify → commit → review lại
   │            tối đa 3 vòng; quá 3 vòng → báo người dùng
   │
   └─ đạt → scripts/ship.sh NNN  → rebase lên main + verify lại → push, mở PR (body = đặc tả + tóm tắt review)
                                  → squash merge vào main → xoá nhánh, worktree
```

- Task độc lập chạy **song song**, mỗi task một worktree riêng.
- Task phụ thuộc nhau (`depends:` trong đặc tả) chỉ bắt đầu khi task trước đã merge.
- Merge **tự động hoàn toàn** khi: verify xanh (chạy local, trước và sau rebase) + Claude review đạt.
- **Không dùng CI** (GitHub Actions): `scripts/verify.sh` chạy trên máy này là cổng kiểm tra duy nhất.

## Khi nào Claude dừng lại hỏi người dùng

Claude gửi thông báo đẩy (PushNotification → điện thoại qua Remote Control) và chờ khi:
- Cần quyết định sản phẩm/thiết kế mà đặc tả và PLAN.md không trả lời được.
- Cần thao tác trên máy thật (cắm iPhone, ký app, cấp quyền, test chạy nền).
- Cần secret / tài khoản mới (Apple, Firebase…).
- Một task thất bại review 3 vòng hoặc verify đỏ không tự sửa được.
- Sắp làm việc khó hoàn tác ngoài repo (xoá dữ liệu, đổi cấu hình server).

Không báo cho tiến độ thông thường. Mỗi thông báo một dòng, nói rõ cần người dùng làm gì.

## Đặc tả task (`tasks/NNN-ten.md`)

```markdown
---
id: "001"
title: Ngắn gọn
phase: 0
depends: []
---
## Mục tiêu
## Phạm vi (file/thư mục được phép sửa)
## Yêu cầu chi tiết
## Tiêu chí nghiệm thu (kiểm tra được)
## Ngoài phạm vi
```

## Lệnh

| Lệnh | Việc |
|---|---|
| `scripts/oc-task.sh NNN` | Tạo worktree + chạy opencode cho task |
| `scripts/oc-fix.sh NNN <file-review>` | Gửi review cho opencode sửa tiếp trong cùng session |
| `scripts/oc-diff.sh NNN` | In tóm tắt + diff của task so với main (để review) |
| `scripts/verify.sh [thư mục]` | Kiểm tra: shellcheck, flutter analyze/test nếu có app |
| `scripts/ship.sh NNN` | rebase + verify → PR → squash merge → lưu trữ session opencode của task (`oc-archive.py`) → dọn dẹp |
| `scripts/clean-worktrees.sh [--dry-run]` | Dọn worktree đã merge vào main, thư mục mồ côi, bản `build-*` cũ (chỉ giữ bản mới nhất). Không đụng worktree còn thay đổi chưa commit hoặc chưa merge. `ship.sh` và `oc-task.sh` tự gọi |
| `scripts/status.sh` | Liệt kê task, worktree, PR đang mở |

## Chọn model

Chỉ dùng model DeepSeek hoặc GLM (`opencode-go/*`), không dùng provider `xingchi`. `scripts/oc-model.py` chọn cho từng lượt chạy, theo thứ tự:

1. Biến `OC_MODEL` (nếu đặt) — ép cứng.
2. `model: glm | deepseek | <provider/model>` trong front matter đặc tả.
3. Từ vòng sửa thứ 2: GLM.
4. Chấm điểm đặc tả, **≥2 điểm → GLM** (`opencode-go/glm-5.4`), còn lại → DeepSeek (`opencode-go/deepseek-v4.1-flash`):

| Dấu hiệu | Điểm |
|---|---|
| Phạm vi gồm cả `app/` lẫn `bridge/` | 1 |
| Mỗi nhóm rủi ro: quyền/bảo mật, kết nối, đồng thời, dữ liệu (tối đa 2) | 1 |
| Từ 12 yêu cầu + tiêu chí nghiệm thu trở lên | 1 |

Xem trước: `python3 scripts/oc-model.py tasks/NNN-*.md`. Đổi model của hai bậc bằng `OC_MODEL_HEAVY`, `OC_MODEL_LIGHT`.

Biến môi trường khác: `OC_ATTACH` (URL `opencode serve` để phiên hiện trên app), `OC_TIMEOUT` (giây, mặc định 3600).
