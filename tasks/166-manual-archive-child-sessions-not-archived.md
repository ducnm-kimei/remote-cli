---
id: "166"
title: Điều tra lưu trữ thủ công phiên cha báo còn phiên con không lưu trữ được trên máy Mac
phase: 5
depends: []
---

## Mục tiêu

Khi người dùng lưu trữ (archive) thủ công một phiên cha trên app và chọn đóng cả cây (cha kèm con), mọi phiên con phải được lưu trữ theo. Hiện app báo có phiên con không lưu trữ được dù người dùng đã chọn đóng cha thì đóng cả con. Tìm nguyên nhân gốc trên các phiên thật trong máy Mac này, rồi sửa.

## Nguyên tắc chung cho mọi CLI

Lỗi và cách sửa áp dụng cho **cả bốn CLI** (Claude, OpenCode, Codex, Antigravity), mọi cặp cha–con cùng hoặc khác CLI. Ba phiên ở mục dưới (Claude, Codex) chỉ là ca đã gặp, không phải phạm vi. Không sửa riêng một CLI: dùng một đường lưu trữ cây chung, và mỗi CLI phải có test riêng cho vai trò cha, con và cháu. Nếu nguyên nhân khác nhau theo CLI, sửa cả những CLI chưa từng báo lỗi mà phân tích cho thấy có cùng điểm yếu.

## Bối cảnh

- Commit `eb6bf8a` (PR #123, "Force-close session trees across supported CLIs") vừa gộp vào main và đã đổi `bridge/rc_bridge.py`, `app/lib/features/lanes/session_cleanup.dart`, `global_lanes_screen.dart`, `rc_bridge_client.dart`, `bridge/tests/test_force_archive.py`. Bản app build 170 trên iPhone đã chứa commit này, nên lỗi vẫn còn sau PR đó hoặc nằm ở trường hợp PR chưa phủ.
- Task 165 đã thêm quan hệ cha–con xuyên CLI. Con có thể thuộc CLI khác với cha.

## Phiên đã gặp lỗi (từ ảnh chụp app trên iPhone, dự án `remote-cli`, server Mac)

Danh sách còn 3 phiên không lưu trữ được dù đã chọn đóng cả cây:

| Phiên | CLI | Tài khoản | Tuổi | Trạng thái trong app |
|---|---|---|---|---|
| "Mất kết nối SSH trên simulator" | Claude Code | `.claude` | ~1 ngày | Đã dừng |
| "đồng ý đưa vào rồi cho worker làm …" | Claude Code | `.claude` | ~2 ngày | Đã hoàn tất |
| "trong app này đang kết nối từ điện tho…" | Codex | (không hiện) | ~1 giờ | Đang nghỉ, nguồn Terminal |

Hai phiên Claude đã tồn tại 1–2 ngày, tức có trước commit `eb6bf8a` và trước lần cài bản build 170, nên cạnh cha–con của chúng có thể lưu theo cách cũ. Phiên Codex mở từ terminal. Cần xác định quan hệ của cả ba phiên này với phiên cha mà người dùng vừa đóng (cha nào, cạnh nào, nguồn cạnh) và vì sao từng phiên không được lưu trữ. Hiện tại `Đã lưu trữ` có 163 phiên.

## Việc cần làm

1. **Điều tra trên máy Mac này (chỉ đọc trước khi sửa).** Liệt kê các phiên thật mà người dùng vừa lưu trữ thủ công và bị báo lỗi: tìm trong dữ liệu bridge (ledger, `session_links`, trạng thái archive), dữ liệu phiên của từng CLI (Claude, OpenCode, Codex, Antigravity) và log bridge. Với mỗi phiên con không lưu trữ được, ghi lại: backend, ID, quan hệ tới cha (nguồn cạnh: native `parent_id`, `metadata.rcParent`, ledger hay wrapper), trạng thái lúc đó (đang chạy, chờ duyệt, tiến trình còn sống, lease), và thông báo lỗi hay mã trả về chính xác của bridge.
2. **Tái hiện bằng test.** Dựng fixture khớp dữ liệu thật vừa điều tra (không đưa secret hay nội dung hội thoại vào repo) và chứng minh test đỏ trước khi sửa.
3. **Xác định nguyên nhân gốc** trong các hướng sau, loại trừ từng hướng bằng bằng chứng: (a) app không gửi hết các con khi đóng cây (cạnh thiếu hoặc nằm trang khác); (b) bridge không duyệt tới con vì cạnh thiếu, khác backend, khác server hay khác dự án; (c) con vẫn đang chạy hoặc có tiến trình, nên bridge từ chối hay kill không được; (d) con thuộc CLI mà lệnh archive/force-close chưa hỗ trợ; (e) thao tác cho kết quả từng phần nhưng app đọc kết quả sai và báo lỗi nhầm.
4. **Sửa** tại nguyên nhân gốc. Đóng cả cây phải: lưu trữ mọi hậu duệ đã biết, kể cả cháu và khác CLI; báo chính xác phiên nào thất bại cùng lý do bằng tiếng Việt dễ hiểu; không báo lỗi khi tất cả đã được lưu trữ; không động tới phiên ngoài cây hay của dự án khác.

## Phạm vi

- `bridge/rc_bridge.py` và test bridge liên quan (`bridge/tests/test_force_archive.py`).
- `app/lib/features/lanes/`, `app/lib/core/bridge/` và test trực tiếp liên quan.
- Không đổi thiết kế giao diện, không dọn hàng loạt các phiên đã archive trước đó, không sửa lịch sử quan hệ trong ledger bằng suy đoán.

## Tiêu chí nghiệm thu

- Báo cáo điều tra ghi rõ nguyên nhân gốc kèm bằng chứng từ phiên thật (đã che secret) và các hướng (a)–(e) nào bị loại trừ.
- Có test tái hiện lỗi (đỏ trước, xanh sau) cho ít nhất: cha có con cùng CLI, con khác CLI, cháu qua nhiều CLI, con còn đang chạy hoặc chờ duyệt. Ma trận test phủ đủ cả bốn CLI ở vai trò cha, con và cháu, kể cả phiên mở từ terminal; không CLI nào chỉ được kiểm tra gián tiếp.
- Lưu trữ thủ công cha với tùy chọn đóng cả con trên phiên thật đã gặp lỗi: tất cả con được lưu trữ, app không còn báo lỗi; nếu con nào thật sự không thể đóng, thông báo nêu đúng phiên và lý do.
- `flutter analyze`, `dart format` và test của file liên quan xanh; test bridge liên quan xanh.
