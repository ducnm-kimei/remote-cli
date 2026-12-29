---
id: "106"
title: Tự lưu trữ session tự sinh (worker, one-shot) khi chạy xong thành công
phase: 6
depends: ["105"]
---

## Mục tiêu

Sau 105, chỉ bật lại tự lưu trữ cho session tự sinh để làm một việc (worker workflow, `claude -p` một lần, `opencode run`, job headless) khi có bằng chứng hoàn tất thành công theo 069. Session người dùng tự chat (kể cả `claude -p` do bridge chạy cho app) không bao giờ tự lưu trữ. Lỗi, dừng, còn todo dở hoặc không phân loại chắc được thì giữ.

## Tiêu chí nghiệm thu

Test cho từng loại; `scripts/verify.sh` xanh.
