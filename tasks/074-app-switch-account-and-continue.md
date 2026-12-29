---
id: "074"
title: App — chuyển tài khoản/CLI khi hết limit hoặc thủ công, tự chạy tiếp từ chỗ dở, hiện "Xác nhận hiểu" và chờ reset
phase: 6
depends: ["073", "068", "011"]
---
## Mục tiêu
Người dùng có thể (a) khi session Claude báo hết limit, hoặc (b) bất cứ lúc nào bằng menu, chọn **đích** = account Claude khác trên cùng server / CLI khác (antigravity, opencode). App gọi bridge lấy gói bàn giao (task 073), tạo session ở đích, gửi `continuationPrompt` để agent **tự chạy tiếp ngay** (pha 0 tìm hiểu → pha 1 làm tiếp), lưu liên kết cũ → mới, archive session cũ sau khi bàn giao được nhận.

## Quyết định của người dùng (2026-12-07)
- Chuyển xong tự chạy tiếp, không chờ nhắn.
- Hết limit **hỏi chọn đích** (không tự đổi) — tự chuyển theo thứ tự ưu tiên để task 075.
- Hết limit tất cả account Claude thì được chuyển sang CLI khác.

## Phạm vi
`app/lib/features/handoff/**`, `app/lib/core/agents/backend_capabilities.dart` (capability `handoff` cho Claude/antigravity), `app/lib/core/bridge/**` (client gọi `handoff-packet`, đọc `limit` của account), `app/lib/features/chat/chat_screen.dart` (chỉ menu chuyển, vùng thẻ limit/bàn giao và nối UI mới), các file chat mới dành riêng cho bàn giao nếu cần, test tương ứng. Fake mới đặt tên riêng cho account handoff. Được đọc API lanes/session policy hiện có để gọi lại; không sửa `lanes_controller.dart`, `lane_state.dart`, `lane_reducer.dart`, `chat_controller.dart`, `chat_state.dart`, `chat_reducer.dart`, `session_automation.dart` hoặc logic tải danh sách/loading của 059/067.

## Yêu cầu
1. **Thẻ hết limit** trong chat khi session có `error.code == "usage_limit"`: hiện account đang bị khoá + giờ reset (giờ địa phương), rồi danh sách đích: account Claude khác của server (trạng thái đăng nhập, plan, "limit đến HH:mm" → vô hiệu hoá), CLI khác đã đăng nhập, và "Chờ reset rồi tự tiếp tục". Mỗi đích ghi rõ backend/model và, với CLI khác nhà cung cấp, một dòng nhắc ngữ cảnh code sẽ gửi sang nhà cung cấp đó. Tất cả account Claude đều khoá → thẻ nêu giờ reset sớm nhất, vẫn cho CLI khác và chờ reset.
2. **Menu "Chuyển tài khoản/CLI…"** ở màn chat cho session Claude/antigravity/opencode, dùng cùng danh sách đích, cùng luồng (không cần đang hết limit). Thao tác khi session đang chạy: yêu cầu dừng (interrupt) trước, không kill; đang chờ quyền/câu hỏi thì chặn kèm lý do.
3. **Luồng chuyển** (một service, mọi cặp nguồn/đích; mở rộng `HandoffService`/`LaneLink` thay vì viết mới): gọi `handoff-packet` → tạo session đích (Claude/antigravity qua bridge với `handoffPacketId`; opencode qua `OpencodeClient.createSession`) cùng thư mục → (đích opencode và `summaryPending`: chạy `summaryRequest` bằng `TemporaryPromptRunner` trên model đích rồi thay `{{SUMMARY}}`; lỗi → bản cơ học) → lưu `LaneLink` bền (gồm `packetId`, backend/account hai phía) → gửi `continuationPrompt` bằng message ID ổn định (đối chiếu khi timeout như `resume()` hiện có) → điều hướng sang session mới → archive session cũ theo quy tắc 068 (chỉ sau khi đã nhận, archive lỗi thì giữ liên kết và thử lại, không gửi lại). Không tạo trùng khi bấm hai lần hoặc restart app giữa chừng.
3b. Gửi `depth` theo ngữ cảnh (limit → `standard`, thủ công khi rảnh → `lite`); thẻ/menu cho đổi sang mức kia và ghi ước lượng token vào mô tả đích.
4. **Tự chạy tiếp:** prompt luôn gửi ngay; agent tự làm pha 0 (chỉ đọc) rồi pha 1. Nếu session cũ không còn việc dở thì agent chỉ trả "XÁC NHẬN HIỂU" và dừng (đã nằm trong prompt 073).
5. **Hiển thị "XÁC NHẬN HIỂU":** tin đầu của agent trong session mới có khối này → app hiện nổi bật (thẻ thu gọn được, mặc định mở) kèm nút "Dừng" để người dùng chặn kịp nếu thấy lệch. Không bắt buộc bấm gì; chỉ là cơ hội can thiệp. Tin bàn giao do app gửi hiển thị gọn (ẩn nội dung dài sau "Bản bàn giao"): mở rộng `isHandoffMessage` (`handoff_transcript.dart`) nhận cả tiêu đề mới `Bạn đang TIẾP TỤC công việc dở từ phiên trước (` lẫn định dạng cũ của task 011.
6. **Chờ reset:** chọn "Chờ reset" → gọi `POST /sessions/{id}/resume-at` của bridge (task 073 B3; chạy được khi app đóng) với prompt ngắn gửi vào **chính session cũ** ("Limit đã reset, tiếp tục từ chỗ dở; làm Pha 0 trước"). Hiển thị "Sẽ tiếp tục lúc HH:mm", huỷ được; nhận `session.resume_failed` thì hiện lại thẻ chọn đích.
7. **Chống vòng lặp & trùng:** chuỗi chuyển ghi các nơi đã đi qua; đích bị khoá/đã đi qua không được chọn lại. Chuyển thất bại giữa chừng (không tạo được session, bàn giao chưa nhận) → session cũ giữ nguyên, báo lỗi rõ, cho thử lại.
8. **Thông báo:** tái dùng `NotificationKind.handoff` ("Đã chuyển từ claude1 sang claude2 và đang chạy tiếp"); hết limit mà không ai chọn thì thông báo một lần "Session X hết limit — chọn tài khoản để tiếp tục".
8b. **Model và quyền ở đích:** đích Claude dùng model mặc định của account đích (hoặc model cùng họ nếu có); đích opencode/antigravity mặc định model dùng gần nhất trên backend đó, cho chọn lại trong thẻ. Phiên mới kế thừa chế độ quyền/auto access của phiên nguồn, không nâng quyền.
9. Không gửi gì lên bên thứ ba ngoài server của người dùng; không lưu secret; `LaneLink` cũ (`lane_links.v1`) đọc được.

## Kiểm thử
- Dart: hết limit → thẻ có đúng đích (account khoá bị vô hiệu, đăng nhập thiếu bị ẩn, tất cả khoá → chỉ còn CLI khác và chờ reset); chọn đích → thứ tự gói → tạo → lưu link → gửi (message ID ổn định) → archive cũ; timeout gửi nhưng server đã nhận không gửi trùng; archive lỗi giữ link và thử lại; bấm đôi/restart không tạo session thứ hai; đang chờ quyền thì bị chặn.
- Dart: "XÁC NHẬN HIỂU" hiện thẻ; tin bàn giao hiển thị gọn; chờ reset gửi đúng một lần, huỷ được, hẹn lại tối đa 3 lần.
- Cặp chéo: Claude→Claude (account khác), Claude→antigravity, Claude→opencode, opencode→Claude đều chạy qua cùng service (fake client).
- Test cũ xanh (đặc biệt handoff opencode của 011/068).

## Tiêu chí nghiệm thu
1. `scripts/verify.sh` xanh. 2. `flutter build ios --simulator --debug` thành công. 3. Báo cáo luồng thực tế trên server có ≥ 2 account Claude (nếu máy thật chưa có thì ghi rõ phần chưa kiểm chứng bằng máy thật cho người dùng).

## Bàn giao triển khai / chạy song song (2026-12-07)

- 073 đã tích hợp qua PR #63, commit main `3c07efe`; đọc `docs/multi-cli/HANDOFF.md` và API/test thực tế trong bridge. Không sửa Python bridge hoặc tạo backend API mới trong task app này.
- Bridge packet nhận nguồn Claude/Antigravity, trả lỗi rõ với nguồn OpenCode. Nguồn OpenCode dùng hạ tầng xuất/tóm tắt của `HandoffService`/`TemporaryPromptRunner` hiện có; chuẩn hoá về cùng service/link và cùng kỷ luật neo gốc/Pha 0, không gọi một endpoint đã biết không hỗ trợ. Nếu thiếu một trường cần thiết thì mở rộng adapter trong phạm vi bridge client hoặc file handoff mới, không sửa controller dùng chung.
- Task 083 chạy song song: nó sở hữu watchdog, quyền agent con, state/controller chat/lanes và notify. 074 sở hữu handoff/bridge client/capability. Trong `chat_screen.dart`, 074 chỉ sửa menu và vùng `LaneLinkBanner`/`HandoffProgress` để nối thẻ limit, hẹn reset, xác nhận hiểu. 083 chỉ thêm vùng watchdog riêng, không sửa vùng bàn giao/menu. Dùng widget/file mới để phần nối trong màn chat nhỏ; không viết lại toàn bộ build hoặc format thay đổi không liên quan.
- Nhận diện tin bàn giao mới mở rộng `isHandoffMessage` trong `handoff_transcript.dart`; dùng đường render bàn giao đã có. Thẻ “XÁC NHẬN HIỂU” đặt trong widget handoff mới và nối ở vùng bàn giao. Không sửa `message_view.dart` hoặc pipeline stream/markdown (dành cho 058).
- Thông báo tái dùng sự kiện hoàn tất handoff/cơ chế sẵn có; không sửa engine notify dùng chung của 083. Nếu thật sự cần điểm nối dùng chung ngoài phạm vi, ghi rõ blocker và API nhỏ cần nối, không tự thay chính sách quyền hoặc phần của worker khác.
- Giữ tương thích với các cập nhật kết nối 077 sắp lên main; không khôi phục cách báo mất SSH/tải lại chat cũ. Worktree hiện tại là duy nhất, không đọc/sửa worktree 083 hay checkout chính.
- Tác vụ verify/build dài chạy nền có log và mã thoát trong worktree; theo dõi cho tới khi kết thúc, tránh timeout công cụ 120 giây giết kiểm tra. Verify một lần ở cuối, chỉ chạy lại khi đỏ và đã sửa; build iOS một lần sau verify xanh. Không tạo tải stress hoặc dùng account/secret thật để kiểm thử.

## Bổ sung theo phản hồi người dùng (2026-12-07 22:01 +07)

Người dùng báo sau cập nhật không còn thấy chọn tài khoản Claude khi mở session mới, app ngầm chọn một tài khoản không rõ; đồng thời không thấy chỗ đổi tài khoản cho session hết limit. Hoàn tất hai luồng cùng task 074 hiện có, không mở worker trùng hoặc bắt đầu lại phần bàn giao đã viết.

1. **Session mới luôn nêu rõ tài khoản Claude.** Khi chọn Claude phải thấy mục tài khoản kể cả server chỉ có một tài khoản. Hiện tên/nhãn nhận diện và trạng thái đăng nhập, trạng thái limit/giờ reset nếu có. Tài khoản gần nhất của đúng server được chọn sẵn khi còn hợp lệ, và lựa chọn phải được hiển thị rõ. Không gửi `account=null` rồi dựa vào tài khoản mặc định khi dữ liệu tài khoản đang tải/lỗi/rỗng hoặc lựa chọn đã mất hiệu lực.
2. **Tải dữ liệu tài khoản có trạng thái rõ và cập nhật lại được.** Tài khoản được trả về muộn sau khi sheet mở phải xuất hiện và được đối chiếu lựa chọn; đổi server không giữ ID của server trước; lỗi tải có nút thử lại và không biến thành “chỉ có một account”. Giữ khả năng chuẩn bị/đăng nhập CLI và cách chuẩn hoá project root của 089.
3. **Chọn đúng ID khi tạo.** Tài khoản chọn trong sheet phải được truyền đến request tạo session, không thay bằng account đầu tiên/mặc định trong adapter. Hiện tài khoản đang dùng ở chat Claude để người dùng kiểm chứng. Tài khoản ẩn không được tự chọn; tài khoản đăng xuất/hết limit phải có giải thích và không bị chọn ngầm để gửi.
4. **Đổi khi hết limit và chủ động đều truy cập được.** Menu chat Claude phải có “Chuyển tài khoản/CLI…”, và session `usage_limit` phải hiện thẻ chọn đích (kể cả mở lại chat sau khi lỗi đã xảy ra). Luồng Claude → Claude account khác phải chạy qua packet/service chung, giữ mục tiêu và trạng thái dở, gửi tiếp đúng một lần và chỉ archive nguồn sau khi xác nhận nhận ở đích. Không tự chuyển sang account/CLI khác nếu người dùng chưa chọn.
5. **Khả năng nhận diện tài khoản và limit.** Đọc dữ liệu thật từ API/các provider hiện có; không suy ra số account chỉ từ các session đang hiện. Kiểm tra tương thích `usage_limit` và các dạng lỗi hạn mức cũ đang hỗ trợ; không biến lỗi đăng nhập/kết nối thành hết limit.
6. **Bổ sung phạm vi (thay mục mâu thuẫn ở trên):** được sửa `app/lib/features/lanes/global_lanes_screen.dart`, `lanes_screen.dart`, `claude_accounts.dart`, `session_cli_picker.dart` và widget/model mới riêng cho chọn account; test tương ứng. Trong `chat_screen.dart` thêm vùng tài khoản hiện tại và menu/thẻ bàn giao, không viết lại controller/markdown. Được sửa `bridge/rc_bridge.py` và test bridge **chỉ nếu cần API nhỏ cho đọc trạng thái resume-at và chống trùng tạo đích qua restart** như điểm review đã nêu; không sửa logic recovery của 063 hoặc bảo vệ cây phiên của 086. Có thể chỉnh fake dùng chung chỉ để tương thích hợp đồng mới, không làm yếu test.
7. **Nghiệm thu bổ sung:** widget test một account vẫn thấy danh tính, hai account về bất đồng bộ vẫn chọn được, đổi server không lẫn ID, tải lỗi/rỗng không tạo bằng account mặc định; test request tạo truyền đúng account người dùng đã chọn. Kiểm thử menu/thẻ limit trên màn chat thật qua fake transport, không chỉ render widget độc lập. Giữ test service về double tap/timeout/restart không tạo/gửi trùng và không archive nguồn sớm; đọc lại được lịch resume sau restart/mất sự kiện.
8. Hợp nhất `origin/main` mới trước khi hoàn tất, giữ các thay đổi 077/080/084/085/071/089 và các task đã tích hợp sau đó. Các file merge từ main là đầu vào, không phải lý do được sửa ngoài phạm vi. Chưa kiểm chứng với account/model thật thì báo đúng giới hạn đó; không gọi model thật, không đăng xuất hoặc sửa account của người dùng.

## Hợp đồng tích hợp với 086 (2026-12-07, sau review)

- Archive nguồn sau handoff là thao tác tự động. Nguồn Claude/Antigravity phải qua PATCH `reason=handoff`, giữ cổng bảo vệ cây phiên trên server; không dùng PATCH được server hiểu là lưu trữ thủ công. Chỉ bỏ qua đúng đích khi đó là con trực tiếp thật đã nhận tiếp quản; con/sibling khác vẫn giữ nguồn.
- Được chỉnh đúng điểm lấy `LaneLink` trong `app/lib/features/lanes/session_tree_guard.dart` (sau khi nhập code 086) để reference takeover dùng `link.targetBackend` và ID đích đã bỏ tiền tố app đúng một lần. Không viết lại chính sách cây/guard của 086.
- Sau khi nhận 063, giữ cả receipt `recovered` lẫn xác nhận `accepted` của bridge; không lấy một phía khi giải quyết conflict. Giữ nguyên hồi phục/outbox/controller của 063 ngoài những dòng ghép tương thích cần thiết.
