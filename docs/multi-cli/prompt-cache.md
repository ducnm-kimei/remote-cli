# Cache khi tiếp tục phiên terminal → app (104)

Ngày khảo sát: 2026-12-08. **Chưa đo được bảng ablation bằng model thật**:
Claude trong HOME tạm chưa đăng nhập, và môi trường không có
`ANTHROPIC_API_KEY` / `CLAUDE_CODE_OAUTH_TOKEN`. Đã kiểm tra đủ bốn binary bằng
help/version, kiểm tra auth Claude/Codex trong cấu hình riêng. Số lượt model: **0**.
Không có thay đổi runtime trong `rc_bridge.py`; chưa có bằng chứng để chọn
một cách giảm cache write mà vẫn duyệt quyền đúng qua app.

## Số liệu trước/sau

`N/A` nghĩa là chưa đo, khác với kết quả đo bằng 0. Số 23k/173k do đặc tả
cung cấp, đã làm tròn; chưa có capture usage để xác minh trong worktree này.

| Phiên / cấu hình | Khoảng chuyển | `cache_read_input_tokens` | `cache_creation_input_tokens` | Bằng chứng |
| --- | --- | ---: | ---: | --- |
| Trước: terminal → app hiện tại | 10 giây theo đặc tả | ≈23.000 | ≈173.000 | Báo cáo đầu vào, chưa tái hiện |
| Sau: chạy lại cấu hình hiện tại trong HOME tạm | N/A | N/A | N/A | Auth Claude `loggedIn:false`, exit 1 |
| Sau: ứng viên giảm cache write | N/A | N/A | N/A | Chưa chọn ứng viên khi chưa có số liệu/quyền thật |

Từ số đã làm tròn, khoảng 88,3% phần input có bộ đếm cache được ghi lại.
Chưa biết `input_tokens` chưa cache nên đây không phải tỷ lệ trên toàn bộ input.
Tiêu chí giảm cache write còn mở; bảng này không chứng minh đã sửa hoặc đã
đạt nghiệm thu đo trước/sau.

Capture preflight đã lọc:
[`prompt_cache_preflight.json`](../../bridge/tests/fixtures/prompt_cache_preflight.json).
Chạy lại bằng `python3 bridge/tests/prompt_cache_probe.py` từ worktree root.
Script đặt HOME/config/XDG/temp dưới `bridge/prompt-cache-*`, tự dọn thư mục,
chỉ chạy discovery/version/help/auth status và không gửi prompt. PATH của
login shell cần thiết: PATH ban đầu thiếu Claude và agy. Script chỉ xuất phiên
bản, cờ có trong help và trạng thái auth; không lưu output thô của CLI.

## Các khác biệt đã xác nhận trong mã

`ClaudeProcess.__init__` trong [`rc_bridge.py`](../../bridge/rc_bridge.py)
khởi chạy cùng cwd, account và native session ID, với:

```text
claude -p --input-format stream-json --output-format stream-json
  --include-partial-messages --verbose
  --permission-prompt-tool mcp__rcbridge__approve
  --mcp-config <runtime-config-trong-worktree> --strict-mcp-config
  --resume <native-uuid> [--model <model>]
```

`--strict-mcp-config` giới hạn MCP vào cấu hình bridge. Nếu terminal đã có
MCP riêng thì bộ tool có thể thay đổi. `--mcp-config` bổ sung server `rcbridge`
với tool duyệt quyền, cũng có thể đổi tool definitions. `-p` thay đổi chế độ
terminal sang print; cần đo riêng để biết CLI có đổi system prompt hay không.
`--permission-prompt-tool` chọn đường duyệt quyền; chưa có bằng chứng rằng
riêng cờ này thay đổi prefix khi bộ MCP được giữ nguyên.

Theo [tài liệu prompt caching của Anthropic](https://platform.claude.com/docs/en/build-with-claude/prompt-caching#what-invalidates-the-cache),
cache dựa trên prefix chính xác theo thứ tự `tools → system → messages`.
Thay đổi tool definitions có thể làm mất cache ở các phần sau dù transcript
và UUID không đổi. Đây là cơ chế phù hợp để điều tra, **chưa phải nguyên nhân
đã xác nhận cho số 173k**. Đường dẫn file MCP/socket thay đổi tự nó không
chứng minh tool schema hay prompt đã đổi.

TTL mặc định là 5 phút và được tính từ lúc bắt đầu request ghi/đọc cache.
10 giây sau khi terminal trả lời chưa đủ loại trừ hết hạn nếu lượt trước
đã chạy lâu. Cũng cần giữ nguyên account/workspace API, model thực tế,
thinking/effort, tool schema và lịch sử; cùng alias model hoặc UUID chưa đủ.
Với phiên nhỏ, phải xác nhận vượt ngưỡng cache của model trước khi diễn giải
cặp bộ đếm 0/0.

## Ma trận đo còn phải chạy khi có auth trong phạm vi worktree

Mỗi hàng bắt đầu từ một phiên terminal nhỏ độc lập trong thư mục tạm thuộc
worktree, cùng model/cwd/config giữa seed và resume. Dùng nội dung tổng hợp
đủ vượt ngưỡng cache, chỉ yêu cầu trả lời ngắn và không dùng tool. Giữ bộ tool
mặc định để phép đo còn đại diện cho terminal → app. Hoàn tất seed, chờ 10 giây
rồi resume đúng UUID. Ghi cả thời điểm bắt đầu/kết thúc request seed.

| Mã | `-p` | `--strict-mcp-config` | `--mcp-config` rcbridge | `--permission-prompt-tool` | So sánh chỉ một cờ | Read / creation |
| --- | --- | --- | --- | --- | --- | --- |
| T | Tắt | Tắt | Tắt | Tắt | Baseline terminal → terminal | N/A / N/A |
| P | Bật | Tắt | Tắt | Tắt | T → P: print | N/A / N/A |
| S | Bật | Bật | Tắt | Tắt | P → S: strict, không MCP thêm | N/A / N/A |
| M | Bật | Tắt | Bật | Tắt | P → M: thêm MCP | N/A / N/A |
| SM | Bật | Bật | Bật | Tắt | M → SM: strict với MCP thêm | N/A / N/A |
| B | Bật | Bật | Bật | Bật | SM → B: chọn tool duyệt quyền; cấu hình app | N/A / N/A |

Tất cả các hàng trên **chưa chạy**; preflight không thay thế phép đo này.
Các hàng thiếu tool duyệt quyền chỉ dùng để chẩn đoán với prompt không thực
thi công cụ; không dùng các cấu hình này trong runtime app.

Ngân sách đề xuất cho một lượt khảo sát: tối đa 6 cặp seed/resume, tức 12 lần
gửi prompt dự định; không retry tự động. Chọn model rẻ đã ghim ID; các lượt
print đặt `--max-turns 1 --max-budget-usd 0.03`, timeout 60 giây và dừng khi có
lỗi auth, limit, compaction hoặc phát sinh công cụ. Các lượt terminal cần cùng
deadline; bộ đếm lời gọi nội bộ của CLI có thể khác số prompt. Giới hạn chi phí
print không áp dụng cho TTY. Chỉ chạy sau khi test account đã có sẵn trong cấu
hình thuộc worktree hoặc được cấp qua env; không sao chép credential/lịch sử
từ checkout hay HOME khác.

Các lệnh resume minh hoạ (biến `probe_*` trỏ vào thư mục tạm trong worktree;
MCP config lấy từ bridge thử nghiệm đang dùng đúng schema `rcbridge`):

```bash
claude --resume "$probe_sid" --model "$probe_model"
claude -p --resume "$probe_sid" --model "$probe_model" --output-format json \
  --max-turns 1 --max-budget-usd 0.03 'Chỉ trả lời OK, không dùng công cụ.'
```

Lệnh đầu dùng cho T; lệnh sau là P. Thêm đúng cờ trong bảng để tạo S/M/SM/B;
giá trị của cờ quyền là `mcp__rcbridge__approve`. Dùng cùng prompt tiếp tục ở
T và các lượt print. Không dùng `--system-prompt`, `--tools ''` hay
`--no-session-persistence` vì chúng thay đổi đối tượng đang đo.

Mỗi hàng dùng seed riêng thay vì resume nối tiếp trên cùng transcript: một
lượt B đã ghi cache có thể làm hàng sau trông tốt giả tạo. Cache provider còn
có thể dùng chung prefix giữa các phiên, nên ghi thứ tự chạy và chỉ coi lượt
đầu là thăm dò. Chỉ lặp lại cặp có tín hiệu rõ trong một ngân sách bổ sung
được xác định trước; không mở rộng thành test tải 196k token.

Lấy usage của **lượt resume**, không cộng với seed: print dùng `result.usage`;
terminal đọc assistant usage của lượt cuối trong transcript tổng hợp thuộc
HOME tạm. Không cộng trùng `message_start`, assistant snapshot và result.
Lưu `input_tokens`, `cache_creation_input_tokens`, `cache_read_input_tokens`,
model thực tế, số request, thời gian và trạng thái lỗi; trường thiếu phải để
`null`, không suy ra 0. Chỉ giữ số liệu/metadata đã lọc rồi xoá thư mục tạm.

## Kiểm tra các CLI khác

| CLI đã chạy thật | Quan sát trong cấu hình tạm | Đường tiếp tục trong dự án | Cache trước/sau |
| --- | --- | --- | --- |
| Claude 2.1.339 | Help có đủ bốn cờ; auth exit 1, `loggedIn:false` | Print + UUID + MCP quyền như trên | N/A / N/A |
| Antigravity 1.5.25 | Help có `acp`, `--conversation`, `--settings`; không thử đăng nhập/model | ACP `session/load` với `mcpServers:[]`, `toolPermission:request-review`; fallback `--conversation` | N/A / N/A |
| Codex 0.161.0 | `exec resume --help` có `SESSION_ID`; login status exit 1 | Trong nhánh này mới hỗ trợ thiết lập, capability phiên tắt; thiết kế chọn app-server `thread/resume` | N/A / N/A |
| OpenCode 1.19.6 | `run --help` có `--session`, `--continue`, `--model` | App gửi vào session của server native; không dùng bộ cờ Claude/MCP duyệt quyền | N/A / N/A |

Help của agy/OpenCode ghi stderr; probe đọc cả stdout/stderr để tránh báo cờ
thiếu sai. Các kết quả help chỉ xác nhận giao diện, chưa xác nhận cache hay
auth của agy/OpenCode. Khi đo tiếp, OpenCode lấy `tokens.cache.read/write`
từ lượt native; Codex dùng cached-input usage được protocol trả về và để
cache creation `null` nếu không có; ACP chỉ ghi counter nếu backend thật trả
về. Không dùng giá trị ước lượng để so bằng bộ đếm cache của Anthropic.

## Quyết định và kiểm tra

Chưa áp dụng cách bỏ `--strict-mcp-config`: nạp lại MCP từ terminal có thể
đổi phạm vi công cụ và chưa chắc giảm cache write. Cũng chưa bỏ MCP/permission
tool: cần chứng minh đường duyệt quyền thay thế trước khi thay runtime.
Một ứng viên chỉ đạt khi cache read tăng/cache creation giảm trên cùng cặp
điều kiện, đồng thời approve-once/reject/timeout/interrupt vẫn đúng và không
thêm quyền tự động. Transcript được resume thành công chưa chứng minh cache hit.

`test_prompt_cache_probe.py` kiểm tra lọc output tài khoản, cấu hình tạm,
help trên stderr, timeout và danh sách lệnh preflight không gửi prompt.
Chỉ chạy test liên quan; `scripts/verify.sh` do script điều phối chạy theo
yêu cầu task. Chưa có kết quả verify toàn bộ hoặc bằng chứng cache live.
