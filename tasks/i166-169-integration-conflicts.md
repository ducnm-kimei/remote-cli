---
id: "i166-169"
title: Gỡ xung đột tích hợp bridge166–169, giữ cả quan hệ CLI và cache nhẹ
phase: 5
depends: []
---

## Mục tiêu / phạm vi
Worktree đang ở merge chưa commit giữa integrate/166-169 (đã có166–168+fixverify) và task/169. Chỉ sửa bridge/rc_bridge.py và test bridge liên quan trực tiếp nếu cần. KHÔNG viết lại task hoặc điều phối, KHÔNG commit/stage/reset/abort merge, không push/deploy. Giữ tất cả thay đổi đã merge sạch và MERGE_HEAD.

## Hai conflict cần giải quyết
1. process_cwd:168 thêm tham số timeout=1 cho ngân sách probe;169 thêm _cached_process_files và _read_process_cwd. Giữ cả cache theoPID+birth-time và timeout truyền đúng vào subprocess, không để NameError timeout hoặc mất API keyword timeout. Không để cache thêm ps/lsof mỗinode.
2. refresh_snapshot:168 dùng _link_process_exclusions và self.process_environment_cache để thu Codex con bridge-managed;169 relation_only skip environment/process discovery, dùng self.process_live. Kết hợp: relation_only không probe host, nhánh thường vẫn dùng đúng link_excluded+environment cache của168, không quay về bỏ toàn bộ hậu duệ.

## Tiêu chí
- Không còn conflict marker; python compile/diff-check xanh, semantics cảhai bên giữ nguyên. Không stage, điều phối sẽ đánh dấu resolved/commit.
- Chạy test bridge liên quan chọn lọc: test_session_env, test_idle_process_budget, test_relation_cache_regressions, test_automation_server và test về spawned child trong test_session_links nếu có. Nếu fixture global worker kết nối daemon thật trong unit thì cô lập đúng như archive fixtures đã có, không truy cập secret/hội thoại.
- KHÔNG chạy Flutter/full Python suite/scripts/verify.sh/benchmark5phút. Người dùng yêu cầu review+merge main rồi build mobile TRƯỚC verify chung một lần.
- Báo cáo cuối chính xác file/lệnh/exit, những gì chưa kiểm chứng. Không đọc/sửa checkout khác, không nâng quyền hoặc auto access.
