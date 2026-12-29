---
id: "096"
title: Tích hợp 091–095, sửa lỗi gate và chuẩn bị bản mobile
phase: 6
depends: []
---

## Mục tiêu

Theo yêu cầu người dùng ngày 2026-12-08, gộp toàn bộ thay đổi hiện có của task 091, 092, 093, 094 và 095 thành một bản tích hợp để kiểm tra, build mobile và deploy. Các task nguồn đã có commit nhưng 091–094 còn thay đổi chưa commit; phải đưa cả phần đó vào cây tích hợp.

## Đầu vào bắt buộc

- `task/091` và phần thay đổi chưa commit trong `.worktrees/091`.
- `task/092` và phần thay đổi chưa commit trong `.worktrees/092`.
- `task/093` và phần thay đổi chưa commit trong `.worktrees/093`.
- `task/094` và phần thay đổi chưa commit trong `.worktrees/094`.
- `task/095` tại commit hiện có trong `.worktrees/095`.

Điều phối đã chuẩn bị một worktree tích hợp từ `origin/main` và áp dụng các đầu vào trên. Nếu có conflict, worker phải giải quyết trong worktree tích hợp, bảo toàn hành vi và test của từng task. Không sửa các worktree nguồn.

## Phạm vi

Tất cả file app/bridge/test/docs được thay đổi bởi 091–095 và các file cần thiết để sửa conflict/regression trực tiếp do tích hợp. Không sửa checkout điều phối, không sửa task nguồn, không thêm dependency. Không triển khai task khác.

## Yêu cầu nghiệm thu

1. Giữ đúng mục tiêu task 091: bridge/account discovery không làm mất auth/capability đã xác minh, không giữ lock khi chờ probe, retry/invalidation/TTL đúng, account unknown không fallback sai, và `account.busy` không chặn phiên hợp lệ. Kết quả auth đã giao nhưng quá TTL phải được kiểm tra lại.
2. Giữ đúng mục tiêu task 092: nguồn hết limit chuyển được dù còn terminal/headless/quyền sót mà không archive nguồn đang bị giữ; nguồn chưa hết limit vẫn bị chặn; đích lỗi độc lập; account ẩn/chưa đăng nhập hiện lý do và đường khôi phục; UI sheet/banner không tràn.
3. Giữ đúng mục tiêu task 093: quyền thông báo dựa trên trạng thái OS thật, retry/coalesce đúng, settings hiển thị và mở quyền/cài đặt đúng; không sửa chính sách notification khác.
4. Giữ đúng mục tiêu task 094: cài/gỡ provider không dispose/restart session đang chạy; config/key vẫn lưu có backup; áp dụng khi rảnh hoặc xác nhận rõ khi ép ngắt; cảnh báo form không lộ key.
5. Giữ đúng mục tiêu task 095: lane/project/global list chỉ đổi thứ tự theo assistant response hoàn tất có text; tool/thinking/status/permission/todo/child activity không tự đẩy thứ tự; activity/watchdog/badge/archive vẫn đúng; cache/reconnect/bridge pagination không tạo thứ tự giả.
6. Sửa các lỗi đã có bằng chứng trong log gate 095: nhóm Flutter test fail về connection forwarder, bridge notification/chat, worktree snapshot request counts và multi-CLI layout; bridge `test_soft_denied_tools_do_not_offer_interactive_permissions` bị thiếu `status`. Đồng thời xử lý format/analyze gate của 091–094 và conflict do các task cùng sửa bridge/models/handoff/rc_bridge.
7. Worker lập todo tiếng Việt, chỉ chạy format/analyze và test liên quan tới các lỗi đang sửa; không chạy `scripts/verify.sh`, không build/deploy. Mọi lệnh Flutter phải dùng helper khóa chung nếu helper đã có trong worktree; không chạy test Flutter chồng tài nguyên.
8. Không đọc secret, credential, transcript/database thật; chỉ fixture/fake. Không restart/dispose server thật. Không commit/push/PR/merge; wrapper điều phối sẽ verify và commit.

## Bằng chứng lỗi hiện tại trên cây nguồn

- Full verify 091–094 trước tích hợp đều `fail` vì formatter đã sửa file Dart trong lúc verify; Python tương ứng vẫn xanh (091: 351 pass/4 skip; 092–094: 336 pass/4 skip). Cây tích hợp phải format ổn định trước khi chạy gate.
- Full verify 095 đã chạy hết formatter/analyze nhưng Flutter có 8 failure: connection forwarder, bridge notification/chat, worktree snapshot request count và multi-CLI layout; bridge có 1 error `test_soft_denied_tools_do_not_offer_interactive_permissions` do test truy cập `tools[-1]["status"]` nhưng payload thiếu status. Bằng chứng và bản sao đặc tả nguồn đã được đặt trong `.runs/integration-096/` của chính worktree tích hợp; chỉ đọc tại đó, không truy cập checkout khác.
- Review đọc 091 phát hiện P2 tại `bridge/rc_bridge.py`: mốc TTL auth pending được ghi khi future hoàn tất, nên kết quả có thể được giao quá 30 giây sau khi probe thực tế xong. Thêm test đồng hồ/Event quá TTL và sửa mốc theo yêu cầu đặc tả, không nới TTL.
- Các worktree nguồn 091–094 có thay đổi chưa commit. Bản tích hợp đã áp dụng các diff đó vào branch `task/096`; không quay lại commit cũ hoặc bỏ phần dirty.

## Gate sau worker

Sau khi worker hoàn tất, điều phối review diff/phạm vi và báo cáo. Chỉ chạy **một lượt full `scripts/verify.sh` trên cây tích hợp cuối** sau khi mọi sửa lỗi đã chốt; nếu gate đỏ, giao worker sửa rồi chạy lại theo nhu cầu bắt buộc, không build từ gate đỏ. Chỉ sau gate xanh mới chạy build iOS Release và deploy thiết bị đã được cấp quyền.

## Báo cáo

Ghi rõ file thay đổi, conflict đã giải quyết, test/analyze liên quan và giới hạn chưa kiểm chứng. Không nhận task đạt chỉ vì wrapper exit 0; phải có `verify.status=ok` và log exit 0.
