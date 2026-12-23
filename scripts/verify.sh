#!/usr/bin/env bash
# Usage: scripts/verify.sh [dir]   — all checks that must pass before merge.
set -euo pipefail
dir="${1:-$(git rev-parse --show-toplevel)}"; cd "$dir"
fail=0
step() { printf '\n== %s\n' "$*"; }

step "shell scripts"
mapfile -t sh_files < <(git ls-files --cached --others --exclude-standard '*.sh')
if ((${#sh_files[@]})); then
  for f in "${sh_files[@]}"; do bash -n "$f" || fail=1; done
  sc="$(command -v shellcheck || find "$HOME/Library/Python" -path '*/bin/shellcheck' 2>/dev/null | head -1 || true)"
  if [[ -n "$sc" ]]; then "$sc" -x "${sh_files[@]}" || fail=1
  else echo "(shellcheck chưa cài — chỉ kiểm tra cú pháp)"; fi
fi

if [[ -f app/pubspec.yaml ]]; then
  step "flutter"
  (cd app && flutter pub get >/dev/null \
    && dart format --output=none --set-exit-if-changed lib test \
    && flutter analyze --no-pub \
    && flutter test --no-pub) || fail=1
fi

python_test_args=(discover bridge/tests)
if [[ "${VERIFY_PYTHON_VERBOSE:-0}" == 1 ]]; then python_test_args+=(-v); fi
python3 -m unittest "${python_test_args[@]}" || fail=1

for p in $(git ls-files --cached --others --exclude-standard '*/package.json' 'package.json'); do
  d="$(dirname "$p")"
  if grep -q '"test"' "$p"; then step "npm test ($d)"; (cd "$d" && npm ci --silent && npm test --silent) || fail=1; fi
done

echo; if ((fail)); then echo "VERIFY: FAIL"; else echo "VERIFY: OK"; fi
exit "$fail"
