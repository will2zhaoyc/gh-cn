#!/usr/bin/env bash
# Offline regression test runner for gh-cn.
# Usage:
#   bash tests/run-tests.sh [filter]
#   BASH_BIN=/bin/bash bash tests/run-tests.sh [filter]
#   GH_CN_SCRIPT=/path/to/gh-cn.sh bash tests/run-tests.sh [filter]
set -uo pipefail
export LC_ALL=C

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export ROOT_DIR
export SCRIPT="${GH_CN_SCRIPT:-$ROOT_DIR/gh-cn.sh}"
export BASH_BIN="${BASH_BIN:-bash}"
export TEST_FILTER="${1:-}"

if [ ! -f "$SCRIPT" ]; then
  printf 'script not found: %s\n' "$SCRIPT" >&2
  exit 2
fi

SUITE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/gh-cn-tests.XXXXXX")" || exit 1
export SUITE_TMP
export TRACKED_PIDS="$SUITE_TMP/tracked_pids"
: > "$TRACKED_PIDS"

cleanup_suite() {
  local pid
  if [ -f "$TRACKED_PIDS" ]; then
    while IFS= read -r pid; do
      case "$pid" in ''|*[!0-9]*) continue ;; esac
      [ "$pid" -gt 1 ] || continue
      kill -KILL "$pid" 2>/dev/null || true
    done < "$TRACKED_PIDS"
  fi
  rm -rf "$SUITE_TMP"
}
trap cleanup_suite EXIT INT TERM

passed=0
failed=0
total=0

shopt -s nullglob
files=("$ROOT_DIR"/tests/test-*.sh)
shopt -u nullglob

if [ "${#files[@]}" -eq 0 ]; then
  printf 'no test files found\n' >&2
  exit 2
fi

kill_tree() {
  local root="$1" child
  if command -v pgrep >/dev/null 2>&1; then
    for child in $(pgrep -P "$root" 2>/dev/null); do
      kill_tree "$child"
    done
  fi
  kill -KILL "$root" 2>/dev/null || true
}

run_suite_bounded() {
  local file="$1" logf="$2" max_s="${SUITE_TIMEOUT:-120}"
  local p i=0 ticks=$((max_s * 2))
  "$BASH_BIN" "$file" > "$logf" 2>&1 &
  p=$!
  while kill -0 "$p" 2>/dev/null; do
    if [ "$i" -ge "$ticks" ]; then
      kill_tree "$p"
      wait "$p" 2>/dev/null || true
      printf 'SUITE TIMEOUT after %ss: %s\n' "$max_s" "$file" >> "$logf"
      return 124
    fi
    sleep 0.5
    i=$((i + 1))
  done
  wait "$p" 2>/dev/null || return $?
  return 0
}

for file in "${files[@]}"; do
  base="$(basename "$file" .sh)"
  # All files run; run_suite filters by test case name when TEST_FILTER is set.
  printf '\n== %s ==\n' "$base"
  out="$SUITE_TMP/$base.out"
  rc=0
  run_suite_bounded "$file" "$out" || rc=$?
  # Print case-level results and summaries; surface full log on failure.
  cat "$out"
  summary_line="$(sed -n 's/.*\(__SUMMARY_PASS=[0-9][0-9]* __SUMMARY_FAIL=[0-9][0-9]*\).*/\1/p' "$out" | tail -n 1)"
  p="0"
  f="0"
  case "$summary_line" in
    __SUMMARY_PASS=*)
      p="${summary_line#__SUMMARY_PASS=}"
      p="${p%% *}"
      f="${summary_line#*__SUMMARY_FAIL=}"
      ;;
  esac
  if [ "$rc" -ne 0 ] && [ "$f" -eq 0 ]; then
    f=1
    printf 'suite exited with rc=%s without failure summary\n' "$rc"
  fi
  passed=$((passed + p))
  failed=$((failed + f))
  total=$((total + p + f))
done

printf '\n----------------------------------------\n'
printf 'Total: %d  Passed: %d  Failed: %d  (bash: %s)\n' "$total" "$passed" "$failed" "$BASH_BIN"
[ "$failed" -eq 0 ] && [ "$total" -gt 0 ]
