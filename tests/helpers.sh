#!/usr/bin/env bash
# Shared helpers for offline test suites. Compatible with bash 3.2.
# This file is sourced by test-*.sh, not executed directly.

set -uo pipefail
export LC_ALL=C

REAL_GIT="${REAL_GIT:-$(command -v git)}"
REAL_CURL="${REAL_CURL:-$(command -v curl)}"
REAL_SSH="$(command -v ssh || true)"
export REAL_GIT REAL_CURL REAL_SSH
REAL_BASH="$(command -v bash)"
ORIG_PATH="$PATH"

PASS=0
FAIL=0
SB=""

track_pid() {
  printf '%s\n' "$1" >> "$TRACKED_PIDS"
}

spawn_sleep() {
  sleep "${1:-300}" </dev/null >/dev/null 2>&1 &
  local p=$!
  track_pid "$p"
  printf '%s' "$p"
}

kill_tracked_pids() {
  local pid
  [ -f "${TRACKED_PIDS:-}" ] || return 0
  while IFS= read -r pid; do
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    [ "$pid" -gt 1 ] || continue
    kill -KILL "$pid" 2>/dev/null || true
  done < "$TRACKED_PIDS"
  : > "$TRACKED_PIDS"
}

setup_sandbox() {
  local n
  n="$(mktemp -d "$SUITE_TMP/case.XXXXXX")" || exit 1
  SB="$n"
  export SB
  printf '%s\n' "$SB" >> "$SUITE_TMP/sandboxes"
  export HOME="$SB/home"
  export XDG_CONFIG_HOME="$SB/xdg"
  export TMPDIR="$SB/tmp"
  export GIT_CONFIG_GLOBAL="$SB/gitconfig"
  export GIT_CONFIG_SYSTEM=/dev/null
  export GIT_CONFIG_NOSYSTEM=1
  export GH_CN_HOSTS_FILE="$SB/hosts"
  export GH_CN_NO_NOTIFY=1
  export MOCK_DIR="$SB/mock"
  mkdir -p "$HOME" "$XDG_CONFIG_HOME" "$TMPDIR" "$MOCK_DIR" "$SB/mockbin"
  unset GH_CN_CONFIG_DIR GH_CN_NONINTERACTIVE GIT_TERMINAL_PROMPT GIT_SSH_COMMAND 2>/dev/null || true
  unset MOCK_GIT_TRANSPORT MOCK_GIT_VERSION MOCK_GIT_BEHAVIOR MOCK_GIT_STDERR MOCK_GIT_RC MOCK_GIT_FAIL_IPS \
    MOCK_GIT_LEAVE_PARTIAL MOCK_GIT_LS_OUTPUT MOCK_CURL MOCK_CURL_DEAD_IPS MOCK_CURL_FAKE_OK_IPS \
    MOCK_CURL_FAIL_ALL MOCK_CURL_DIRECT_DOWN MOCK_MIRROR_CODE MOCK_MIRROR_HTML MOCK_MIRROR_FAIL_HOSTS MOCK_MIRROR_TIME \
    MOCK_HTTPS_FAIL MOCK_HTTPS_CODE MOCK_HOSTS520_FILE MOCK_HOSTS520_CONTENT MOCK_SUDO_OK MOCK_SSH \
    MOCK_SSH_HOSTNAME MOCK_GIT_SLEEP MOCK_GIT_STDOUT MOCK_GIT_STDERR MOCK_BAD_RESOLVE_DOMAINS 2>/dev/null || true
  export GH_CN_HOSTS_FILE="$SB/hosts" GH_CN_NO_NOTIFY=1 MOCK_DIR="$SB/mock"
  CFG="$HOME/.config/gh-cn"; export CFG
  # Default to fully offline mocks; individual tests can opt out explicitly.
  export MOCK_GIT_TRANSPORT=1 MOCK_CURL=1 MOCK_SSH=1 MOCK_SUDO_OK=1
  export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
  export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

  printf '127.0.0.1 localhost\n::1 localhost\n' > "$GH_CN_HOSTS_FILE"
  : > "$MOCK_DIR/git.log"
  : > "$MOCK_DIR/curl.log"
  : > "$MOCK_DIR/curl_url.log"
  : > "$MOCK_DIR/git_env.log"
  install_mock_bins
  PATH="$SB/mockbin:$ORIG_PATH"
  export PATH
  cd "$SB" || exit 1
}

install_mock_bins() {
  # git mock: delegates non-transport commands to real git; intercepts transport when MOCK_GIT_TRANSPORT=1.
  cat > "$SB/mockbin/git" <<'MOCK_GIT_EOF'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = "--version" ]; then
    echo "git version ${MOCK_GIT_VERSION:-2.47.3}"
    exit 0
  fi
done
if [ "${MOCK_GIT_TRANSPORT:-0}" != "1" ]; then
  exec "$REAL_GIT" "$@"
fi

# Parse global options before subcommand (-c k=v, -C dir, --git-dir=..., etc.)
i=0
args=("$@")
argc=$#
sub=""
sub_idx=-1
while [ "$i" -lt "$argc" ]; do
  a="${args[$i]}"
  case "$a" in
    -c|--config|-C|--git-dir|--work-tree|--namespace)
      i=$((i + 2)); continue ;;
    --git-dir=*|--work-tree=*|--namespace=*|--no-pager|--paginate|-P|--bare)
      i=$((i + 1)); continue ;;
    --version) exit 0 ;;
    -*)
      i=$((i + 1)); continue ;;
    *)
      sub="$a"; sub_idx=$i; break ;;
  esac
done

case "$sub" in
  config|rev-parse|remote|symbolic-ref|init|status)
    exec "$REAL_GIT" "$@" ;;
  ls-remote)
    for a in "${args[@]+"${args[@]}"}"; do
      if [ "$a" = "--get-url" ]; then
        exec "$REAL_GIT" "$@"
      fi
    done ;;
esac

# Transport command: log args and environment.
{
  printf 'CALL'
  for a in "${args[@]+"${args[@]}"}"; do
    printf ' [%s]' "$a"
  done
  printf '\n'
} >> "$MOCK_DIR/git.log"
{
  printf 'ENV gcfg=%s term=%s sshcmd=%s\n' "${GIT_CONFIG_GLOBAL:-}" "${GIT_TERMINAL_PROMPT:-}" "${GIT_SSH_COMMAND:-}"
} >> "$MOCK_DIR/git_env.log"
if [ -n "${GIT_CONFIG_GLOBAL:-}" ] && [ -f "${GIT_CONFIG_GLOBAL:-}" ]; then
  "$REAL_GIT" config --file "$GIT_CONFIG_GLOBAL" --get-regexp 'extraheader' >/dev/null 2>&1 && echo "GCFG_EXTRAHEADER=present" >> "$MOCK_DIR/git_env.log"
  "$REAL_GIT" config --file "$GIT_CONFIG_GLOBAL" --get-regexp 'credential\.helper' >/dev/null 2>&1 && echo "GCFG_CRED_HELPER=present" >> "$MOCK_DIR/git_env.log"
  "$REAL_GIT" config --file "$GIT_CONFIG_GLOBAL" --get-regexp '^url\..*\.insteadof$' >/dev/null 2>&1 && echo "GCFG_INSTEADOF=present" >> "$MOCK_DIR/git_env.log"
  "$REAL_GIT" config --file "$GIT_CONFIG_GLOBAL" --get-regexp '^http\.proxy$' >/dev/null 2>&1 && echo "GCFG_HTTP_PROXY=present" >> "$MOCK_DIR/git_env.log"
fi

if [ "$sub" = "ls-remote" ]; then
  printf '%s\n' "${MOCK_GIT_LS_OUTPUT:-7fd1a60b01f91b314f59955a4e4d4e80d8edf11d	HEAD}"
fi
if [ -n "${MOCK_GIT_STDOUT:-}" ]; then
  printf '%s\n' "$MOCK_GIT_STDOUT"
fi

# Simulate real git clone destination checks & partial artifacts.
clone_target=""
bare=0
if [ "$sub" = "clone" ]; then
  endopts=0
  skip_next=0
  prev_url_seen=0
  for a in "${args[@]+"${args[@]}"}"; do
    if [ "$skip_next" = 1 ]; then skip_next=0; continue; fi
    if [ "$endopts" = 0 ]; then
      case "$a" in
        --) endopts=1; continue ;;
        --bare|--mirror) bare=1; continue ;;
        -c|--config|--depth|--branch|-b|--origin|-o|--reference|--reference-if-able|--template|--separate-git-dir|--filter|--jobs|-j|--upload-pack|-u|--shallow-since|--shallow-exclude|--server-option)
          skip_next=1; continue ;;
        --*=*) continue ;;
        -*) continue ;;
      esac
    fi
    if [ "$prev_url_seen" = 0 ]; then
      case "$a" in
        https://*|http://*|git@*|ssh://*) clone_target_seen_url="$a"; prev_url_seen=1 ;;
      esac
    else
      clone_target="$a"
      break
    fi
  done
  if [ -z "$clone_target" ] && [ "$prev_url_seen" = 1 ]; then
    bn="${clone_target_seen_url##*/}"
    bn="${bn%.git}"
    if [ "$bare" = 1 ]; then bn="$bn.git"; fi
    clone_target="$bn"
  fi
  if [ -n "$clone_target" ] && [ -d "$clone_target" ] && [ -n "$(ls -A "$clone_target" 2>/dev/null)" ]; then
    printf "fatal: destination path '%s' already exists and is not an empty directory.\n" "$clone_target" >&2
    exit 128
  fi
fi

behavior="${MOCK_GIT_BEHAVIOR:-ok}"
fail=0
fail_msg="${MOCK_GIT_STDERR:-fatal: unable to access 'https://github.com/...': Could not resolve host: github.com}"
fail_rc="${MOCK_GIT_RC:-128}"

# Per-IP network failure simulation.
if [ -n "${MOCK_GIT_FAIL_IPS:-}" ]; then
  for a in "${args[@]+"${args[@]}"}"; do
    case "$a" in
      http.curloptResolve=github.com:443:*)
        ip="${a##*:}"
        case " $MOCK_GIT_FAIL_IPS " in *" $ip "*) fail=1 ;; esac
        ;;
    esac
  done
fi

if [ "$behavior" = "fail_always" ]; then
  fail=1
elif [ "$behavior" = "fail_network_once" ] || [ "$behavior" = "fail_nonnet_once" ]; then
  n=0
  [ -f "$MOCK_DIR/transport_count" ] && n="$(cat "$MOCK_DIR/transport_count")"
  n=$((n + 1))
  printf '%s' "$n" > "$MOCK_DIR/transport_count"
  if [ "$n" -eq 1 ]; then
    fail=1
    if [ "$behavior" = "fail_nonnet_once" ]; then
      fail_msg="${MOCK_GIT_STDERR:-error: Your local changes to the following files would be overwritten by merge:}"
      fail_rc="${MOCK_GIT_RC:-1}"
    fi
  fi
fi

if [ -n "${MOCK_GIT_SLEEP:-}" ]; then
  echo "$$" >> "$MOCK_DIR/transport_pids"
  sleep "$MOCK_GIT_SLEEP"
fi

if [ "$fail" = "1" ]; then
  if [ "$sub" = "clone" ] && [ -n "$clone_target" ]; then
    if [ "$bare" = 1 ]; then
      mkdir -p "$clone_target/objects" 2>/dev/null || true
      printf 'ref: refs/heads/main\n' > "$clone_target/HEAD" 2>/dev/null || true
    else
      mkdir -p "$clone_target/.git/objects" 2>/dev/null || true
    fi
  fi
  printf '%s\n' "$fail_msg" >&2
  exit "$fail_rc"
fi
if [ "$sub" = "clone" ] && [ -n "$clone_target" ]; then
  if [ "$bare" = 1 ]; then
    mkdir -p "$clone_target/objects" 2>/dev/null || true
    printf 'ref: refs/heads/main\n' > "$clone_target/HEAD" 2>/dev/null || true
  else
    mkdir -p "$clone_target/.git" 2>/dev/null || true
  fi
fi
exit 0
MOCK_GIT_EOF
  chmod +x "$SB/mockbin/git"

  # curl mock: honors -o and -w for the endpoints gh-cn uses.
  cat > "$SB/mockbin/curl" <<'MOCK_CURL_EOF'
#!/usr/bin/env bash
if [ "${MOCK_CURL:-1}" != "1" ]; then
  exec "$REAL_CURL" "$@"
fi
for a in "$@"; do
  if [ "$a" = "--version" ] || [ "$a" = "-V" ]; then
    echo "curl 8.14.1 (mock)"
    exit 0
  fi
done

outfile=""
wfmt=""
url=""
resolve_arg=""
args=("$@")
argc=$#
i=0
while [ "$i" -lt "$argc" ]; do
  a="${args[$i]}"
  case "$a" in
    -o|--output)
      if [ $((i + 1)) -lt "$argc" ]; then outfile="${args[$((i + 1))]}"; fi
      i=$((i + 2)); continue ;;
    -w|--write-out)
      if [ $((i + 1)) -lt "$argc" ]; then wfmt="${args[$((i + 1))]}"; fi
      i=$((i + 2)); continue ;;
    --resolve)
      if [ $((i + 1)) -lt "$argc" ]; then resolve_arg="${args[$((i + 1))]}"; fi
      i=$((i + 2)); continue ;;
    http://*|https://*)
      url="$a" ;;
  esac
  i=$((i + 1))
done

printf '%s\n' "$url" >> "$MOCK_DIR/curl_url.log"

emit() {
  local body="$1" code="$2" t="${3:-0.012}" rc="${4:-0}"
  if [ -n "$outfile" ] && [ "$outfile" != "-" ]; then
    if [ "$code" != "000" ]; then
      printf '%s' "$body" > "$outfile"
    else
      : > "$outfile"
    fi
  else
    if [ "$code" != "000" ]; then printf '%s' "$body"; fi
  fi
  if [ -n "$wfmt" ]; then
    local s="$wfmt"
    s="${s//%\{http_code\}/$code}"
    s="${s//%\{time_total\}/$t}"
    printf '%s' "$s"
  fi
  return "$rc"
}

# github.com git protocol probe
case "$resolve_arg" in
  github.com:443:*)
    ip="${resolve_arg##*:}"
    if [ "${MOCK_CURL_DIRECT_DOWN:-0}" = "1" ]; then emit "" 000 6.0 7; exit $?; fi
    case " ${MOCK_CURL_DEAD_IPS:-} " in *" $ip "*) emit "" 000 6.0 7; exit $? ;; esac
    case " ${MOCK_CURL_FAKE_OK_IPS:-} " in *" $ip "*) emit "<html>fake HTTP 200 ok</html>" 200 0.01 0; exit $? ;; esac
    if [ "${MOCK_CURL_FAIL_ALL:-0}" = "1" ]; then emit "" 000 6.0 7; exit $?; fi
    emit "001e# service=git-upload-pack
0000" 200 0.01 0
    exit $?
    ;;
*:*)
  # Generic --resolve host:443:ip validation (non-github domains)
  case " ${MOCK_BAD_RESOLVE_DOMAINS:-} " in
    *" ${url#https://} "*|*" ${url#https://}"*) ;;
  esac
  domport="${resolve_arg%%:*}"
  case " ${MOCK_BAD_RESOLVE_DOMAINS:-} " in
    *" $domport "*) emit "" 000 5.0 7; exit $? ;;
  esac
  emit "<html>ok</html>" 200 0.01 0
  exit $?
  ;;
esac

case "$url" in
  https://raw.hellogithub.com/*|*/hosts*)
    if [ -n "${MOCK_HOSTS520_FILE:-}" ] && [ -f "$MOCK_HOSTS520_FILE" ]; then
      body="$(cat "$MOCK_HOSTS520_FILE")"
    else
      body="${MOCK_HOSTS520_CONTENT:-1.2.3.4 github.com}"
    fi
    emit "$body" "${MOCK_MIRROR_CODE:-200}" "0.05" 0
    exit $?
    ;;
esac

if [[ "$url" == */info/refs* ]]; then
  hostpart="${url#*://}"; hostpart="${hostpart%%/*}"
  case " ${MOCK_MIRROR_FAIL_HOSTS:-} " in
    *" $hostpart "*) emit "" 000 8.0 28; exit $? ;;
  esac
  code="${MOCK_MIRROR_CODE:-200}"
  if [ "${MOCK_MIRROR_HTML:-0}" = "1" ]; then
    body="<html>login or fake service=git-upload-pack page</html>"
  else
    body="001e# service=git-upload-pack
0000...."
  fi
  if [ "$code" != "200" ] || [ "${MOCK_CURL_FAIL_ALL:-0}" = "1" ]; then
    [ "${MOCK_CURL_FAIL_ALL:-0}" = "1" ] && code="000"
    emit "$body" "$code" "8.0" 28
    exit $?
  fi
  emit "$body" "$code" "${MOCK_MIRROR_TIME:-0.05}" 0
  exit $?
fi

# Plain HTTPS page (doctor https://github.com)
if [ "${MOCK_HTTPS_FAIL:-0}" = "1" ]; then
  emit "" "000" "10.0" 28
  exit $?
fi
emit "<html>ok</html>" "${MOCK_HTTPS_CODE:-200}" "0.2" 0
exit $?
MOCK_CURL_EOF
  chmod +x "$SB/mockbin/curl"

  # sudo mock: passwordless sudo when MOCK_SUDO_OK=1 (execs command as current user).
  cat > "$SB/mockbin/sudo" <<'MOCK_SUDO_EOF'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = "/etc/hosts" ] && [ "${ALLOW_REAL_ETC_HOSTS:-0}" != "1" ]; then
    echo "REFUSED: test mock sudo will never touch real /etc/hosts" >&2
    exit 99
  fi
done
if [ "${1:-}" = "-n" ]; then
  shift
  if [ "${1:-}" = "true" ]; then
    [ "${MOCK_SUDO_OK:-1}" = "1" ] && exit 0 || exit 1
  fi
fi
if [ "${MOCK_SUDO_OK:-1}" != "1" ]; then exit 1; fi
exec "$@"
MOCK_SUDO_EOF
  chmod +x "$SB/mockbin/sudo"

  # ssh mock: handles -G hostname resolution locally when MOCK_SSH=1.
  cat > "$SB/mockbin/ssh" <<'MOCK_SSH_EOF'
#!/usr/bin/env bash
if [ "${MOCK_SSH:-0}" != "1" ]; then
  if [ -n "${REAL_SSH:-}" ]; then exec "$REAL_SSH" "$@"; fi
  exit 0
fi
if [ "${1:-}" = "-G" ]; then
  host="${2:-}"
  resolved="${MOCK_SSH_HOSTNAME:-github.com}"
  case "$host" in
    *gitlab*|*internal*) resolved="gitlab.internal.example" ;;
  esac
  printf 'hostname %s\n' "$resolved"
  exit 0
fi
exit 0
MOCK_SSH_EOF
  chmod +x "$SB/mockbin/ssh"

  # fake mv helper path handled via custom PATH when needed
}

# Build a PATH with selected executables hidden (e.g. sudo or setsid).
make_path_without() {
  local exclude=" $1 " d f b
  local ddir="$SB/restricted-bin"
  mkdir -p "$ddir"
  local oldIFS="$IFS"
  IFS=':'
  for d in $ORIG_PATH; do
    [ -d "$d" ] || continue
    for f in "$d"/*; do
      b="${f##*/}"
      [ -x "$f" ] || continue
      case "$exclude" in *" $b "*) continue ;; esac
      [ -e "$ddir/$b" ] || ln -s "$f" "$ddir/$b" 2>/dev/null || true
    done
  done
  IFS="$oldIFS"
  printf '%s' "$SB/mockbin:$ddir"
}

run_cli() {
  rc=0
  "$BASH_BIN" "$SCRIPT" "$@" > "$SB/stdout" 2> "$SB/stderr" || rc=$?
  OUT="$(cat "$SB/stdout" 2>/dev/null || true)"
  ERR="$(cat "$SB/stderr" 2>/dev/null || true)"
}

run_in() {
  local d="$1"
  shift
  rc=0
  ( cd "$d" && "$BASH_BIN" "$SCRIPT" "$@" ) > "$SB/stdout" 2> "$SB/stderr" || rc=$?
  OUT="$(cat "$SB/stdout" 2>/dev/null || true)"
  ERR="$(cat "$SB/stderr" 2>/dev/null || true)"
}

# Run gh-cn with a wall-clock timeout so hung --follow bugs fail fast in tests.
run_cli_bounded() {
  local max_s="${1:-5}"
  shift
  local p i=0 max_ticks
  max_ticks=$((max_s * 10))
  rc=0
  : > "$SB/stdout"; : > "$SB/stderr"
  "$BASH_BIN" "$SCRIPT" "$@" > "$SB/stdout" 2> "$SB/stderr" &
  p=$!
  track_pid "$p"
  while kill -0 "$p" 2>/dev/null; do
    if [ "$i" -ge "$max_ticks" ]; then
      kill -KILL "$p" 2>/dev/null || true
      wait "$p" 2>/dev/null || true
      rc=124
      OUT="$(cat "$SB/stdout" 2>/dev/null || true)"
      ERR="$(cat "$SB/stderr" 2>/dev/null || true)"
      return 0
    fi
    sleep 0.1
    i=$((i + 1))
  done
  wait "$p" 2>/dev/null || rc=$?
  OUT="$(cat "$SB/stdout" 2>/dev/null || true)"
  ERR="$(cat "$SB/stderr" 2>/dev/null || true)"
  return 0
}

fail() {
  printf '    ASSERT FAIL: %s\n' "$*" >&2
  [ -s "$SB/stdout" ] && { printf '    stdout: '; head -c 600 "$SB/stdout"; printf '\n'; }
  [ -s "$SB/stderr" ] && { printf '    stderr: '; head -c 600 "$SB/stderr"; printf '\n'; }
  exit 1
}

assert_eq() {
  [ "$1" = "$2" ] || fail "${3:-expected '$1', got '$2'} (expected='$1' actual='$2')"
}

assert_ne() {
  [ "$1" != "$2" ] || fail "${3:-values should differ, both '$1'}"
}

assert_rc() {
  local want="$1"; shift
  run_cli "$@"
  assert_eq "$want" "$rc" "command gh-cn $* expected rc=$want, got rc=$rc"
}

assert_contains() {
  case "$2" in *"$1"*) ;; *) fail "${3:-string missing '$1'}: got '$2'" ;; esac
}

assert_not_contains() {
  case "$2" in *"$1"*) fail "${3:-string should not contain '$1'}: got '$2'" ;; esac
}

assert_file_contains() {
  local f="$1" s="$2"
  [ -f "$f" ] || fail "file not found: $f"
  case "$(cat "$f")" in *"$s"*) ;; *) fail "$f missing '$s'" ;; esac
}

assert_file_not_contains() {
  local f="$1" s="$2"
  [ -f "$f" ] || return 0
  case "$(cat "$f")" in *"$s"*) fail "$f unexpectedly contains '$s'" ;; esac
}

line_count() {
  wc -l < "$1" 2>/dev/null | tr -d ' ' || printf '0'
}

wait_for_file_pattern() {
  local f="$1" pat="$2" max="${3:-50}" i=0
  while [ "$i" -lt "$max" ]; do
    if [ -f "$f" ]; then
      case "$(cat "$f" 2>/dev/null)" in *$pat*) return 0 ;; esac
    fi
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

valid_json_file() {
  python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$1" >/dev/null 2>&1
}

# Test runner entry used by each test-*.sh
run_suite() {
  local suite_name="$1"
  shift
  local t rc
  printf '# %s (bash %s)\n' "$suite_name" "$BASH_VERSION"
  for t in "$@"; do
    if [ -n "${TEST_FILTER:-}" ]; then
      case "$t" in *"$TEST_FILTER"*) ;; *) continue ;; esac
    fi
    local log="$SUITE_TMP/case-$suite_name-$t.log"
    rc=0
    ( setup_sandbox; "$t" ) > "$log" 2>&1 || rc=$?
    if [ "$rc" -eq 0 ]; then
      PASS=$((PASS + 1))
      printf 'ok - %s\n' "$t"
    else
      FAIL=$((FAIL + 1))
      printf 'not ok - %s (rc=%s)\n' "$t" "$rc"
      sed 's/^/    /' "$log" | tail -n 25
    fi
    kill_tracked_pids
    if [ -f "$SUITE_TMP/sandboxes" ]; then
      while IFS= read -r sbd; do
        case "$sbd" in
          "$SUITE_TMP"/case.*)
            # 若用例中途失败，detach 后台任务子进程可能带 $sbd 路径参数仍存活：按唯一沙盒路径精准清理
            if command -v pkill >/dev/null 2>&1; then
              pkill -KILL -f -- "$sbd" 2>/dev/null || true
            fi
            rm -rf -- "$sbd" 2>/dev/null || true
            ;;
        esac
      done < "$SUITE_TMP/sandboxes"
      : > "$SUITE_TMP/sandboxes"
    fi
  done
  printf '__SUMMARY_PASS=%d __SUMMARY_FAIL=%d\n' "$PASS" "$FAIL"
  [ "$FAIL" -eq 0 ]
}
