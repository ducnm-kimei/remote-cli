---
id: "172"
title: Xác minh và sửa bốn regression bridge còn lại trong verify166–169
phase: 5
depends: []
---

## Bối cảnh/phạm vi
Tiếp tục yêu cầu sửa bugverify và lỗiAutoaccess/đóngsession sau166–169. Basee76c345. Task170 bootstrap/version1.5.5 và171Fluttertest đãxong/review, chưa mergeMain. Chỉ sửa bridge/rc_bridge.py và các testbridge liênquan4ca dưới. Không đổiVERSION(task170), khôngbootstrap/app/config/dependency/scripts/golden. Không commit/push/deploy/restart/điềuphối/secret/hộithoại; chỉworktree.

## Bốn ca cần tái hiện độc lập rồi sửa gốc nếu có lỗi
1. test_automation.AutomationTest.test_relation_recorded_after_a_pending_request_rechecks_it: dòng210 expected behaviorallow actualdeny. Kiểm cờkếthừa được ghi saupending vẫn recheck/sweep đúngsession; không broadenapprovals.
2. test_hidden_sessions.HiddenSessionTest.test_unknown_id_still_returns_404: PATCHunknownUUID trả200archived thay404.166hỗtrợknowntranscriptlesschild KHÔNG cho phép archive IDbấtkỳ chưa từng đượcchứngminh/quan hệ. Giữ knownmissingchild trongledger/forceclose; unknownPATCH/DELETE/GET giữ404vàkhôngmutateDBngoàiscope. Khôngđổitestthành200choxanh.
3. test_worker_cards.WorkerCardsTest.test_hidden_worker_emits_session_update_and_card_event: dòng312 KeyErrorworker. Phânbiệt eventthôngthường đếnsớm với missingpayloadthật. Nếu testlấyeventđầukhôngđúngcontract thì updatechọnđúngworkeraudit mà vẫnkiểmfield/đúngnode; khôngxoáassertion.
4. test_worker_scale.WorkerScaleTest.test_one_pass_is_bounded_and_uses_batched_connections: expectedconnections<=4 actual92 trên500child+10000noise. Testđếm mọithreadcùngbridge nênbackgroundworker167cóthểnhiễu. Xácđịnh foregroundcalls/thread để phânbiệtcodebatchhỏng với fixturecầnisolate; khôngnớithreshold hoặc mockđườngđangkiểmtra. Giữtime<2s/51cards/+450nhưcũ.

## Kết quả verifycũ và yếu tố môi trường
Python1067tests/23failure/98error/5skip.97error AF_UNIXpathtoolong do đường .worktrees/verify166-169dài. AccountsRegistryTestsetUpstartmocktrướckhởi tạoBridge nhưngtearDownkhôngchạykhisetUpfail -> leakedlogin_session_info='fixture'/processsnapshot={} gây20failurenữa. Khôngđộnghàngloạtproduction/tấtcảfixtuređểchữaenvironment. Worktree172ngắn hơn10ký tự; coordinator sẽdùngworktreeqngắnchoverifygộpsau.

## Tiêu chí
Chỉ chạy4case trước, rồi4moduletrựctiếp và hồi quyautoarchive/forcearchive/automationnếuthật cần. KhôngfullPython/Flutter/verify.sh/benchmark; khôngnớitimeout/bỏtest. Tấtcảdaemon/fake phải côlập, khôngkết nốidaemonhost. Báo rootcause từngca, đỏtrước/xanhsau hoặc chứngminhđãxanh độc lập, lệnh/exit,sốtest, phầnchưaxácminh. Điều phối sẽ gộp170–172 và chạy1verifychung sau sửa.
