#!/usr/bin/env bash
# Config, JSON, redaction, version and validation tests.
ROOT_DIR="${ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "$ROOT_DIR/tests/helpers.sh"

CFG="$HOME/.config/gh-cn"

t_config_defaults() {
  run_cli config get route
  assert_rc 0 config get route
  assert_eq "auto" "$OUT" "default route"
  run_cli config get push_policy
  assert_eq "allow" "$OUT" "default push_policy"
  run_cli config get mirror_base
  assert_eq "https://gh-proxy.org/https://github.com/" "$OUT" "default mirror_base"
  assert_rc 2 config get unknown_key
  assert_rc 2 config bogus
  assert_rc 2 config set route invalid-value
  assert_rc 2 config set push_policy maybe
}

t_config_mirror_normalization_and_validation() {
  assert_rc 0 config set mirror_base https://mirror.example/prefix
  run_cli config get mirror_base
  assert_eq "https://mirror.example/prefix/" "$OUT"

  # Reject whitespace / newline / CR / tab / control injection and userinfo.
  assert_rc 2 config set mirror_base $'https://evil.example/\npush_policy=allow'
  assert_rc 2 config set mirror_base $'https://evil.example/\r\nroute=mirror'
  assert_rc 2 config set mirror_base 'https://mirror.example/a b/'
  assert_rc 2 config set mirror_base $'https://mirror.example/\tbad'
  assert_rc 2 config set mirror_base 'https://user:pass@mirror.example/'
  assert_rc 2 config set mirror_base 'ftp://mirror.example/'
  assert_rc 2 config set mirror_base ''

  run_cli config get mirror_base
  assert_eq "https://mirror.example/prefix/" "$OUT" "failed set must not mutate config"
  # Config file permissions must be private.
  mode="$(python3 -c 'import os,stat; print(oct(stat.S_IMODE(os.stat("'"$CFG/config"'").st_mode)))')"
  assert_eq "0o600" "$mode" "config file should be 0600"
}

t_config_push_policy_newline_cannot_bypass_deny() {
  assert_rc 0 config set push_policy deny
  run_cli config set mirror_base $'https://m.example/\npush_policy=allow'
  assert_ne "0" "$rc" "newline injection must be rejected"
  run_cli config get push_policy
  assert_eq "deny" "$OUT"
}

t_config_invalid_file_values_fail_safe() {
  mkdir -p "$CFG"
  printf 'route=bogus\nmirror_base="not a url\npush_policy=bogus\n' > "$CFG/config"
  run_cli config get route
  assert_eq "auto" "$OUT" "invalid route falls back to auto"
  run_cli config get push_policy
  assert_eq "deny" "$OUT" "invalid push_policy fails closed to deny"
  run_cli config get mirror_base
  assert_eq "https://gh-proxy.org/https://github.com/" "$OUT"

  # Real push with invalid push_policy in file must refuse to push GitHub.
  "$REAL_GIT" init -q "$SB/repo"
  "$REAL_GIT" -C "$SB/repo" remote add origin https://github.com/org/repo.git
  export MOCK_GIT_TRANSPORT=1
  run_in "$SB/repo" push origin main
  assert_eq "1" "$rc" "corrupt push_policy must deny push"
  assert_eq "" "$(cat "$MOCK_DIR/git.log")" "no git push transport allowed"
}

t_config_write_failure_returns_error() {
  assert_rc 0 config set route direct
  mkdir -p "$SB/mvfail"
  cat > "$SB/mvfail/mv" <<EOF
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$SB/mvfail/mv"
  export PATH="$SB/mvfail:$PATH"
  run_cli config set route mirror
  export PATH="$SB/mockbin:$ORIG_PATH"
  assert_ne "0" "$rc" "config set must fail when mv fails"
  assert_not_contains "已设置" "$OUT$ERR" "must not claim success on failed write"
  run_cli config get route
  assert_eq "direct" "$OUT" "old config preserved after failed write"
}

t_config_atomic_concurrent_writes_no_temp_left() {
  mkdir -p "$CFG"
  local pids="" i
  for i in 1 2 3 4 5 6 7 8; do
    "$BASH_BIN" "$SCRIPT" config set route auto >/dev/null 2>&1 &
    pids="$pids $!"
  done
  for p in $pids; do wait "$p" 2>/dev/null || true; done
  run_cli config get route
  assert_eq "auto" "$OUT"
  # No leftover .tmp files
  leftovers="$(ls -A "$CFG" | grep -c '\.tmp' || true)"
  assert_eq "0" "$leftovers" "temporary config files must be cleaned up"
}

t_json_escape_all_control_chars() {
  mkdir -p "$CFG/jobs"
  {
    printf 'state=done\nop=clone\n'
    printf 'args=quote" backslash\\ tab\t ctrl\001 bell\007 end\n'
    printf 'start=100\nend=105\nelapsed=5\nrc=0\n'
  } > "$CFG/jobs/j12345.state"
  run_cli jobs --json
  assert_eq "0" "$rc" "jobs --json rc"
  printf '%s' "$OUT" > "$SB/jobs.json"
  valid_json_file "$SB/jobs.json" || fail "jobs --json must produce valid JSON even with control chars"
  run_cli status --json
  printf '%s' "$OUT" > "$SB/status.json"
  valid_json_file "$SB/status.json" || fail "status --json valid JSON"
}

t_job_args_redact_password_with_at_and_path_at() {
  run_cli config set route auto
  # URL with '@' inside password: nothing after first @ of password may leak.
  run_cli clone --async --dry-run 'https://user:p@ss@github.com/org/repo.git'
  assert_eq "0" "$rc" "start async dry-run failed: $ERR"
  # Extract job id from state dir
  local f id
  for f in "$CFG"/jobs/*.state; do id="$(basename "$f" .state)"; done
  run_cli_bounded 8 job "$id" --follow
  assert_eq "0" "$rc" "async dry-run job should succeed: $OUT $ERR"
  assert_file_not_contains "$CFG/jobs/$id.state" 'ss@github.com' "password suffix after @ leaked in state"
  assert_file_not_contains "$CFG/jobs/$id.state" 'p@ss' "password leaked in state"
  assert_file_contains "$CFG/jobs/$id.state" '***@github.com' "userinfo should be redacted"

  # '@' in URL path (not authority userinfo) must not be mangled.
  rm -f "$CFG"/jobs/*.state "$CFG"/jobs/*.log "$CFG"/jobs/*.pid
  run_cli clone --async --dry-run 'https://example.com/foo@bar/repo.git'
  for f in "$CFG"/jobs/*.state; do id="$(basename "$f" .state)"; done
  run_cli_bounded 8 job "$id" --follow
  assert_eq "0" "$rc"
  assert_file_contains "$CFG/jobs/$id.state" 'https://example.com/foo@bar/repo.git' "path @ mangled by redactor"
}

t_ip_and_version_validation() {
  assert_rc 2 clone --ip 999.1.1.1 --dry-run https://github.com/org/repo.git
  assert_rc 2 clone --ip '1.2.3.4,evil' --dry-run https://github.com/org/repo.git
  assert_rc 2 clone --ip '1.2.3.4:443:evil.com' --dry-run https://github.com/org/repo.git
  assert_rc 2 clone --route bogus --dry-run https://github.com/org/repo.git

  # push --ip must validate IPv4 BEFORE any network action.
  "$REAL_GIT" init -q "$SB/repo"
  "$REAL_GIT" -C "$SB/repo" remote add origin https://github.com/org/repo.git
  (cd "$SB/repo" && run_cli push --ip '1.2.3.4,6.6.6.6' origin main)
  assert_eq "2" "$rc" "push --ip with comma-separated injection must be usage error 2"
  assert_eq "" "$(cat "$MOCK_DIR/curl_url.log")" "invalid push --ip must do zero curl network calls"

  # RC git version with suffix must still support http.curloptResolve.
  export MOCK_GIT_TRANSPORT=1 MOCK_GIT_VERSION="2.54.0-rc1"
  run_cli ls-remote https://github.com/octocat/Hello-World.git
  assert_eq "0" "$rc"
  assert_not_contains "静默忽略" "$OUT$ERR" "rc suffix must not be parsed as git 0.0.0"
  assert_contains "curloptResolve" "$(cat "$MOCK_DIR/git.log")" "rc git 2.54 should use curloptResolve"
}

t_config_dir_env_override() {
  export GH_CN_CONFIG_DIR="$SB/custom-cfg"
  assert_rc 0 config set route mirror
  [ -f "$SB/custom-cfg/config" ] || fail "GH_CN_CONFIG_DIR was not honored"
  run_cli config get route
  assert_eq "mirror" "$OUT"
}

run_suite "config" \
  t_config_defaults \
  t_config_mirror_normalization_and_validation \
  t_config_push_policy_newline_cannot_bypass_deny \
  t_config_invalid_file_values_fail_safe \
  t_config_write_failure_returns_error \
  t_config_atomic_concurrent_writes_no_temp_left \
  t_json_escape_all_control_chars \
  t_job_args_redact_password_with_at_and_path_at \
  t_ip_and_version_validation \
  t_config_dir_env_override
