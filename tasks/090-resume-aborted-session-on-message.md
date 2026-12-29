---
id: "090"
title: Gửi tin nhắn mới để tiếp tục ngay phiên đã Abort/Dừng trên mọi CLI
phase: 6
depends: ["063"]
---

## Yêu cầu người dùng (2026-12-07)

Người dùng lỡ bấm Abort ở phiên điều phối trước và không gửi tiếp để khôi phục được. Sau khi một lượt đã bị Abort/Dừng, chỉ cần gửi tin nhắn mới trong chính phiên đó là tiếp tục được. Áp dụng OpenCode (v1/v2), Claude và Antigravity. Khi 063, 074 và task này đã tích hợp, verify xanh thì deploy lên **Iporn 14 Pro** của người dùng.

## Mục tiêu

Abort chỉ kết thúc lượt hiện tại. Phiên và lịch sử còn dùng được; một tin nhắn mới là hành động tiếp tục rõ ràng của người dùng, không cần bấm “Tiếp tục phiên”, tạo lane khác hoặc đổi tài khoản. Kế thừa logic recovery/idempotency của 063, giữ picker/handoff của 074 và cây phiên của 086.

## Phạm vi

- `app/lib/core/agents/multi_agent_client.dart`, client OpenCode v1/v2 và bridge adapter: phần abort, kết thúc lượt, gửi/thử lại tin nhắn.
- `app/lib/features/chat/**`: chỉ state/controller/reducer/composer liên quan dừng và gửi tiếp; không sửa pipeline markdown, rendering hoặc watchdog ngoài điểm nối cần thiết.
- `bridge/rc_bridge.py`: interrupt/stop, vòng đời runtime và đường gửi sau khi dừng; test bridge tương ứng.
- Test Dart/transport/widget và fake liên quan; tài liệu ngắn về hành vi dừng/tiếp tục nếu cần.
- Không sửa bộ chọn tài khoản, dịch vụ bàn giao 074, chính sách quan hệ/lưu trữ 086 hoặc script điều phối.

## Yêu cầu chi tiết

1. Khảo sát trên bản main đã có 063, xác định blocker thực tế sau abort ở từng CLI: cờ `stopping`, runtime đã chết, trạng thái busy/error cũ, quyền hết hiệu lực, request gửi đang giữ hoặc outbox. Không viết một luồng recovery thứ hai trùng 063. 074 sở hữu menu/account handoff, 086 sở hữu cây phiên; hai task này còn chạy riêng và coordinator sẽ kiểm tra chung khi tích hợp.
2. Sau xác nhận dừng, tin nhắn mới gửi vào đúng logical session, cùng server/account/model/directory và lịch sử. Với Claude chỉ đổi native conversation khi transcript công cụ dở thật sự đòi hỏi đường recovery an toàn của 063; vẫn giữ logical session và ngữ cảnh, không replay tool hoặc tự duyệt yêu cầu đã huỷ.
3. Nếu tin đến lúc interrupt còn đang kết thúc, giữ đúng một tin và chờ đối soát rồi gửi tự động khi đủ điều kiện. Không làm mất draft, không buộc người dùng bấm lại chỉ vì khoảng đua stop/send. Nếu không xác minh được kết quả hoặc interrupt lỗi thì báo rõ, giữ tin để thử lại; không gửi chồng lên lượt còn chạy thật.
4. Xoá đúng trạng thái tạm của lượt đã dừng: busy/stopping/cancelled/recovery cũ và quyền/câu hỏi thuộc lượt đã huỷ. Không xoá hoặc tự trả lời quyền/câu hỏi còn sống; không kill hoặc chiếm phiên terminal/workflow đang được giữ. Giữ bảo vệ con cháu và quyền của main.
5. Abort không tự resume. Chỉ gửi sau tin nhắn mới của người dùng. Không tự đổi account/CLI, không tạo lane bàn giao, không archive nguồn do cancelled bị hiểu thành hoàn tất thành công. Phiên đã lưu trữ được khôi phục khi người dùng chủ động gửi theo hợp đồng main.
6. Dùng message ID bền của outbox. Bấm đôi, gửi lại sau timeout/mất kết nối, SSE lặp và app restart không tạo hai lượt hoặc hai phiên. Khi request cũ chưa kết thúc phải đối soát/chia sẻ cùng delivery, không giải phóng reservation sớm.
7. Mở lại chat hoặc reconnect sau abort vẫn gửi được; không phụ thuộc duy nhất vào một sự kiện SSE đã bỏ lỡ hoặc cờ local. Giữ tương thích server cũ và phản hồi lỗi thật (auth/usage limit) để UI hiện đúng, không gộp mọi lỗi thành “đã abort”.
8. Không gọi model thật, không dùng secret/account thật để thử. Không thay đổi hay khởi động lại server chung trong lúc worker khác đang chạy.

## Kiểm thử và nghiệm thu

- Test cho từng CLI: đang chạy → abort thành công → tin mới → nhận đúng một lần trong đúng phiên; lặp chu kỳ dừng/gửi vẫn hoạt động.
- Test cuộc đua tin đến khi stop còn pending; stop lỗi; runtime dừng nhưng snapshot còn busy; quyền cancelled còn sót; request đang chờ thật phải được giữ.
- Test timeout gửi, retry cùng ID, hai lần chạm, mất SSE/reconnect và restart app; không phát lại công cụ bị huỷ, không tự gửi nếu chưa có tin mới.
- Test hồi quy phiên có con/terminal/workflow còn sống, nguồn usage limit và lựa chọn account 074.
- Ít nhất một widget/transport test qua màn chat thật để chứng minh nút gửi và outbox hoạt động sau Abort, không chỉ gọi service riêng.
- `scripts/verify.sh` xanh và `flutter build ios --simulator --debug` thành công. Chạy verify một lần cuối, chỉ lặp khi lỗi đã được điều tra/sửa; kiểm tra dài ở nền có log/mã thoát và chờ kết quả cuối.
- Báo rõ từng backend đã được kiểm chứng bằng fake/transport hay CLI thật. Không tuyên bố đã thử model thật khi chưa thử.

## Triển khai

063 đã merge PR69, main `86c2feb`; worker090 bắt đầu từ bản này. 074/086 chạy độc lập, không sửa vùng menu/handoff/tài khoản hoặc cây phiên thuộc hai task đó, không đọc worktree khác. Giữ các điểm nối và báo rõ thay đổi client/bridge có thể cần ghép. Coordinator sẽ review và verify cả cây kết hợp trước tích hợp/deploy. Sau đó build ký sẵn và cài lên đúng **Iporn 14 Pro (iPhone15,2)** đang paired; kiểm tra bundle/version đã cài. Không cài lên các iPhone khác.
