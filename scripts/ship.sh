#!/usr/bin/env bash
# Usage: scripts/ship.sh <task-id> [review-summary-file]
# Rebase + verify, push the task branch, open a PR, squash-merge, clean up.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

id="${1:?usage: ship.sh <task-id> [review-summary]}"; summary="${2:-}"
spec="$(task_spec "$id")"; wt="$(wt_dir "$id")"; rd="$(run_dir "$id")"; br="$(branch "$id")"
title="task $id: $(task_field "$spec" title)"

[[ "$(cat "$rd/verify.status" 2>/dev/null)" == ok ]] || die "verify chưa xanh — không ship"
[[ -n "$(git -C "$wt" log --oneline origin/main..HEAD)" ]] || die "nhánh $br không có commit mới"

# Keep the branch up to date with main before shipping.
preflight_git_auth "$wt"
git -C "$wt" fetch -q origin main
if ! git -C "$wt" rebase -q origin/main; then
  git -C "$wt" rebase --abort; die "rebase lên main bị xung đột — cần sửa"
fi
"$ROOT/scripts/verify.sh" "$wt" >"$rd/verify.log" 2>&1 || die "verify đỏ sau khi rebase"

git -C "$wt" push -q -f -u origin "$br"
{
  echo "## Đặc tả"; awk 'NR==1&&/^---$/{fm=1;next} fm&&/^---$/{fm=0;next} !fm' "$spec"
  echo; echo "## Review (Claude)"; if [[ -n "$summary" ]]; then cat "$summary"; else echo "Đạt."; fi
  echo; echo "## Báo cáo opencode"
  cat "$(find "$rd" -maxdepth 1 -name 'report-*.md' | sort -V | tail -1)"
  echo; echo "🤖 Generated with [Claude Code](https://claude.com/claude-code) + opencode"
} >"$rd/pr-body.md"

preflight_git_auth "$wt"
if ! gh pr view "$br" --json number >/dev/null 2>&1; then
  gh pr create --base main --head "$br" --title "$title" --body-file "$rd/pr-body.md" >/dev/null
fi
pr="$(gh pr view "$br" --json url -q .url)"; log "PR: $pr"

# No CI by design: local verify (before and after rebase) is the merge gate.
gh pr merge "$br" --squash --subject "$title" --delete-branch=false >/dev/null
log "đã merge $pr"
# Hide this task's opencode sessions from session lists (archive; temp ones deleted).
python3 "$ROOT/scripts/oc-archive.py" "$wt" || true
git -C "$ROOT" worktree remove --force "$wt" || rm -rf "$wt"
git -C "$ROOT" branch -D "$br" >/dev/null 2>&1 || true
git -C "$ROOT" push -q origin --delete "$br" 2>/dev/null || true
git -C "$ROOT" pull -q --ff-only origin main
echo merged >"$rd/state"
"$ROOT/scripts/clean-worktrees.sh" || true  # also sweeps other merged worktrees
log "task $id xong, main đã cập nhật"
