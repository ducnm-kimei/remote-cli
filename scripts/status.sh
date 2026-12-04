#!/usr/bin/env bash
# Usage: scripts/status.sh — overview of tasks, worktrees and open PRs.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

printf '%-5s %-8s %-6s %s\n' ID STATE VERIFY TITLE
for spec in "$ROOT"/tasks/*.md; do
  [[ -e "$spec" ]] || continue
  id="$(task_field "$spec" id)"; rd="$(run_dir "$id")"
  state="todo"
  [[ -d "$(wt_dir "$id")" ]] && state="active"
  [[ -f "$rd/state" ]] && state="$(cat "$rd/state")"
  printf '%-5s %-8s %-6s %s\n' "$id" "$state" "$(cat "$rd/verify.status" 2>/dev/null || echo -)" "$(task_field "$spec" title)"
done
echo; gh pr list --state open 2>/dev/null || true
