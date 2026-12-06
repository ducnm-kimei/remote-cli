# Kiểm chứng task 056 — 2026-12-06

- `scripts/verify.sh`: **xanh** sau khi sửa hồi quy tương thích bridge cũ.
  Flutter analyze sạch; Dart **992 test qua, 2 skip**; Python **144 test, 3 skip**.
- `flutter build ios --simulator --debug`: **thành công**, Xcode **46,8 giây**,
  tạo `app/build/ios/iphonesimulator/Runner.app`. Nhãn cha con được tách thành
  dòng riêng sau verify; widget test riêng của nhãn/bộ đếm chạy lại và xanh.
- Ngân sách 10.000 transcript/4 config, HTTP Basic loopback, 800 metadata ở
  trang đầu: **cold 0,380 s / snapshot 0,011 s / restart SQLite 0,378 s**.
  Không có lần mở lại JSONL khi dùng cache SQLite sau restart.
- `test_headless.py`: **17 test qua**. Wrapper file tên `claude`, chạy bằng
  interpreter thật, ngủ rồi tự thoát, có `-p --session-id <uuid>` và prompt giả
  chứa marker riêng tư. Trong phạm vi HOME giả: **1 running/headless/workflow**
  lúc sống; **1 finished** sau khi thoát và hết khoảng giữ trạng thái. Marker
  không có trong response, snapshot tiến trình đã lọc hoặc log. Không gửi tín
  hiệu đến wrapper này. Đây là kiểm chứng tiến trình thật với CLI giả, chưa phải
  lượt model haiku.
- Ma trận runtime app busy/idle, workflow resume app, confirmActive, mồ côi sau
  restart, khoảng chuyển tiến trình, ancestor gần nhất, cwd/lstart mơ hồ, lỗi
  ps/lsof, sổ interactive và giới hạn refresh đều được kiểm tra bằng dữ liệu giả.
  GET thường bị guard cấm `ps`, agy và `scandir`; refresh đồng thời chỉ quét một
  lượt, giữ khoảng tối thiểu 3 giây; tick nền 300 giây; có header thời điểm quét.
- Smoke haiku duy nhất sau verify:
  `python3 bridge/tests/headless_smoke.py` → `{"status":"not_installed"}`.
  `shutil.which("claude")` không tìm thấy binary trong PATH của môi trường thực
  thi, nên **chưa mở phiên haiku** và chưa có phân bố phiên Claude thật trên Mac.
  Không tìm kiếm checkout/HOME khác, cài CLI, sao chép credential hoặc mở đăng
  nhập mới. Script đã chuẩn bị HOME/config riêng dưới worktree, ngân sách
  0,05 USD, `sleep 20` và timeout cứng 60 giây khi có binary.
- Không truy cập dữ liệu Cowork-local, local JSON, thông tin tài khoản, token,
  peerToken hoặc env tiến trình. `ps` cần đọc command tạm để lọc cờ và UUID;
  phần argv/prompt còn lại không được lưu vào snapshot/DB, log hoặc response.
  Không diễn giải việc này thành khẳng định “không bao giờ đọc command”.
- Cowork-local chưa bật do không kiểm chứng được cấu trúc thật trong giới hạn
  chỉ truy cập worktree. OpenCode `--continue` không có ID chắc chắn dùng server
  native; transcript không ghép chắc chắn qua cwd/lstart bị bỏ qua.
