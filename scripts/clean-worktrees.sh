#!/usr/bin/env bash
# Usage: scripts/clean-worktrees.sh [--dry-run]
# Removes worktrees in .worktrees/ whose work is already on origin/main, orphan
# directories (not a worktree any more), and old build-* worktrees (keeps only the
# newest). Worktrees with uncommitted changes or unmerged commits are never touched.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

dry=0; [[ "${1:-}" == --dry-run ]] && dry=1
wtroot="$ROOT/.worktrees"; [[ -d "$wtroot" ]] || exit 0
git -C "$ROOT" fetch -q origin main 2>/dev/null || true
git -C "$ROOT" worktree prune

registered="$(git -C "$ROOT" worktree list --porcelain | awk '/^worktree /{sub(/^worktree /,""); print}')"
freed=0

drop() { # <dir> <reason>
  local d="$1" why="$2"
  log "dọn ${d#"$ROOT"/}: $why"
  freed=$((freed + 1))
  ((dry)) && return 0
  if grep -qxF "$d" <<<"$registered"; then
    git -C "$ROOT" worktree remove --force "$d"
  else
    rm -rf "$d"
  fi
  local b; b="${3:-}"
  [[ -n "$b" ]] && git -C "$ROOT" branch -D "$b" >/dev/null 2>&1 || true
}

# A fresh task branch equals origin/main, so "is ancestor of main" proves nothing:
# only the merged state or the squash commit counts.
merged_on_main() { # <id>
  local id="$1"
  [[ "$(cat "$ROOT/.runs/$id/state" 2>/dev/null || true)" == merged ]] && return 0
  [[ -n "$(git -C "$ROOT" log origin/main --oneline --fixed-strings --grep "task $id:" -1)" ]] && return 0
  return 1
}

newest_build=""
for d in "$wtroot"/build-*; do
  [[ -d "$d" ]] || continue
  if [[ -z "$newest_build" || "$d" -nt "$newest_build" ]]; then newest_build="$d"; fi
done

for d in "$wtroot"/*/; do
  d="${d%/}"; name="$(basename "$d")"
  if ! grep -qxF "$d" <<<"$registered"; then drop "$d" "thư mục mồ côi (không còn là worktree)"; continue; fi
  if [[ -n "$(git -C "$d" status --porcelain 2>/dev/null)" ]]; then
    log "giữ $name: còn thay đổi chưa commit"; continue
  fi
  b="$(git -C "$d" branch --show-current)"
  if [[ -n "$(find "$ROOT/.runs/$name" -mmin -180 -print -quit 2>/dev/null)" ]]; then
    log "giữ $name: vừa có hoạt động (<3 giờ)"; continue
  fi
  if [[ "$name" == build-* ]]; then
    [[ "$d" == "$newest_build" ]] && { log "giữ $name: bản build mới nhất"; continue; }
    drop "$d" "bản build cũ" "$b"; continue
  fi
  if merged_on_main "$name"; then drop "$d" "đã merge vào main" "$b"; else log "giữ $name: chưa merge"; fi
done
((dry)) && sfx=" (dry-run)" || sfx=""
log "đã dọn $freed thư mục$sfx"
