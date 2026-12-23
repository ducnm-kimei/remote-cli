#!/usr/bin/env bash
# Usage: scripts/oc-task.sh <task-id>
# Creates a worktree for the task and lets opencode implement it.
set -euo pipefail
# shellcheck source=scripts/lib.sh
source "$(dirname "$0")/lib.sh"

id="${1:?usage: oc-task.sh <task-id>}"
spec="$(task_spec "$id")"
wt="$(wt_dir "$id")"; rd="$(run_dir "$id")"; br="$(branch "$id")"
mkdir -p "$rd"

preflight_git_auth
git -C "$ROOT" fetch -q origin main
for dep in $(task_field "$spec" depends | tr -d '[]",'); do
  [[ -n "$(git -C "$ROOT" log origin/main --oneline --extended-regexp --grep "task ${dep}:|Merge pull request .*[/]task/${dep}[-[:space:]]")" ]] \
    || die "task $id phụ thuộc task $dep chưa merge vào main"
done

if [[ "${OC_SKIP_CLEANUP:-0}" != 1 ]]; then
  "$ROOT/scripts/clean-worktrees.sh" || true
fi
git -C "$ROOT" fetch -q origin main
if [[ ! -d "$wt" ]]; then
  git -C "$ROOT" worktree add -q -b "$br" "$wt" origin/main
  log "tạo worktree ${wt#"$ROOT"/} trên nhánh $br"
fi

cat >"$rd/prompt.md" <<MSG
Bạn là agent thực thi. Đọc AGENTS.md và PLAN.md trong thư mục hiện tại trước, rồi thực hiện task dưới đây.
Làm hết task trong một lượt, không hỏi lại; nếu có điểm chưa rõ, chọn phương án hợp lý nhất và ghi vào báo cáo.
**Thư mục làm việc DUY NHẤT: \`$wt\`.** Mọi đường dẫn file (đọc/sửa/tạo, lệnh bash) phải nằm trong thư mục này — dùng đường dẫn tương đối hoặc tuyệt đối bắt đầu bằng \`$wt/\`. **Tuyệt đối không** đọc/sửa \`$ROOT/app\` hay bất kỳ checkout nào khác: đó là nhánh main, sửa ở đó sẽ bị huỷ.

$(cat "$spec")
MSG

rc=0; run_opencode "$id" "$rd/prompt.md" || rc=$?
[[ $rc -eq 0 ]] || log "opencode thoát với mã $rc"
title="$(task_field "$spec" title)"
verify_and_commit "$id" "task $id: $title" || true
echo "---- báo cáo opencode ----"; cat "$rd/report-$(($(next_run "$id") - 1)).md"
