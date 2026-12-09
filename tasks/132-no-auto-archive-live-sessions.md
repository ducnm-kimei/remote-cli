---
id: "132"
title: Không tự lưu trữ phiên còn tiến trình sống (leader bg bị lưu trữ khi phiên con vẫn chạy)
phase: 1
depends: ["130"]
---
## Vấn đề (đã điều tra trên server thật)
Phiên leader Claude `kind: bg` (pid còn sống, trạng thái `idle`, registry hợp lệ) bị **tự lưu trữ** với lý do `inactive` sau khoảng 6 phút không có hoạt động trong transcript, trong khi hai phiên con do script workflow của nó mở (`claude --bg`, đang `busy`) vẫn chạy. Leader chỉ nghỉ chờ sự kiện nhưng tiến trình vẫn sống.

Nguyên nhân gần: đường tự lưu trữ theo `inactive` (`auto_archive`, `inactivity_age_reason`) chỉ xét tuổi hoạt động, lượt xem, restoreHold; không xét bằng chứng tiến trình sống của chính phiên. Quan hệ cha-con không cứu được vì các phiên con do runner (`setsid nohup … claude --bg`) mở không mang `RC_OPENER`, nên bridge không có cạnh leader→con (bảng quan hệ chỉ có cạnh phiên con→subagent của nó). Bridge nhìn leader là phiên không liên quan và không bị giữ.

## Yêu cầu
1. Tự lưu trữ (mọi đường: `inactive`, `completed`, theo quét) **không được lưu trữ phiên có bằng chứng tiến trình sống của chính nó**, bất kể trạng thái `idle`: (a) Claude: file registry `sessions/<pid>.json` đúng tài khoản có pid sống và khớp `procStart` (mọi `kind`: bg, interactive, …); (b) phiên có `rcc` (terminal/attach) đang sống trỏ đúng phiên đó; (c) các CLI khác: bằng chứng tiến trình sống tương đương mà bridge đã dùng cho `liveOnTerminal`/`process_live`. Không dùng đoán theo thư mục hay tên.
2. Thêm bộ đếm `live_process` vào dòng log `sessions.auto_archive`.
3. **Tự khôi phục** phiên đã bị tự lưu trữ (`archived_by = auto`) mà hiện có bằng chứng tiến trình sống: bỏ cờ lưu trữ, đặt `restoreHold` đủ dài (đúng cơ chế khôi phục đang có), phát `session.updated`. Không bao giờ khôi phục phiên do người dùng lưu trữ tay (`archived_by = manual`), phiên bị "Đóng phiên" (force close) hay phiên lưu trữ do workflow đã xác minh.
4. Nếu bridge biết một phiên là cha của phiên con đang chạy (cạnh quan hệ đã có) thì giữ nguyên hành vi hiện tại (giữ cha). Không thêm suy đoán cha-con mới trong task này.
5. Phiên hết tiến trình sống thì quay về quy tắc tuổi hiện hành (vẫn tự lưu trữ sau thời gian không hoạt động).
6. Không log nội dung phiên.

## Test
Registry giả: bg idle quá hạn có pid sống -> không lưu trữ, `live_process` tăng; pid chết hoặc procStart sai -> vẫn lưu trữ theo tuổi; phiên đã tự lưu trữ + có tiến trình sống -> tự khôi phục một lần; lưu trữ tay -> không khôi phục; force close -> không khôi phục; phiên có rcc sống -> giữ.

## Phạm vi file
bridge/rc_bridge.py, bridge/tests/*
