#!/usr/bin/env bash
set -euo pipefail

usage() {
  printf '%s\n' \
    'Cách dùng: server/install.sh [--port N] [--dry-run] [--help]' \
    '  --port N   Cổng loopback, mặc định 4096 (1–65535).' \
    '  --dry-run  In thao tác và nội dung file; không thay đổi máy.' \
    '  --help     Hiện hướng dẫn này.'
}

die() { printf 'Lỗi: %s\n' "$1" >&2; exit "${2:-1}"; }

port=4096
dry_run=0
while (($#)); do
  case "$1" in
    --port)
      (($# >= 2)) || die '--port cần một số cổng.' 2
      port=$2
      shift 2
      ;;
    --dry-run) dry_run=1; shift ;;
    --help|-h) usage; exit 0 ;;
    *) die "Tham số không hợp lệ: $1. Dùng --help để xem hướng dẫn." 2 ;;
  esac
done
[[ "$port" =~ ^[0-9]{1,5}$ ]] || die 'Cổng phải là số từ 1 đến 65535.' 2
((10#$port >= 1 && 10#$port <= 65535)) || die 'Cổng phải là số từ 1 đến 65535.' 2
port=$((10#$port))

user_shell=${SHELL:-/bin/sh}
if ! opencode_bin=$("$user_shell" -lc 'command -v opencode' 2>/dev/null); then
  die "Không tìm thấy opencode trong login shell $user_shell. Hãy cài opencode trước." 2
fi
[[ "$opencode_bin" = /* && -x "$opencode_bin" ]] || \
  die "Login shell $user_shell không trả về đường dẫn tuyệt đối tới binary opencode thực thi được." 2
command -v curl >/dev/null 2>&1 || die 'Cần curl để kiểm tra /global/health.'

script_dir=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
service_path="$(dirname -- "$opencode_bin"):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
base_url="http://127.0.0.1:$port"
label=dev.remotecli.opencode
unit=remotecli-opencode.service
state_dir="$HOME/.local/state/remote-cli"
pid_file="$state_dir/opencode.pid"
fallback_pid=''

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

bootstrap_launchagent() {
  local domain=$1 service_file=$2 attempt
  if ((dry_run)); then
    run launchctl bootstrap "$domain" "$service_file"
    printf '[dry-run] Bootstrap tối đa 5 lần, cách nhau 1s nếu lỗi.\n'
    return 0
  fi
  for ((attempt = 1; attempt <= 5; attempt++)); do
    if launchctl bootstrap "$domain" "$service_file"; then return 0; fi
    if ((attempt < 5)); then sleep 1; fi
  done
  printf 'Lỗi: Không bootstrap được LaunchAgent %s sau 5 lần.\n' "$service_file" >&2
  return 1
}

write_file() {
  local path=$1 content=$2
  run mkdir -p "$(dirname -- "$path")"
  if ((dry_run)); then
    printf '\n--- Ghi %s ---\n%s\n--- Hết file ---\n\n' "$path" "$content"
  else
    printf '%s\n' "$content" > "$path"
  fi
}

xml_escape() {
  local value=$1
  value=${value//&/'&amp;'}
  value=${value//</'&lt;'}
  value=${value//>/'&gt;'}
  value=${value//\"/'&quot;'}
  value=${value//\'/'&apos;'}
  printf '%s' "$value"
}

systemd_escape() {
  local value=$1
  value=${value//\\/\\\\}
  value=${value//\"/\\\"}
  value=${value//$'\n'/\\n}
  value=${value//$'\r'/\\r}
  value=${value//$'\t'/\\t}
  value=${value//%/%%}
  printf '%s' "$value"
}

# Reject broken marker pairs rather than discarding unrelated shell settings.
strip_alias() {
  local path=$1 line in_block=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    case "$line" in
      '# >>> remote-cli >>>')
        ((in_block == 0)) || die "Khối alias bị lồng trong $path. Hãy sửa các dấu mốc trước."
        in_block=1
        ;;
      '# <<< remote-cli <<<')
        ((in_block == 1)) || die "Khối alias thiếu dấu mở trong $path."
        in_block=0
        ;;
      *) if ((in_block == 0)); then printf '%s\n' "$line"; fi ;;
    esac
  done < "$path"
  ((in_block == 0)) || die "Khối alias thiếu dấu đóng trong $path."
}

healthy() {
  local status
  status=$(curl --noproxy '*' --silent --output /dev/null --write-out '%{http_code}' \
    --connect-timeout 1 --max-time 1 "$base_url/global/health") || return 1
  [[ "$status" == 200 ]]
}

load_fallback_pid() {
  local args
  [[ -f "$pid_file" ]] || return 1
  IFS= read -r fallback_pid < "$pid_file" || return 1
  [[ "$fallback_pid" =~ ^[0-9]+$ ]] && ((fallback_pid > 1)) || return 1
  kill -0 "$fallback_pid" 2>/dev/null || return 1
  args=$(ps -p "$fallback_pid" -o args=) || return 1
  [[ "$args" == *opencode*' serve --hostname 127.0.0.1 --port '* ]]
}

stop_fallback() {
  local attempt
  if load_fallback_pid; then
    run kill "$fallback_pid"
    if ((dry_run == 0)); then
      for ((attempt = 0; attempt < 5; attempt++)); do
        kill -0 "$fallback_pid" 2>/dev/null || break
        sleep 1
      done
      if kill -0 "$fallback_pid" 2>/dev/null; then
        die "Tiến trình nohup $fallback_pid chưa dừng; xem log rồi thử lại."
      fi
    fi
  fi
  if [[ -f "$pid_file" ]]; then run rm -f "$pid_file"; fi
}

# Prepare all rc changes before modifying any service or file.
alias_marker="$HOME/.local/state/remote-cli/aliases-off"
rc_paths=()
rc_contents=()
for rc in "$HOME/.zshrc" "$HOME/.bashrc"; do
  [[ -f "$rc" ]] || continue
  clean_content=$(strip_alias "$rc")
  block="# >>> remote-cli >>>"$'\n'"alias oc='opencode attach $base_url'"
  # Keep the rcc aliases that share this block; setup adds them only after rcc exists.
  if [[ ! -e "$alias_marker" ]]; then
    rcc_lines=$(grep '  # rcc$' "$rc" || true)
    if [[ -n "$rcc_lines" ]]; then block+=$'\n'"$rcc_lines"; fi
  fi
  block+=$'\n'"# <<< remote-cli <<<"
  if [[ -n "$clean_content" ]]; then block="$clean_content"$'\n\n'"$block"; fi
  rc_paths+=("$rc")
  rc_contents+=("$block")
done

platform=$(uname -s)
service_loaded=0
case "$platform" in
  Darwin)
    domain="gui/$(id -u)"
    service_file="$HOME/Library/LaunchAgents/$label.plist"
    if launchctl print "$domain/$label" >/dev/null 2>&1; then service_loaded=1; fi
    ;;
  Linux)
    service_file="$HOME/.config/systemd/user/$unit"
    if command -v systemctl >/dev/null 2>&1 && systemctl --user show-environment >/dev/null 2>&1; then
      if systemctl --user is-active --quiet "$unit"; then service_loaded=1; fi
    else
      platform=Linux-nohup
    fi
    if load_fallback_pid; then service_loaded=1; fi
    ;;
  *) die "Chưa hỗ trợ hệ điều hành $platform (cần macOS hoặc Linux)." ;;
esac

printf 'opencode: %s\nKiểm tra %s/global/health ...\n' "$opencode_bin" "$base_url"
if healthy; then
  printf 'Đã có server trả HTTP 200 trên cổng %s.\n' "$port"
  if ((service_loaded == 0)); then
    if ((dry_run)); then
      printf '[dry-run] Khi cài thật, cần dừng server đang chạy ngoài bộ cài để tránh trùng cổng.\n'
    else
      die "Cổng $port đang có server ngoài bộ cài. Dừng server đó rồi chạy lại để chuyển sang dịch vụ bền vững."
    fi
  fi
fi

case "$platform" in
  Darwin)
    content=$(< "$script_dir/templates/dev.remotecli.opencode.plist")
    content=${content//"@OPENCODE@"/"$(xml_escape "$opencode_bin")"}
    content=${content//"@PORT@"/"$port"}
    content=${content//"@HOME@"/"$(xml_escape "$HOME")"}
    content=${content//"@PATH@"/"$(xml_escape "$service_path")"}
    content=${content//"@LOG@"/"$(xml_escape "$HOME/Library/Logs/remotecli-opencode.log")"}
    if ((service_loaded)); then
      run launchctl bootout "$domain/$label"
      wait_for_launchagent_unload "$domain/$label"
    fi
    write_file "$service_file" "$content"
    run mkdir -p "$HOME/Library/Logs"
    bootstrap_launchagent "$domain" "$service_file"
    ;;
  Linux)
    stop_fallback
    content=$(< "$script_dir/templates/remotecli-opencode.service")
    exec_path=$(systemd_escape "$opencode_bin")
    exec_path=${exec_path//\$/\$\$}
    content=${content//"@OPENCODE@"/"$exec_path"}
    content=${content//"@PORT@"/"$port"}
    content=${content//"@PATH@"/"$(systemd_escape "$service_path")"}
    write_file "$service_file" "$content"
    run systemctl --user daemon-reload
    run systemctl --user enable --now "$unit"
    # enable --now does not restart an already active service after a port change.
    if ((service_loaded)); then run systemctl --user restart "$unit"; fi
    ;;
  Linux-nohup)
    printf 'Cảnh báo: không có systemd user; dùng nohup, không tự khởi động lại khi lỗi hoặc reboot.\n' >&2
    stop_fallback
    run mkdir -p "$state_dir"
    if ((dry_run)); then
      printf '[dry-run] Chạy trong %q: nohup %q serve --hostname 127.0.0.1 --port %q >> %q 2>&1 < /dev/null &\n' \
        "$HOME" "$opencode_bin" "$port" "$state_dir/opencode.log"
      printf '[dry-run] Ghi PID tiến trình nền vào %s\n' "$pid_file"
    else
      (
        cd "$HOME"
        export PATH="$service_path"
        nohup "$opencode_bin" serve --hostname 127.0.0.1 --port "$port" \
          >> "$state_dir/opencode.log" 2>&1 < /dev/null &
        printf '%s\n' "$!" > "$pid_file"
      )
    fi
    ;;
esac

for ((index = 0; index < ${#rc_paths[@]}; index++)); do
  write_file "${rc_paths[index]}" "${rc_contents[index]}"
done
if ((${#rc_paths[@]} == 0)); then
  printf 'Không có ~/.zshrc hoặc ~/.bashrc; không có file rc để thêm alias.\n'
fi

if ((dry_run)); then
  printf '[dry-run] Chờ tối đa 15s để /global/health trả HTTP 200, rồi in phiên bản và hướng dẫn.\n'
  exit 0
fi

deadline=$((SECONDS + 15))
ready=0
while ((SECONDS < deadline)); do
  if healthy; then ready=1; break; fi
  if ((SECONDS < deadline)); then sleep 1; fi
done
((ready)) || die 'Server chưa sẵn sàng sau 15s. Xem log theo server/README.md.'
version=$(PATH="$service_path" "$opencode_bin" --version)
printf 'opencode %s đã sẵn sàng tại %s\n' "$version" "$base_url"
printf "Mở terminal mới rồi chạy oc, hoặc: opencode attach %s\n" "$base_url"
printf 'Xem sự kiện: node %q --url %q\n' "$script_dir/../tools/sse-probe.mjs" "$base_url"
printf 'Xem log và cách gỡ trong %s/README.md\n' "$script_dir"
