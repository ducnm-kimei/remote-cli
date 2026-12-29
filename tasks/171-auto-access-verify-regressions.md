---
id: "171"
title: Sửa18 regression Flutter Auto access của verify166–169
phase: 5
depends: []
---

## Mục tiêu
Tiếp tục yêu cầu sửa bug verify đã giao; lượt verify chung main e76c345 cho Flutter1765passed/2skip/18failed. Task170 (bootstrap managed upgrade) đã kết thúc, không có Flutter kiểm tra nào của170 đang chạy. Không sửa lại170, không chạy fullsuite trùng lượt verifyPython đang chạy.

## Bằng chứng lỗi
- app/test/core/bridge/codex_parity_test.dart:6 lỗi.4ma trận access/merge ở176, unparsed operations224, reconnect240 mong không córequests nhưng thấyPOST /automation/evaluate (2/4/1lần). Evaluate không phải approvalreply; cần kiểm đúng noautomaticreply và test đúng contract bridgeownership, không bỏ assertion bảo vệ manual/isolation/reconnect.
- app/test/features/chat/bridge_chat_golden_test.dart:1lỗi ở270 không thấy đúng1text “Chưa tự duyệt: Auto access và Auto merge đang tắt cho session này”. Đây là missingtext, chưa có chứngminh goldenimage mismatch.
- app/test/features/chat/auto_approval_progress_test.dart:11lỗi Expected1 Actual0:3backend tenBash approvals;idle/completed/error/aborted reset;sessionidle/sessionerror/finalanswer remove;reload/reopen nojournalreplay. Assertions42/90/119/212.
- Đây là logtest đã trích, không cần đọc checkoutkhác/logngoàiworktree.

## Phạm vi
Ba filetest trên, app/test/features/chat/automation_test_support.dart và app/test/support/ nếu fixture liên quan cần sửa. Nếu codeproduction sai: chỉ app/lib/features/chat/auto_approval_progress.dart hoặc fileprogress trực tiếp liênquan (không session_automation.dart/bootstrap do170đã sửa), thêmtest trước sửa và báo rõ rootcause. Không dependency/config/goldenimage/scripts/bridgecode.

## Tiêu chí
1. Tái hiện3filetest; phân biệt kỳvọng/fixturetheothiếtkếcũ với codebug. Giữ167 bridge tựduyệt và appchỉđặtcờ/hiểnthị, APIevaluate khôngtựreplytừthiếtbị. Test phải vẫn bắt được replytừappnếu xảyra và quyếtđịnh manual/reconnect/dedup đúng.
2. Progress nhận auditpermission.automated từbridge đúngluồng thayvì dựavàoappreplyđãbỏ; vẫn đếm10approvalsthành1progressupdate transient, reset mọiendstate, khôngreplayhistory. Fixturekhông kết nối daemonthật.
3. Goldenfile không tự ghiđè ảnh; giữ UIcóthẻduyệttay và lýdo đúngsourcebridge. Nếu renderthayđổi hợp lệ ghi rõ đểreview, không nớiasertionchoxanh.
4. Chỉformat/analyze/test3file và regressionfixtureliênquan. KHÔNG fullFlutter/fullPython/scripts/verify.sh/build/deploy/commit/push/merge/điềuphối. Không đọc/sửa ngoàiworktree; khôngsecret/hộithoại/jsonl. Không tựbậtquyền/automerge.
5. Báo cáo từnglỗi→rootcause→sửa→lệnh+exit thực; không đánh dấu fullverifyxanh vì targetedtestxanh.
