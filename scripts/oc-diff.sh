#!/usr/bin/env bash
# Usage: scripts/oc-diff.sh <task-id>   — material for reviewing a task.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

id="${1:?usage: oc-diff.sh <task-id>}"
wt="$(wt_dir "$id")"; rd="$(run_dir "$id")"
[[ -d "$wt" ]] || die "chưa có worktree cho task $id"
echo "# Task $id — $(task_field "$(task_spec "$id")" title)"
echo "verify: $(cat "$rd/verify.status" 2>/dev/null || echo '?')"
echo; echo "## Commit"; git -C "$wt" log --oneline origin/main..HEAD
echo; echo "## Thống kê"; git -C "$wt" diff --stat origin/main...HEAD
echo; echo "## Báo cáo opencode gần nhất"
last="$(find "$rd" -maxdepth 1 -name 'report-*.md' | sort -V | tail -1)"; [[ -n "$last" ]] && cat "$last"
echo; echo "## Verify (40 dòng cuối)"; tail -40 "$rd/verify.log" 2>/dev/null || true
echo; echo "## Diff"; git -C "$wt" diff origin/main...HEAD -- . ':(exclude)**/*.lock' ':(exclude)**/pubspec.lock'
