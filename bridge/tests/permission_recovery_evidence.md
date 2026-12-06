# Task 040 — bằng chứng tái hiện bằng fake

Các phép thử dùng HTTP localhost, subprocess Claude giả và MCP stdio/socket thật,
trong thư mục tạm của worktree. Không gọi Claude API hay sửa JSONL của người dùng.

| Tình huống | Bằng chứng | Kết luận |
|---|---|---|
| SSE ngắt trước khi Claude xin quyền, runtime đang busy | `test_sse_gap_loses_event_but_pending_survives_and_restart_denies`: subscriber không nhận sự kiện; `/permissions` vẫn có đúng 1 mục; prompt mới trả 409 trong khi chờ | Mất SSE có thể làm mất thẻ nếu app chỉ dựa vào sự kiện hoặc snapshot cũ. Nó không tự làm hỏng lịch sử. |
| Bridge restart lúc chờ quyền | Cùng test: Claude nhận `deny`; bridge mới có `permissions=[]`, session idle, reply vào ID cũ trả 404, prompt mới chạy được | Thẻ và trạng thái busy ở app phải được đối chiếu lại. Giữ state cũ gây triệu chứng duyệt không có tác dụng. |
| JSONL có `tool_use` thiếu `tool_result` | `test_orphan_preflight_keeps_history_and_recovers_without_editing_jsonl`: lịch sử vẫn đọc được; preflight trả `claude_resume_incomplete`; tiếp tục dùng native session mới; byte của file gốc không đổi, kể cả sau restart | Đây là nguyên nhân độc lập khiến resume thất bại, không phải session mất lịch sử. |
| CLI tự phát hiện lỗi resume | `test_orphan_cli_400_is_caught_and_failed_prompt_can_retry_after_recovery`: bỏ qua preflight để fake phát lỗi 400 yêu cầu tool_result; bridge nhận diện lỗi, cho phục hồi và gửi lại cùng ID tin nhắn | Bắt cả lỗi xuất hiện sau khi khởi động CLI. Fake mô phỏng ràng buộc API; chưa xác nhận trên CLI/provider thật trong task này. |
| Thẻ không có anchor / anchor đã ra ngoài viewport | `permission_recovery_test.dart`: poll khi busy khôi phục thẻ ở cuối timeline; bấm chỉ báo cuộn tới thẻ ở đầu lịch sử dài | Giả thuyết thiếu anchor không đúng với timeline hiện tại: fallback đã có sẵn và được giữ. |
| Mất SSE khi busy, sau đó server idle và hết quyền | `bridge_chat_test.dart`, `permission_recovery_test.dart`: connected=false, không còn thinking, thẻ bị khoá; reconnect tự đọc quyền/trạng thái/lịch sử, bỏ thẻ cũ và về idle | Phù hợp bằng chứng người dùng cung cấp: server không chạy, app vẫn giữ busy/quyền cũ. |
| Một quyền sai cấu trúc / lỗi GET permissions | `rc_bridge_client_test.dart`: bỏ riêng mục input sai, giữ mục hợp lệ, thiếu optional không ném; `bridge_chat_test.dart` và widget test vẫn hiện lịch sử khi đọc quyền lỗi | Parser cũ có thể làm hỏng phần đọc quyền; các endpoint lịch sử vốn độc lập và tiếp tục được giữ độc lập. |
| Reply 404 / timeout / thiếu SSE acknowledgement | Test controller/widget: thông báo hết hạn hoặc mất kết nối; spinner được dọn; refresh bỏ thẻ cũ. HTTP thành công nhưng thiếu SSE vẫn đồng bộ lại sau 2 giây | Không để nút quay vô hạn hoặc lỗi im lặng. |
| Auto access bật khi có quyền và SSE bị ngắt (040 × 019) | Hai test HTTP/SSE trong `bridge_chat_test.dart`: chặn kết nối SSE và snapshot quyền bằng gate; không POST khi offline hoặc khi snapshot chưa về; chỉ ID còn pending được trả lời `once` đúng một lần; 404 bị gỡ và replay sau reconnect không POST lại | Tự duyệt chờ đối chiếu quyền mới, giữ chống trùng và chỉ ghi “Đã tự duyệt” khi POST thành công. |

Phân loại giả thuyết: A đúng ở phần mất sự kiện/cache quyền và trạng thái cũ;
lọc session đã có namespace đúng, fallback anchor đã tồn tại. B đúng khi còn
runtime đang chờ (409 là trạng thái hợp lệ), và với transcript mồ côi gây lỗi
resume theo fake; restart sạch phải giải phóng quyền và trạng thái. C là lỗi parse
có thể tái hiện của parser cũ, nhưng không phải bằng chứng cho nguyên nhân sự cố
mạng thực tế và không nên kéo theo lỗi tải lịch sử.

Phương án phục hồi: người dùng bấm “Tiếp tục phiên (bỏ lượt chờ quyền)”; giữ ID
chat và lịch sử, tạo native Claude conversation mới, chuyển tối đa 100 tin và
48.000 ký tự văn bản làm ngữ cảnh tham khảo. Không phát lại tool call/input,
không sửa hay sao lưu đè JSONL gốc. Đây không phải resume nguyên vẹn ngữ cảnh công cụ.
