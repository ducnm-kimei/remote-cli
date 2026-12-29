#!/usr/bin/env bash
# Run one coordinator command, retaining its real exit code separately.
set -euo pipefail
status_file="${1:?usage: oc-background.sh <status-file> <command...>}"
shift
rc=0
"$@" || rc=$?
printf '%s\n' "$rc" >"$status_file"
exit "$rc"
