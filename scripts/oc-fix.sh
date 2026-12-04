#!/usr/bin/env bash
# Usage: scripts/oc-fix.sh <task-id> <review-file>
# Sends review feedback to the same opencode session and re-verifies.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

id="${1:?usage: oc-fix.sh <task-id> <review-file>}"; review="${2:?thiếu file review}"
rd="$(run_dir "$id")"
[[ -d "$(wt_dir "$id")" ]] || die "chưa có worktree cho task $id — chạy oc-task.sh trước"
rounds="$(find "$rd" -maxdepth 1 -name 'fix-[0-9]*.md' | wc -l | tr -d ' ')"
(( rounds < MAX_FIX_ROUNDS )) || die "đã sửa $rounds vòng (tối đa $MAX_FIX_ROUNDS) — cần người dùng quyết định"
cp "$review" "$rd/fix-$((rounds + 1)).md"

{
  echo "Review của task $id yêu cầu sửa các điểm sau. Sửa hết, chạy lại scripts/verify.sh, rồi báo cáo theo mẫu trong AGENTS.md."
  echo
  cat "$review"
  echo
  echo "Kết quả verify gần nhất ($(cat "$rd/verify.status" 2>/dev/null || echo '?')):"
  tail -40 "$rd/verify.log" 2>/dev/null || true
} >"$rd/fix-prompt.md"

session="$(cat "$rd/session" 2>/dev/null || true)"
[[ -n "$session" ]] || log "không tìm thấy session cũ, mở session mới"
rc=0; run_opencode "$id" "$rd/fix-prompt.md" "$session" || rc=$?
[[ $rc -eq 0 ]] || log "opencode thoát với mã $rc"
verify_and_commit "$id" "task $id: review fix $((rounds + 1))" || true
echo "---- báo cáo opencode ----"; cat "$rd/report-$(($(next_run "$id") - 1)).md"
