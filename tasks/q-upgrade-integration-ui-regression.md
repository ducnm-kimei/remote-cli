---
id: "q"
title: Sửa banner nâng cấp bridge làm hỏng UI khi automation mặc định tắt
phase: 5
depends: []
---

## Phạm vi/bối cảnh
Worktreeq integrate/170-172 HEAD58fa1f3 đãgộp170bootstrap/version,171fixtures,172bridge. Fullverifylần1trênq: Flutter1790pass2skip6fail,Pythoncònchạy. Chỉ sửa app/lib/features/chat/session_automation.dart vàtesttrựctiếp; khôngđổibridge/bootstrap/fixturekhác/goldenimage/config/scripts. Khôngcommit/push/merge/deploy/điềuphối. Chỉworktree.

## Bug cần sửa
Task170 _syncBridgeAutomation nhánh!_bridgeSupported luônstate.error=_unsupportedBridgeReason kểcảAutoaccess/Automergeđềutắtmặcđịnh vàkhôngcóintentđangsaving. Bannermớichiếmmàn/tap,đổiảnhgolden vàscroll. Giữ thôngbáocầnupgrade/deferredkhingườidùngđãbật/haythửbậtautomationthật; khôngẩn lỗithật đểxanh. Bridgecũdefaultoff khôngnêncóglobalerrorbannerchỉvìthiếucapability. Thẻpendingmanualvẫnreasonunsupportedđúng; bridgeownership/appnoautoreply/sessionisolationgiữnguyên.

##6caseđãfail
- bridge_chat_golden_test Claudehistory:claude_bridge_permission.png lệch29.55%,139760px.
- chat_screen_test onetapalways/reject expectedreplyrecords actual[]; permissionfailretryexpectedrejectactualonce. Loghit-testtrúngbannerunsupported thaywidget.
- chat_history_scroll_test olderpages...expected235rowsactual195.
- activity_golden_test twoblocks:3ảnhagent_turnclosed/expanded/step lệch1.4%,6600px.

## Nghiệmthu
Tái hiệncase, sửa productionchínhxác, thêmregressiondefaultoffvsuserexpliciton/unconfirmed vàunsupported/deferredreason. Test4filetrên+sessionautomationbridge/flags/widgets vàformat/analyze xanh. KHÔNG updategolden/bỏassertion/nớitimeout. Không fullFlutter/Python/verify.sh/build; lượtverifyhiệntạivẫnPythonnền. Báo rootcause/lệnh/exitthật vàphầnchưaxácminh; coordinator review/tíchhợp.

## Phạm vi mở rộng theo review1
LượtverifyPython đãsegfault khiOpenCodePermissions cònchạyquerySQLitetrongcleanup. Được sửa bridge/rc_bridge.py vàtestbridge trực tiếp lifecycle/automation để xửlýblocker, không chỉDart. Review1lànguồn yêu cầu cụ thể. KhôngFullverify/fullPython/Flutter/build; chỉregressionPythonliênquan vàstresssubprocesscôlập. Verify1đãexit1,khôngcòntestnền.

## Review3 cuối / yêu cầu mới
Theo review-3.md, được sửa test_session_list_policy/headless/hidden_sessions/multi_account vàcodebridgeSQLrelevant. UseryêucầuchỉPython→xanhmớimerge/build;khôngrerunFlutter. Khôngláchgiớihạn3reviewround;khôngchốtcrashđãfixkhiđúngcasereprochưađượcchứngminh.
