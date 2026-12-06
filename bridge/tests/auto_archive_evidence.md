# Bằng chứng kiểm thử task 057 — 2026-12-06

Mọi file nguồn, fixture, SQLite, log và dữ liệu tạm dùng cho task nằm trong
worktree `057`. Không truy cập checkout chính hoặc dữ liệu CLI của người dùng
ngoài worktree.

## Kiểm thử hành vi

- `test_auto_archive.py`: **16 test xanh**, dùng đồng hồ giả, không sleep để chờ
  thời gian lưu trữ. Bao phủ ngưỡng 5 phút, cấu hình 0/dry-run, metadata Claude/
  agy và MODIFIED, thời gian agy chưa biết, tiến trình headless/registry/runtime
  còn sống, lượt busy/held/waiting, heartbeat/GET, khôi phục và hoạt động mới,
  migration/restart, lỗi từng phiên và quyền sở hữu tiến trình khi reaper đóng.
- Test scanner chặn mọi lần mở `.jsonl`, đối chiếu bytes/mtime trước/sau, và
  kiểm tra log không chứa tiêu đề fixture. Log bộ quét chỉ có số lượng/chế độ.
- Hai file Dart mới có **6 test xanh**: nhãn tự/thủ công/bridge cũ, Khôi phục
  ngay trên dòng, ghim qua snapshot/SSE, cấu hình đọc-chỉ, heartbeat mỗi 2 phút,
  foreground/navigation/dispose/đổi phiên, bridge cũ hoặc cấu hình 0.
- Test hồi quy `test_native_list_pagination_history_and_takeover` xanh: cột
  MODIFIED tham gia xét hoạt động mà không làm thay thứ tự danh sách ACP.

## Ngân sách 10.000 transcript

Lượt verify cuối trên Mac này: quét metadata đầu **0,315 giây**, lượt
tiếp **0,346 giây**, mỗi lượt đổi đúng **200** cờ. Chặn đọc nội dung transcript
trong cả hai lượt. Giới hạn 037 là <5 giây lần đầu và <1 giây lần tiếp; các phép
đo này dùng filesystem/cache máy dev và dữ liệu tổng hợp, không đại diện cold disk
hoặc dữ liệu thực của người dùng.

## Verify và smoke trong worktree

- `scripts/verify.sh`: **VERIFY: OK**. Định dạng/analyze/shell xanh; **998 test
  Flutter qua, 2 skip**; **160 test Python, 3 skip** (206,321 giây). Verify được
  chạy lại sau khi sửa lỗi thứ tự danh sách agy; không có lỗi trong lượt cuối.
- `flutter build ios --simulator --debug`: **thành công**, Xcode build **40,0
  giây**; kết quả `app/build/ios/iphonesimulator/Runner.app` trong worktree này.
- `python3 bridge/tests/auto_archive_smoke.py`: **passed**, chạy sau verify.
  Cấu hình 5 phút, **3 phiên tổng hợp** trước quét; dry-run thấy **2 ứng viên**
  và không lưu trữ phiên nào; bật áp dụng còn **1 phiên chính + 2 phiên đã lưu**.
  PID OS thật của chính tiến trình smoke được ghi vào registry metadata và vẫn
  được bảo vệ dù transcript cũ. Đây là PID thử nghiệm Python, **không phải PID
  phiên Claude người dùng đang chạy**. Bytes/hash/mtime của cả ba transcript
  giữ nguyên, không log tiêu đề hoặc nội dung.

## Giới hạn nghiệm thu dữ liệu thật

Không chạy/bật auto archive trên thư mục CLI thật của người dùng, vì chúng nằm
ngoài worktree duy nhất được phép đọc/ghi. Vì vậy chưa có số phiên thật trước/
sau hoặc xác nhận PID của phiên Claude hiện tại. Điều phối cần thực hiện bước
đó với phạm vi truy cập dữ liệu thật được cấp riêng; không coi smoke tổng hợp
là bằng chứng cho bước này. Ghi chú WORKFLOW.md cũng thuộc điều phối, như phạm
vi task quy định.
