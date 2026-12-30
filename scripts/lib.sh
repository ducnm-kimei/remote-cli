#!/usr/bin/env bash
# Shared helpers for the orchestration scripts. Source, don't execute.
set -euo pipefail
export GIT_TERMINAL_PROMPT=0

ROOT="$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel)"
# When called from inside a worktree, ROOT must still be the main checkout.
ROOT="$(dirname "$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)")"
export ROOT
# Empty: scripts/oc-model.py picks DeepSeek or GLM per task. Set to force a model.
OC_MODEL="${OC_MODEL:-}"
# Run agents on the shared opencode server (the one the app connects to) so their
# sessions show up live in the app with notifications. Set OC_ATTACH= to disable.
OC_ATTACH="${OC_ATTACH-http://127.0.0.1:4096}"
OC_TIMEOUT="${OC_TIMEOUT:-3600}"
MAX_FIX_ROUNDS="${MAX_FIX_ROUNDS:-3}"

log() { printf '\033[1;34m[%s]\033[0m %s\n' "$(date +%H:%M:%S)" "$*" >&2; }
die() { printf '\033[1;31m[lỗi]\033[0m %s\n' "$*" >&2; exit 1; }

preflight_git_auth() {
  GIT_TERMINAL_PROMPT=0 git -C "${1:-$ROOT}" ls-remote --exit-code origin HEAD >/dev/null 2>&1 \
    || die "Không xác thực được với GitHub (thường do chạy ngoài phiên Aqua của macOS hoặc token hết hạn). Chạy \`gh auth status\`; nếu từ app thì khởi động lại bridge."
}

# task_spec <id> -> path of tasks/<id>-*.md
task_spec() {
  local f
  f="$(find "$ROOT/tasks" -maxdepth 1 -name "$1-*.md" | head -1)"
  [[ -n "$f" ]] || die "không tìm thấy tasks/$1-*.md"
  printf '%s\n' "$f"
}

# task_field <spec> <key> -> value from YAML front matter
task_field() {
  awk -v k="$2" 'NR==1&&/^---$/{fm=1;next} fm&&/^---$/{exit} fm{
    split($0,a,":"); if(a[1]==k){sub(/^[^:]*:[ \t]*/,""); gsub(/^"|"$/,""); print; exit}}' "$1"
}

wt_dir()  { printf '%s/.worktrees/%s\n' "$ROOT" "$1"; }
run_dir() { printf '%s/.runs/%s\n' "$ROOT" "$1"; }
branch()  { printf 'task/%s\n' "$1"; }

# next_run <id> -> next run number (1, 2, ...)
next_run() {
  local d n; d="$(run_dir "$1")"; mkdir -p "$d"
  n="$(find "$d" -maxdepth 1 -name 'run-*.jsonl' | wc -l | tr -d ' ')"
  echo $((n + 1))
}

# with_timeout <seconds> <cmd...> : macOS has no coreutils `timeout`.
with_timeout() {
  local secs="$1"; shift
  "$@" & local pid=$!
  ( sleep "$secs" && kill -TERM "$pid" 2>/dev/null && echo "timeout sau ${secs}s" >&2 ) & local watchdog=$!
  local rc=0; wait "$pid" || rc=$?
  kill "$watchdog" 2>/dev/null || true; wait "$watchdog" 2>/dev/null || true
  return "$rc"
}

# run_opencode <id> <message-file> [session-id]
# Runs opencode in the task worktree, logs JSON events, stores the session id
# and the final report. Returns opencode's exit code.
run_opencode() {
  local id="$1" msg="$2" session="${3:-}" wt rd n out title
  wt="$(wt_dir "$id")"; rd="$(run_dir "$id")"; n="$(next_run "$id")"
  out="$rd/run-$n.jsonl"
  title="task $id: $(task_field "$(task_spec "$id")" title)"
  # Local, so continuations and retries (recursive calls) keep the same model.
  local OC_MODEL="${OC_MODEL:-}"
  if [[ -z "$OC_MODEL" ]]; then
    local rounds picked
    rounds="$(find "$rd" -maxdepth 1 -name 'fix-[0-9]*.md' | wc -l | tr -d ' ')"
    picked="$(python3 "$ROOT/scripts/oc-model.py" "$(task_spec "$id")" "$rounds")" || die "không chọn được model"
    OC_MODEL="${picked%%$'\t'*}"
    log "model $OC_MODEL (${picked#*$'\t'})"
  fi
  local args=(run --format json --model "$OC_MODEL" --agent build)
  # opencode 2.x dropped `run --attach/--dir`: it uses its own background service
  # and the current directory, so only pass them to a CLI that still lists them.
  if [[ -n "${OC_ATTACH:-}" ]] && opencode run --help 2>&1 | grep -q -- '--attach'; then
    if curl -fsS -m 3 "$OC_ATTACH/global/health" >/dev/null 2>&1; then
      args+=(--attach "$OC_ATTACH" --dir "$wt")
    else
      log "server opencode chung ($OC_ATTACH) không phản hồi — chạy server riêng (app sẽ không thấy realtime)"
    fi
  fi
  if [[ -n "$session" ]]; then args+=(--session "$session"); else args+=(--title "$title"); fi
  log "opencode run #$n cho task $id (log: ${out#"$ROOT"/})"
  local rc=0 attempt
  for attempt in 1 2 3; do
    rc=0
    (cd "$wt" && RC_JOB_PID="$$" with_timeout "$OC_TIMEOUT" python3 "$ROOT/bridge/rc_bridge.py" --track-cli opencode -- "${args[@]}" "$(cat "$msg")") >"$out" 2>"$rd/run-$n.stderr" || rc=$?
    # opencode sometimes reports "Session not found" right after a previous run; retry briefly.
    if [[ $rc -ne 0 && ! -s "$out" ]] && grep -q 'Session not found' "$rd/run-$n.stderr"; then
      log "opencode báo Session not found (lần $attempt), thử lại sau 5s"; sleep 5; continue
    fi
    break
  done
  grep -m1 -o '"sessionID":"[^"]*"' "$out" | cut -d'"' -f4 | head -n1 >"$rd/session.tmp" || true
  if [[ -s "$rd/session.tmp" ]]; then mv "$rd/session.tmp" "$rd/session"; else rm -f "$rd/session.tmp"; fi
  # Attached runs keep going on the shared server after the client is killed: abort them.
  if [[ " ${args[*]} " == *" --attach "* ]] && grep -q "^timeout sau" "$rd/run-$n.stderr" 2>/dev/null && [[ -s "$rd/session" ]]; then
    curl -fsS -m 10 -X POST "$OC_ATTACH/session/$(cat "$rd/session")/abort" >/dev/null 2>&1 \
      && log "đã dừng session trên server chung sau timeout" || true
  fi
  # The provider caps one conversation at 100 model turns: continue in a fresh session.
  # Only an error event counts: the phrase may also appear in code the agent read.
  local cap_hit=0
  python3 - "$out" <<'PY' && cap_hit=1
import json, sys
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    try:
        e = json.loads(line)
    except ValueError:
        continue
    if e.get("type") == "error" and "model turns" in json.dumps(e):
        sys.exit(0)
sys.exit(1)
PY
  if [[ $cap_hit -eq 1 && "${OC_CONTINUATION:-0}" -lt 3 ]]; then
    log "session chạm giới hạn 100 lượt của provider — tóm tắt rồi mở session mới để làm tiếp"
    local old_session; old_session="$(grep -m1 -o '"sessionID":"[^"]*"' "$out" | cut -d'"' -f4 | head -n1)"
    local handoff="$rd/handoff-$n.md"
    if [[ -n "$old_session" ]] && python3 "$ROOT/scripts/oc-handoff.py" "$old_session" "$wt" "$handoff" "$OC_MODEL"; then
      log "đã tóm tắt session $old_session (${handoff#"$ROOT"/})"
    else
      log "không tóm tắt được, chỉ dùng trạng thái git"; : >"$handoff"
    fi
    {
      echo "Bạn đang tiếp tục một task đã làm dở (phiên trước bị cắt vì giới hạn 100 lượt của provider)."
      if [[ -s "$handoff" ]]; then echo; echo "### Bản bàn giao từ phiên trước"; cat "$handoff"; fi
      echo "Đọc AGENTS.md. Code hiện có trong worktree này là kết quả phiên trước — xem bằng git status / git diff, KHÔNG làm lại từ đầu."
      echo
      echo "### Trạng thái hiện tại"
      echo '```'; git -C "$wt" log --oneline origin/main..HEAD; git -C "$wt" status --short | head -60; echo '```'
      echo
      echo "### Yêu cầu đang làm"
      # A continuation's request is the original one, not the previous continuation file
      # (otherwise each hand-off nests the last one and the prompt keeps growing).
      cat "${OC_ORIG_MSG:-$msg}"
      if [[ "${OC_ORIG_MSG:-$msg}" != "$rd/prompt.md" && -f "$rd/prompt.md" ]]; then
        echo; echo "### Đặc tả gốc của task"; cat "$rd/prompt.md"
      fi
    } >"$rd/continue-$n.md"
    rm -f "$rd/session"
    OC_ORIG_MSG="${OC_ORIG_MSG:-$msg}" OC_CONTINUATION=$(( ${OC_CONTINUATION:-0} + 1 )) run_opencode "$id" "$rd/continue-$n.md"
    return $?
  fi
  # Transient provider failures (upstream 5xx, overload, rate limit): resume the
  # same session after a pause instead of burning a review round.
  # Match only real error events / stderr, never task text that mentions these words.
  local upstream_re='upstream_error|Upstream request failed|overloaded|rate.?limit|too many requests|statusCode.?:5[0-9][0-9]|ECONNRESET|ECONNREFUSED|ENOTFOUND|EAI_AGAIN|ETIMEDOUT|socket hang up|fetch failed|network|Unable to forward upstream|response\.failed'
  local errors
  errors="$(python3 -c 'import json,sys
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    try: ev = json.loads(line)
    except ValueError: continue
    if ev.get("type") == "error": print(json.dumps(ev.get("error", {})))' "$out" 2>/dev/null; tail -n 20 "$rd/run-$n.stderr" 2>/dev/null)"
  # An error event ends the run even when opencode exits 0 (attached mode), so do not require rc != 0.
  if grep -Eiq "$upstream_re" <<<"$errors" \
     && [[ "${OC_UPSTREAM_RETRY:-0}" -lt 4 && -s "$rd/session" ]]; then
    local k=$(( ${OC_UPSTREAM_RETRY:-0} + 1 ))
    log "provider lỗi tạm thời (lần $k) — chờ $(( k * 30 ))s rồi tiếp tục cùng session"
    sleep $(( k * 30 ))
    printf '%s\n' "Lượt trước bị ngắt do lỗi tạm thời của provider. Tiếp tục đúng công việc đang dở (xem git status/git diff trong worktree), không làm lại từ đầu, rồi hoàn thành mọi tiêu chí nghiệm thu và viết báo cáo." >"$rd/resume-$n.md"
    OC_UPSTREAM_RETRY=$k run_opencode "$id" "$rd/resume-$n.md" "$(cat "$rd/session")"
    return $?
  fi
  python3 - "$out" >"$rd/report-$n.md" <<'PY' || true
import json, sys
texts = []
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    try: ev = json.loads(line)
    except ValueError: continue
    if ev.get("type") == "text":
        texts.append(ev["part"].get("text", ""))
print(texts[-1] if texts else "(opencode không trả về văn bản)")
PY
  return "$rc"
}

# verify_and_commit <id> <message>
# opencode sometimes writes to the main checkout by absolute path instead of
# its worktree. Parallel tasks make the owner ambiguous, so stop and report.
main_checkout_dirty() {
  local dirty
  dirty="$(git -C "$ROOT" status --porcelain --untracked-files=all -- app server tools)"
  [[ -z "$dirty" ]] && return 1
  log "LỖI: checkout chính bị sửa (opencode ghi nhầm ngoài worktree):"
  printf '%s\n' "$dirty" >&2
  return 0
}

verify_and_commit() {
  local id="$1" msg="$2" wt rd vrc=0
  wt="$(wt_dir "$id")"; rd="$(run_dir "$id")"
  if [[ "${OC_DEFER_VERIFY:-0}" == 1 ]]; then
    log "hoãn verify và commit task $id để điều phối review/kiểm tra gộp"
    return 0
  fi
  if main_checkout_dirty; then
    echo fail >"$rd/verify.status"; echo "main checkout dirty" >"$rd/verify.log"; return 1
  fi
  if [[ -f "$ROOT/.runs/skip-verify" ]]; then  # tạm: gom nhiều task rồi verify một lần
    echo skipped >"$rd/verify.status"
    git -C "$wt" add -A
    git -C "$wt" diff --cached --quiet || git -C "$wt" commit -qm "$msg"
    log "bỏ verify riêng, đã commit task $id"; return 0
  fi
  log "verify task $id"
  "$ROOT/scripts/verify.sh" "$wt" >"$rd/verify.log" 2>&1 || vrc=$?
  if [[ $vrc -eq 0 ]]; then echo ok >"$rd/verify.status"; else echo fail >"$rd/verify.status"; fi
  git -C "$wt" add -A
  if ! git -C "$wt" diff --cached --quiet; then
    git -C "$wt" commit -qm "$msg" && log "đã commit: $msg"
  else
    log "không có thay đổi để commit"
  fi
  log "verify: $(cat "$rd/verify.status") (chi tiết: .runs/$id/verify.log)"
  return "$vrc"
}
