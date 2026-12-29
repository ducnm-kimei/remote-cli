---
id: "170"
title: Sửa mất Auto access sau cập nhật app do managed bridge cùng version không nâng cấp
phase: 5
depends: []
---

## Yêu cầu người dùng
Sau app171/merge166–169, Auto access không còn tự duyệt; ảnh phiên OpenCode trên Mac hiện thẻ todowrite với lý do “backend chưa hỗ trợ tự duyệt trên bridge; bạn có thể duyệt tay”. Người dùng còn báo đóng session Claude trên Mac vẫn lỗi. Điều phối kiểm tra nguyên nhân phiên bản trước, không restart/đóng thử phiên thật.

## Bằng chứng đã kiểm tra (không phải dữ liệu secret)
- Main e76c345, bridge nguồn VERSION1.5.4, SHA cb3ee3de65f5c95e51bc9f6019916237e530ec54faaf165b9bbb3c6f241defd4.
- Mac listener4097 PID95103 chạy rc_bridge_managed.py. Filemanaged đã cài VERSION1.5.4, SHA d896dd5704b7ca25b0d7690ca2d2b96d93e40a5e53a8ebd5547ae111c1f369ae, không có opencodePermissionAutomation/classOpenCodePermissions. SHA file không chứng minh runtimeSHA; không có quyền đọc credential để gọi infoauthenticated trong lượt điều phối.
- bootstrap.dart740–742 _upgradeIfNewer bỏ qua nếu compare==0&&managedBridge; bridge source vẫn1.5.4 trước/saumerge nên app mới có thể không nâng cấp bridge.
- session_automation.dart572–599 tạo client OpenCode chỉ khi /info top-level opencodePermissionAutomation=true;996–1008 sinh chính xác lý do trong ảnh. App mới bỏ fallbackauto-replythiếtbị; thiết kế167 vẫn phải giữ bridgeownership.
- Không được nhầm PID13951 port4999 scratchfixture với bridgeMac4097. Worker KHÔNG truy cập cả2process/fileinstalled ngoàiworktree.

## Phạm vi
bridge/rc_bridge.py (version/metadata upgrade nếu cần), app/lib/core/bridge/bootstrap.dart và models/client nếu trực tiếp cần, app/lib/features/chat/session_automation*.dart/controls chỉ nếu cần cho thông báo capability/deferred, testtrực tiếp và docs bridge liên quan. Không sửa permission toàncục/config OpenCode, không dependency mới, không đụng scriptsđiềuphối hoặc codekhác.

## Việc cần làm / tiêu chí nghiệm thu
1. Tái hiện appmới+managedbridgecũ cùng1.5.4 thiếucapability qua test bootstrap/automation. Sửa gốc luồngversion/SHA để source thayđổi không bị bỏqua vôđiều kiện. Tăng version bridge hợp lý cho release mới (vídụ1.5.5), đồngthời kiểm nhánh equalversion/differentsha có behavior antoàn; olderbundled không downgrade bridge mới. Không thêmhashdependencyngoài PLAN, ưu tiên utilđãcó.
2. Chỉ dùng verifiedruntimeSHA (info bootstrap=managed) khi so code đangchạy, không SHA tươngthích của filecạnh. Bridge cùngversion+sameSHA không restart; khácSHA đi guardedupgrade nếu safe. Missing/unknownSHA không tự ép thaycode hay rollback rủiro; báo rõ nângcấp cầnthiết.
3. Giữ guardedprepare/lock/rollback/healthcheck và busy/pending safety. Không hạ gate antoàn, không tựapprove quyền để hếtbusy, không resetbusy. Nếu nângcấp bịhoãn app nói đúng vìsaotạmthờiAutoaccesschưahoạtđộng; không báo đồngbộcờthànhcông khi bridgecũ khônglưu.
4. Sau nângcấp thànhcông app đọc lại capability/cờ đúng session để Autoaccesshoạtđộng; flags tườngminh/cha-con/sessionkhác không lệch; không appautomaticreply trùng, bridgecũ vẫnmanual. Không tự bậtAutoaccess/Automerge phiênmới/fork/handoff.
5. Với lỗi đóngClaude: đốichiếu đường capability/version và existing166fix, thêmtest nếu nângcấp bỏqua khiếnapp dùngcodearchivecũ. KHÔNG đoánlỗicodearchive mới khi thiếuID/error thật; báo phầnchưaxácminh và metadata cầnuser.
6. Chỉ testfileliênquan, analyze/format nếu sửaDart; KHÔNG fullFlutter/fullPython/scripts/verify.sh/build/deploy. Verifychungmain đangchạynền, Flutterđãxong nhưngPythoncònchạy; tránhfullsuite trùng. Báo lệnh/exitthật, khôngbỏtest/nớiassertion.

## An toàn và bàn giao
Worktreeriêng, agentbuild quađiềuphối. Không đọcfile ngoàiworktree, secret/password/config, hộithoại/jsonl; không gọi daemonthật, SSH, signal/restart/kill hay đóngsessionthật. Không commit/push/merge hoặc viếtđiềuphối. Viết báo cáo ngắn rootcause, changelist, test, hạnchế. Điều phối sẽreview/tíchhợp/build và chỉ cậpnhậtbridgequa luồng antoàn sau khi khôngbusy.
