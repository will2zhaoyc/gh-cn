#!/usr/bin/env bash
# hosts management, setup flags, doctor JSON/exit codes, mirror test command tests.
ROOT_DIR="${ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "$ROOT_DIR/tests/helpers.sh"

hosts_520_sample() {
  cat > "$SB/hosts520.txt" <<'EOF'
# GitHub520 sample
1.2.3.4 github.com
5.6.7.8 api.github.com
9.9.9.9 api.github.com
10.10.10.10 badhost.example.com
not-an-ip raw.githubusercontent.com
EOF
  export MOCK_HOSTS520_FILE="$SB/hosts520.txt"
  export MOCK_BAD_RESOLVE_DOMAINS="badhost.example.com"
}

t_hosts_dry_run_and_validation() {
  hosts_520_sample
  local before
  before="$(cat "$GH_CN_HOSTS_FILE")"
  run_cli hosts update --dry-run
  assert_eq "0" "$rc" "hosts update --dry-run failed: $ERR"
  assert_eq "$before" "$(cat "$GH_CN_HOSTS_FILE")" "--dry-run must not modify hosts file"
  assert_contains "# === gh-cn BEGIN ===" "$OUT"
  assert_contains "5.6.7.8 api.github.com" "$OUT"
  assert_not_contains "9.9.9.9 api.github.com" "$OUT" "duplicate domain must keep first valid entry only"
  assert_not_contains "10.10.10.10" "$OUT" "failed validation entry must be excluded"
  assert_not_contains "not-an-ip" "$OUT"

  # --dry-run should not require sudo (even when sudo unavailable/failing).
  export MOCK_SUDO_OK=0
  run_cli hosts update --dry-run
  assert_eq "0" "$rc" "--dry-run must not require sudo"
}

t_hosts_filter_preserves_unclosed_and_handles_crlf() {
  hosts_520_sample
  local crlf
  crlf=$'\r'
  {
    printf '127.0.0.1 localhost\n'
    printf '10.0.0.99 internal-vpc-host\n'
    printf '# === gh-cn BEGIN ===%s\n' "$crlf"
    printf '8.8.8.8 stale-ghcn-entry.example\n' | sed 's/$/\r/'
    printf '# === gh-cn END ===%s\n' "$crlf"
    printf '10.0.0.100 after-crlf-block\n'
    printf '# === gh-cn BEGIN ===\n'
    printf '7.7.7.7 inside-unclosed-block.example\n'
  } > "$GH_CN_HOSTS_FILE"

  run_cli hosts update
  assert_eq "0" "$rc" "hosts update failed: $ERR"
  local content
  content="$(cat "$GH_CN_HOSTS_FILE")"
  assert_contains "internal-vpc-host" "$content"
  assert_contains "after-crlf-block" "$content"
  assert_contains "inside-unclosed-block.example" "$content" "unclosed BEGIN block caused data loss of following lines"
  assert_not_contains "stale-ghcn-entry.example" "$content" "CRLF gh-cn block was not cleaned up"
  # Generated block itself has proper END marker
  assert_file_contains "$GH_CN_HOSTS_FILE" "# === gh-cn END ==="
  assert_file_contains "$GH_CN_HOSTS_FILE" "1.2.3.4 github.com"
}

t_hosts_backup_preserved_across_updates_and_restore() {
  hosts_520_sample
  local orig
  orig=$'127.0.0.1 localhost\n192.168.5.5 my-lan-service\n'
  printf '%s' "$orig" > "$GH_CN_HOSTS_FILE"

  assert_rc 0 hosts update
  assert_file_contains "$GH_CN_HOSTS_FILE" "# === gh-cn BEGIN ==="
  assert_rc 0 hosts update

  assert_rc 0 hosts restore
  assert_eq "${orig%$'\n'}" "$(cat "$GH_CN_HOSTS_FILE")" "restore after 2 updates did not restore original hosts"
  assert_file_not_contains "$GH_CN_HOSTS_FILE" "# === gh-cn"
  assert_file_contains "$GH_CN_HOSTS_FILE" "my-lan-service"
}

t_hosts_non_dry_requires_sudo_before_network() {
  hosts_520_sample
  # PATH with mock curl/git but NO sudo and real id (non-root).
  local rp m2
  rp="$(make_path_without sudo)"
  rp="${rp#*:}"
  mkdir -p "$SB/m2"
  ln -s "$SB/mockbin/git" "$SB/m2/git"
  ln -s "$SB/mockbin/curl" "$SB/m2/curl"
  export PATH="$SB/m2:$rp"
  # Verify id is non-root; if test runner itself is root, simulate non-root via id shim.
  if [ "$(id -u)" = "0" ]; then
    printf '#!/usr/bin/env bash\nif [ "${1:-}" = "-u" ]; then echo 1000; else exec /usr/bin/id "$@"; fi\n' > "$SB/m2/id"
    chmod +x "$SB/m2/id"
  fi

  run_cli hosts update
  assert_eq "1" "$rc" "non-dry hosts update without sudo must exit 1"
  assert_eq "0" "$(line_count "$MOCK_DIR/curl_url.log")" "hosts update without sudo must fail BEFORE network fetching/probing"
  assert_file_not_contains "$MOCK_DIR/curl_url.log" "hellogithub" "must not fetch hosts520 before checking sudo"
}

t_hosts_root_works_without_sudo_binary() {
  hosts_520_sample
  local rp m2
  rp="$(make_path_without sudo)"
  rp="${rp#*:}"
  mkdir -p "$SB/m2"
  ln -s "$SB/mockbin/git" "$SB/m2/git"
  ln -s "$SB/mockbin/curl" "$SB/m2/curl"
  # Simulate root even when tests run as non-root.
  printf '#!/usr/bin/env bash\nif [ "${1:-}" = "-u" ]; then echo 0; else exec /usr/bin/id "$@"; fi\n' > "$SB/m2/id"
  chmod +x "$SB/m2/id"
  export PATH="$SB/m2:$rp"

  run_cli hosts update
  assert_eq "0" "$rc" "root without sudo binary should be able to update hosts: $ERR"
  assert_file_contains "$GH_CN_HOSTS_FILE" "# === gh-cn BEGIN ==="

  run_cli hosts restore
  assert_eq "0" "$rc" "root without sudo binary should be able to restore hosts: $ERR"
  assert_file_not_contains "$GH_CN_HOSTS_FILE" "# === gh-cn BEGIN ==="
}

t_setup_no_hosts_and_noninteractive() {
  export MOCK_SUDO_OK=1
  hosts_520_sample
  local before
  before="$(cat "$GH_CN_HOSTS_FILE")"
  run_cli setup --no-hosts
  assert_eq "0" "$rc" "setup --no-hosts failed: $ERR"
  assert_eq "$before" "$(cat "$GH_CN_HOSTS_FILE")" "setup --no-hosts must not touch hosts"
  [ -f "$HOME/.config/gh-cn/config" ] || fail "setup did not write default config"
  assert_rc 2 setup --bogus-flag
}

t_doctor_exit_codes_and_json() {
  # 1. Direct available
  run_cli doctor --json
  assert_eq "0" "$rc" "doctor --json should return 0 when direct ok"
  printf '%s' "$OUT" > "$SB/d1.json"
  valid_json_file "$SB/d1.json" || fail "doctor --json invalid JSON: $OUT"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["verdict"]=="direct", d; assert len(d["direct_ips"])>0, d; assert isinstance(d["mirror_ok"], bool), d; assert isinstance(d["https_ok"], bool), d' "$SB/d1.json" || fail "bad doctor json content"

  # 2. Direct down, mirror ok
  export MOCK_CURL_DIRECT_DOWN=1
  run_cli doctor --json
  assert_eq "0" "$rc"
  printf '%s' "$OUT" > "$SB/d2.json"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["verdict"]=="mirror", d; assert d["direct_ips"]==[], d' "$SB/d2.json" || fail "expected mirror verdict"
  run_cli doctor
  assert_eq "0" "$rc" "human doctor should also exit 0 when mirror fallback usable"

  # 3. Both down -> exit 1 for both json and human modes.
  export MOCK_CURL_FAIL_ALL=1 MOCK_HTTPS_FAIL=1
  run_cli doctor --json
  assert_eq "1" "$rc" "doctor --json must exit 1 when both direct and mirror unusable"
  printf '%s' "$OUT" > "$SB/d3.json"
  valid_json_file "$SB/d3.json"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["verdict"]=="unavailable", d' "$SB/d3.json"
  run_cli doctor
  assert_eq "1" "$rc" "human doctor must exit 1 when network all down"
  assert_contains "均不可用" "$OUT$ERR"

  # 4. probe --json when all dead still outputs valid JSON with exit 1.
  run_cli probe --json
  assert_eq "1" "$rc"
  printf '%s' "$OUT" > "$SB/p.json"
  valid_json_file "$SB/p.json"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["live"]==[], d' "$SB/p.json"
}

t_probe_ignores_fake_http_200_without_pkt_prefix() {
  export MOCK_CURL_FAKE_OK_IPS="140.82.112.21 140.82.113.21 140.82.114.21 20.205.243.165 20.205.243.166"
  printf '10.9.8.7 github.com\n' > "$GH_CN_HOSTS_FILE"
  # 10.9.8.7 returns pkt -> live list must contain ONLY 10.9.8.7, not fake 200 IPs.
  run_cli probe --json --no-cache
  assert_eq "0" "$rc"
  printf '%s' "$OUT" > "$SB/p2.json"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["live"]==["10.9.8.7"], d' "$SB/p2.json" || fail "fake HTTP 200 IPs accepted by probe: $OUT"
}

t_mirror_test_command_and_json() {
  export MOCK_MIRROR_FAIL_HOSTS="ghfast.top cdn.gh-proxy.org hk.gh-proxy.org edgeone.gh-proxy.org"
  run_cli mirror test -h
  assert_eq "0" "$rc"
  run_cli mirror test --json
  assert_eq "0" "$rc" "mirror test --json should return 0 when at least one mirror works"
  printf '%s' "$OUT" > "$SB/mt.json"
  valid_json_file "$SB/mt.json" || fail "mirror test --json invalid: $OUT"
  python3 - "$SB/mt.json" <<'PY' || fail "unexpected mirror test json content"
import json, sys
data = json.load(open(sys.argv[1]))
assert isinstance(data, list) and len(data) >= 5, data
by_base = {d['mirror_base']: d for d in data}
assert by_base['https://gitclone.com/github.com/']['ok'] is True, data
assert by_base['https://ghfast.top/https://github.com/']['ok'] is False, data
for d in data:
    assert isinstance(d['pkt'], bool), d
    assert 'time_ms' in d, d
PY
  # Human output on stdout is a table.
  run_cli mirror test
  assert_eq "0" "$rc"
  assert_contains "ghfast.top" "$OUT"

  export MOCK_CURL_FAIL_ALL=1
  run_cli mirror test --json
  assert_eq "1" "$rc" "mirror test must exit 1 when all mirrors unreachable"
}

t_disable_and_help_smoke() {
  local cmd
  for cmd in clone pull fetch ls-remote push probe doctor hosts setup status disable config mirror jobs job version; do
    assert_rc 0 "$cmd" -h
  done
  assert_rc 0 hosts update -h
  assert_rc 0 hosts restore -h
  assert_rc 0 config get -h
  assert_rc 0 config set -h
  assert_rc 0 mirror list -h
  assert_rc 0 mirror test -h
  assert_rc 0 job cancel -h
  assert_rc 2 hosts bogus
  assert_rc 2 config bogus
  assert_rc 2 not-a-command
  assert_rc 0 version
  assert_contains "gh-cn v" "$OUT"
}

run_suite "hosts-doctor" \
  t_hosts_dry_run_and_validation \
  t_hosts_filter_preserves_unclosed_and_handles_crlf \
  t_hosts_backup_preserved_across_updates_and_restore \
  t_hosts_non_dry_requires_sudo_before_network \
  t_hosts_root_works_without_sudo_binary \
  t_setup_no_hosts_and_noninteractive \
  t_doctor_exit_codes_and_json \
  t_probe_ignores_fake_http_200_without_pkt_prefix \
  t_mirror_test_command_and_json \
  t_disable_and_help_smoke
