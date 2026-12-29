# (Repo spamkt, không chạy bằng workflow của remote-cli) Runner không nhận `COOK_RESULT: stopped (…)`

## Lỗi (đã kiểm trên HP 11/12/2026)
- `scripts/cook2-runner.sh`, hàm `cook_result`, chỉ nhận dòng không có gì phía sau, hoặc ghi chú sau dấu gạch ngang.
- Leader S15 in `COOK_RESULT: stopped (luồng đang chạy: S15-13, S15-01)`. Chạy thử regex: không ra kết quả.
- Hậu quả: runner ghi "phiên kết thúc không rõ lý do" và mở phiên leader mới (07:50; lần lúc 08:45 nhiều khả năng cùng nguyên nhân).

## Cần sửa
1. `cook_result` nhận thêm ghi chú trong ngoặc đơn sau `done|stopped`, cùng điều kiện như ghi chú sau gạch ngang: marker mở đầu dòng, không có backtick.
2. Thêm test: `COOK_RESULT: stopped (luồng đang chạy: S15-13, S15-02)` → `stopped`; dòng giải thích luật có backtick hoặc gạch đầu dòng → không nhận.

## Lưu ý
File thuộc phần cổng mà phiên cook không được tự sửa: cần PR riêng do chủ repo duyệt. Runner đang chạy chỉ dùng code mới sau khi khởi động lại.
