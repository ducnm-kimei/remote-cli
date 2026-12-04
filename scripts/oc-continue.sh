#!/usr/bin/env bash
# Continue an interrupted task in a fresh opencode session, seeded with a
# hand-off summary, the worktree's git state and the original task prompt.
# Usage: scripts/oc-continue.sh <id> [handoff.md]
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

id="${1:?usage: oc-continue.sh <id> [handoff.md]}"
rd="$(run_dir "$id")"; wt="$(wt_dir "$id")"
[[ -d "$wt" ]] || die "không có worktree cho task $id"
[[ -f "$rd/prompt.md" ]] || die "không có $rd/prompt.md"
handoff="${2:-}"
msg="$rd/continue-manual-$(date +%H%M%S).md"
{
  echo "Bạn đang tiếp tục một task đã làm dở (phiên trước bị ngắt)."
  if [[ -n "$handoff" && -s "$handoff" ]]; then
    echo; echo "### Bản bàn giao từ phiên trước"; cat "$handoff"
  fi
  echo
  echo "Đọc AGENTS.md. Code hiện có trong worktree này là kết quả các phiên trước — xem bằng git status / git diff, KHÔNG làm lại từ đầu."
  echo
  echo "### Trạng thái hiện tại"
  echo '```'; git -C "$wt" log --oneline origin/main..HEAD; git -C "$wt" status --short | head -60; echo '```'
  echo
  echo "### Đặc tả gốc của task"
  cat "$rd/prompt.md"
} >"$msg"
rm -f "$rd/session"
rc=0; OC_ORIG_MSG="$rd/prompt.md" run_opencode "$id" "$msg" || rc=$?
verify_and_commit "$id" "task $id: continue" || true
echo "---- báo cáo opencode ----"
latest="$(find "$rd" -maxdepth 1 -name 'report-*.md' -print0 | xargs -0 ls -t | head -n1)"
cat "$latest"
exit "$rc"
