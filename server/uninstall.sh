#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf '%s\n' \
    'Cách dùng: server/uninstall.sh [--dry-run] [--help]' \
    'Gỡ dịch vụ remote-cli, rcc và khối alias; giữ lại log và dữ liệu opencode.' \
    '  --dry-run  In thao tác và nội dung file; không thay đổi máy.'
}

dry_run=0
while (($#)); do
  case "$1" in
    --dry-run) dry_run=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) printf 'Lỗi: tham số không hợp lệ: %s. Dùng --help.\n' "$1" >&2; exit 2 ;;
  esac
done

run() {
  if ((dry_run)); then
    printf '[dry-run]'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

wait_for_launchagent_unload() {
  local target=$1 deadline=$((SECONDS + 10))
  if ((dry_run)); then
    printf '[dry-run] Chờ tối đa 10s để launchctl print %q thất bại.\n' "$target"
    return 0
  fi
  while launchctl print "$target" >/dev/null 2>&1; do
    if ((SECONDS >= deadline)); then
      printf 'Lỗi: LaunchAgent %s chưa gỡ sau 10s.\n' "$target" >&2
      return 1
    fi
    sleep 1
  done
}

strip_alias() {
  local path=$1 line in_block=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      '# >>> remote-cli >>>')
        if ((in_block)); then printf 'Lỗi: khối alias bị lồng trong %s.\n' "$path" >&2; return 1; fi
        in_block=1
        ;;
      '# <<< remote-cli <<<')
        if ((in_block == 0)); then printf 'Lỗi: khối alias thiếu dấu mở trong %s.\n' "$path" >&2; return 1; fi
        in_block=0
        ;;
      *) if ((in_block == 0)); then printf '%s\n' "$line"; fi ;;
    esac
  done < "$path"
  if ((in_block)); then printf 'Lỗi: khối alias thiếu dấu đóng trong %s.\n' "$path" >&2; return 1; fi
}

rc_paths=()
rc_contents=()
for rc in "$HOME/.zshrc" "$HOME/.bashrc" "$HOME/.bash_profile"; do
  [[ -f "$rc" ]] || continue
  content=$(strip_alias "$rc")
  if [[ "$content" != "$(< "$rc")" ]]; then
    rc_paths+=("$rc")
    rc_contents+=("$content")
  fi
done

platform=$(uname -s)
case "$platform" in
  Darwin)
    target="gui/$(id -u)/dev.remotecli.opencode"
    if launchctl print "$target" >/dev/null 2>&1; then
      run launchctl bootout "$target"
      wait_for_launchagent_unload "$target"
    fi
    service_file="$HOME/Library/LaunchAgents/dev.remotecli.opencode.plist"
    if [[ -f "$service_file" ]]; then run rm -f "$service_file"; fi
    ;;
  Linux)
    unit=remotecli-opencode.service
    service_file="$HOME/.config/systemd/user/$unit"
    if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
      if [[ -f "$service_file" ]] || systemctl --user is-active --quiet "$unit"; then
        run systemctl --user disable --now "$unit"
      fi
      if [[ -f "$service_file" ]]; then run rm -f "$service_file"; fi
      run systemctl --user daemon-reload
    else
      printf 'Cảnh báo: không có systemd user; chỉ gỡ unit/link trên đĩa và tiến trình nohup đã lưu.\n' >&2
      if [[ -f "$service_file" ]]; then run rm -f "$service_file"; fi
      link="$HOME/.config/systemd/user/default.target.wants/$unit"
      if [[ -L "$link" ]]; then run rm -f "$link"; fi
    fi
    pid_file="$HOME/.local/state/remote-cli/opencode.pid"
    if [[ -f "$pid_file" ]]; then
      fallback_pid=''
      IFS= read -r fallback_pid < "$pid_file" || true
      if [[ "$fallback_pid" =~ ^[0-9]+$ ]] && ((fallback_pid > 1)) && kill -0 "$fallback_pid" 2>/dev/null; then
        args=$(ps -p "$fallback_pid" -o args= || true)
        if [[ "$args" == *opencode*' serve --hostname 127.0.0.1 --port '* ]]; then
          run kill "$fallback_pid"
          if ((dry_run == 0)); then
            for ((attempt = 0; attempt < 5; attempt++)); do
              kill -0 "$fallback_pid" 2>/dev/null || break
              sleep 1
            done
            if kill -0 "$fallback_pid" 2>/dev/null; then
              printf 'Lỗi: tiến trình nohup %s chưa dừng; giữ file PID để thử lại.\n' "$fallback_pid" >&2
              exit 1
            fi
          fi
        else
          printf 'Bỏ qua PID %s: không còn là opencode serve do bộ cài chạy.\n' "$fallback_pid" >&2
        fi
      fi
      run rm -f "$pid_file"
    fi
    ;;
  *) printf 'Lỗi: chưa hỗ trợ hệ điều hành %s.\n' "$platform" >&2; exit 1 ;;
esac

# rcc: only the launcher this project wrote, its own files and leftover sockets.
launcher="$HOME/.local/bin/rcc"
if [[ -f "$launcher" ]] && grep -qx '# remote-cli rcc launcher' "$launcher"; then run rm -f "$launcher"; fi
rcc_dir="$HOME/.local/share/remote-cli/rcc"
if [[ -d "$rcc_dir" ]]; then run rm -rf "$rcc_dir"; fi
alias_marker="$HOME/.local/state/remote-cli/aliases-off"
if [[ -e "$alias_marker" ]]; then run rm -f "$alias_marker"; fi
pty_dir="$HOME/.remotecli/pty"
if [[ -d "$pty_dir" ]]; then
  for leftover in "$pty_dir"/*.sock "$pty_dir"/*.json; do
    if [[ -e "$leftover" ]]; then run rm -f "$leftover"; fi
  done
  run rmdir "$pty_dir" || true
fi

for ((index = 0; index < ${#rc_paths[@]}; index++)); do
  if ((dry_run)); then
    printf '\n--- Ghi %s ---\n%s\n--- Hết file ---\n' "${rc_paths[index]}" "${rc_contents[index]}"
  else
    printf '%s\n' "${rc_contents[index]}" > "${rc_paths[index]}"
  fi
done
if ((dry_run)); then
  printf '[dry-run] Hoàn tất mô phỏng gỡ cài đặt.\n'
else
  printf 'Đã gỡ dịch vụ và khối alias. Mở terminal mới để cập nhật alias; log được giữ lại.\n'
fi
