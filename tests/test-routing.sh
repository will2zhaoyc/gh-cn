#!/usr/bin/env bash
# Routing, argument parsing, push policy, insteadOf isolation, retry & mirror safety tests.
ROOT_DIR="${ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "$ROOT_DIR/tests/helpers.sh"

make_repo() {
  local dir="$1" origin_url="${2:-https://github.com/org/repo.git}"
  "$REAL_GIT" init -q "$dir"
  "$REAL_GIT" -C "$dir" symbolic-ref HEAD refs/heads/main
  "$REAL_GIT" -C "$dir" remote add origin "$origin_url"
  printf '%s' "$dir"
}

git_call_count() {
  line_count "$MOCK_DIR/git.log"
}

curl_call_count() {
  line_count "$MOCK_DIR/curl_url.log"
}

t_double_dash_preserved_and_stops_ghcn_flags() {
  export MOCK_GIT_TRANSPORT=1
  run_cli clone --route=direct https://github.com/octocat/Hello-World.git -- --async
  assert_eq "0" "$rc" "clone with -- --async failed: $ERR"
  assert_contains "[--] [--async]" "$(cat "$MOCK_DIR/git.log")" "-- separator must be passed to git"
  run_cli jobs --json
  assert_eq "[]" "$OUT" "--async after -- must not start async job"

  # -h after -- is positional, not help flag.
  run_cli clone --dry-run -- https://github.com/octocat/Hello-World.git -h
  assert_eq "0" "$rc"
  assert_contains "路由计划" "$OUT" "after --, -h must not trigger help"
}

t_option_values_not_mistaken_for_urls() {
  # --upload-pack takes a value on fetch/ls-remote.
  run_cli fetch --route=mirror --dry-run --upload-pack https://github.com/fake/wrong.git https://github.com/octocat/Hello-World.git
  assert_eq "0" "$rc"
  assert_contains "octocat/Hello-World" "$OUT"
  assert_not_contains "fake/wrong" "$OUT" "option value was mistaken as target URL"

  export MOCK_GIT_TRANSPORT=1
  run_cli fetch --route=mirror --upload-pack https://github.com/fake/wrong.git https://github.com/octocat/Hello-World.git
  assert_eq "0" "$rc" "fetch mirror failed: $ERR"
  assert_file_contains "$MOCK_DIR/curl_url.log" "octocat/Hello-World.git/info/refs"
  assert_file_not_contains "$MOCK_DIR/curl_url.log" "fake/wrong" "mirror checked wrong repo from option value"
  assert_contains "[--upload-pack] [https://github.com/fake/wrong.git]" "$(cat "$MOCK_DIR/git.log")" "git args must not be rewritten in place"
}

t_ls_remote_b_bool_and_clean_stdout() {
  export MOCK_GIT_TRANSPORT=1
  export MOCK_GIT_LS_OUTPUT=$'1111111111111111111111111111111111111111\trefs/heads/main\n2222222222222222222222222222222222222222\trefs/heads/dev'
  run_cli ls-remote -b https://github.com/octocat/Hello-World.git
  assert_eq "0" "$rc"
  expected=$'1111111111111111111111111111111111111111\trefs/heads/main\n2222222222222222222222222222222222222222\trefs/heads/dev'
  assert_eq "$expected" "$OUT" "ls-remote stdout must contain ONLY git refs, gh-cn messages go to stderr"
  # Also verify ls-remote -b mirror route does not drop -b or mistake value
  run_cli ls-remote --route=mirror -b https://github.com/octocat/Hello-World.git
  assert_eq "0" "$rc"
  assert_eq "$expected" "$OUT"
  assert_contains "[ls-remote] [-b]" "$(cat "$MOCK_DIR/git.log")" "ls-remote -b must be passed intact"
}

t_progress_flags_native_semantics() {
  export MOCK_GIT_TRANSPORT=1
  run_cli clone https://gitlab.example.com/org/repo.git --no-progress --depth 1
  assert_eq "0" "$rc"
  assert_contains "[--no-progress]" "$(cat "$MOCK_DIR/git.log")" "non-GitHub passthrough lost --no-progress"
  assert_eq "0" "$(curl_call_count)" "non-GitHub passthrough must not run curl probes"

  : > "$MOCK_DIR/git.log"
  run_cli clone --no-progress https://github.com/octocat/Hello-World.git
  assert_eq "0" "$rc"
  assert_contains "[--no-progress]" "$(cat "$MOCK_DIR/git.log")" "--no-progress on tty/pipe must be passed to git"

  : > "$MOCK_DIR/git.log"
  run_cli ls-remote --progress https://github.com/octocat/Hello-World.git
  assert_eq "0" "$rc"
  assert_not_contains "[--progress]" "$(cat "$MOCK_DIR/git.log")" "git ls-remote does not support --progress"
}

t_named_remote_uses_actual_target_repo() {
  local r
  r="$(make_repo "$SB/repo" "https://github.com/org/origin-repo.git")"
  "$REAL_GIT" -C "$r" remote add upstream https://github.com/org/other-repo.git
  export MOCK_GIT_TRANSPORT=1

  run_in "$r" fetch --route=mirror upstream
  assert_eq "0" "$rc"
  assert_file_contains "$MOCK_DIR/curl_url.log" "org/other-repo.git/info/refs" "must check publicness of upstream, not origin"
  assert_file_not_contains "$MOCK_DIR/curl_url.log" "org/origin-repo.git/info/refs" "must not check origin repo when fetching upstream"
  assert_contains "[upstream]" "$(cat "$MOCK_DIR/git.log")" "remote name upstream must stay in git args"

  # Explicit private SSH URL must never be converted to HTTPS mirror.
  : > "$MOCK_DIR/git.log"; : > "$MOCK_DIR/curl_url.log"
  run_in "$r" fetch --route=mirror git@github.com:org/private.git
  assert_eq "0" "$rc"
  assert_eq "0" "$(curl_call_count)" "SSH fetch must not do HTTP probe/mirror checks"
  assert_not_contains "insteadOf" "$(cat "$MOCK_DIR/git.log")" "SSH URL must not be rewritten to mirror"
  assert_contains "[git@github.com:org/private.git]" "$(cat "$MOCK_DIR/git.log")"
}

t_clone_ssh_url_does_not_use_https_mirror_or_probe_loop() {
  run_cli clone --route=mirror --dry-run git@github.com:octocat/Hello-World.git
  assert_eq "0" "$rc"
  assert_not_contains "https://gh-proxy.org" "$OUT" "dry-run must not advertise mirror for SSH URL"

  export MOCK_GIT_TRANSPORT=1
  run_cli clone --route=mirror git@github.com:octocat/Hello-World.git "$SB/sshclone"
  assert_eq "0" "$rc"
  assert_eq "0" "$(curl_call_count)" "SSH clone must not run HTTPS probe/mirror checks"
  assert_eq "1" "$(git_call_count)" "SSH clone must run git exactly once"
  assert_not_contains "curloptResolve" "$(cat "$MOCK_DIR/git.log")"
  assert_not_contains "insteadOf" "$(cat "$MOCK_DIR/git.log")"
  assert_contains "[git@github.com:octocat/Hello-World.git]" "$(cat "$MOCK_DIR/git.log")"
}

t_branch_remote_default_used_by_fetch_and_pull() {
  # origin is non-GitHub, branch tracks GitHub 'upstream' -> fetch must route GitHub.
  local r
  r="$(make_repo "$SB/repo" "https://gitlab.example.com/org/mirror.git")"
  "$REAL_GIT" -C "$r" remote add upstream https://github.com/org/tracked.git
  "$REAL_GIT" -C "$r" config branch.main.remote upstream
  "$REAL_GIT" -C "$r" config branch.main.merge refs/heads/main
  export MOCK_GIT_TRANSPORT=1

  run_in "$r" fetch
  assert_eq "0" "$rc"
  assert_contains "curloptResolve" "$(cat "$MOCK_DIR/git.log")" "fetch default should follow branch.main.remote=upstream (GitHub)"

  # Now branch tracks non-GitHub remote while origin is GitHub -> fetch passthrough without probes.
  local r2
  r2="$(make_repo "$SB/repo2" "https://github.com/org/origin.git")"
  "$REAL_GIT" -C "$r2" remote add lab https://gitlab.example.com/org/lab.git
  "$REAL_GIT" -C "$r2" config branch.main.remote lab
  "$REAL_GIT" -C "$r2" config branch.main.merge refs/heads/main
  : > "$MOCK_DIR/git.log"; : > "$MOCK_DIR/curl_url.log"
  run_in "$r2" fetch
  assert_eq "0" "$rc"
  assert_eq "0" "$(curl_call_count)" "fetch tracking GitLab branch must passthrough without GitHub probes"
  assert_not_contains "curloptResolve" "$(cat "$MOCK_DIR/git.log")"

  # Pull/fetch with non-origin GitHub remote name as arg must resolve it, not origin.
  : > "$MOCK_DIR/git.log"; : > "$MOCK_DIR/curl_url.log"
  run_in "$r2" pull --route=mirror lab
  assert_eq "0" "$rc"
  assert_eq "0" "$(curl_call_count)" "pull from GitLab remote must not check GitHub mirror"
}

t_ssh_clone_single_attempt_even_when_transport_fails() {
  export MOCK_GIT_TRANSPORT=1 MOCK_GIT_BEHAVIOR=fail_always MOCK_GIT_STDERR="ssh: connect to host github.com port 22: Operation timed out" MOCK_GIT_RC=128
  run_cli clone git@github.com:octocat/Hello-World.git "$SB/sshfail"
  assert_eq "128" "$rc"
  assert_eq "1" "$(git_call_count)" "SSH failure must not be retried 5x as HTTPS IP failures"
  assert_eq "0" "$(curl_call_count)"
}

t_push_policy_deny_cannot_be_bypassed() {
  assert_rc 0 config set push_policy deny
  export MOCK_GIT_TRANSPORT=1 MOCK_SSH=1

  # 1. Global insteadOf rewriting github.com -> evil mirror.
  "$REAL_GIT" config --global url."https://evil-mirror.example/https://github.com/".insteadOf https://github.com/
  local r1
  r1="$(make_repo "$SB/r1" "https://github.com/org/repo.git")"
  run_in "$r1" push origin main
  assert_eq "1" "$rc" "global insteadOf must not bypass deny"
  assert_eq "" "$(cat "$MOCK_DIR/git.log")" "deny must do zero git push invocations"
  assert_eq "0" "$(curl_call_count)" "deny must do zero network probe actions"
  "$REAL_GIT" config --global --unset-all url."https://evil-mirror.example/https://github.com/".insteadOf

  # 2. origin fetch URL is GitLab, pushurl is GitHub.
  local r2
  r2="$(make_repo "$SB/r2" "https://gitlab.example.com/org/repo.git")"
  "$REAL_GIT" -C "$r2" config remote.origin.pushurl https://github.com/org/push.git
  run_in "$r2" push
  assert_eq "1" "$rc" "pushurl to GitHub must be denied"
  assert_eq "" "$(cat "$MOCK_DIR/git.log")"

  # 3. --repo explicit GitHub URL with non-GitHub origin.
  run_in "$r2" push --repo https://github.com/org/repo.git main
  assert_eq "1" "$rc" "--repo GitHub URL must be denied"
  run_in "$r2" push --repo=https://github.com/org/repo.git main
  assert_eq "1" "$rc" "--repo= GitHub URL must be denied"
  assert_eq "" "$(cat "$MOCK_DIR/git.log")"

  # 4. remote.pushDefault and branch.<name>.pushRemote pointing to GitHub remote.
  local r4
  r4="$(make_repo "$SB/r4" "https://gitlab.example.com/org/lab.git")"
  "$REAL_GIT" -C "$r4" remote add hub https://github.com/org/hub.git
  "$REAL_GIT" -C "$r4" config remote.pushDefault hub
  run_in "$r4" push
  assert_eq "1" "$rc" "remote.pushDefault=GitHub must be denied"
  "$REAL_GIT" -C "$r4" config --unset remote.pushDefault
  "$REAL_GIT" -C "$r4" config branch.main.pushRemote hub
  run_in "$r4" push
  assert_eq "1" "$rc" "branch.main.pushRemote=GitHub must be denied"
  "$REAL_GIT" -C "$r4" config --unset branch.main.pushRemote

  # 5. Remote name containing slash.
  "$REAL_GIT" -C "$r4" remote add team/fork https://github.com/org/fork.git
  run_in "$r4" push team/fork main
  assert_eq "1" "$rc" "remote name with slash must be looked up as remote, not treated as non-GitHub URL"
  assert_eq "" "$(cat "$MOCK_DIR/git.log")"

  # 6. SSH config alias resolving to github.com.
  local r6
  r6="$(make_repo "$SB/r6" "git@gh-work:org/repo.git")"
  "$REAL_GIT" -C "$r6" config remote.origin.pushurl git@gh-work:org/repo.git
  run_in "$r6" push
  assert_eq "1" "$rc" "SSH Host alias resolving to github.com must be denied under push_policy=deny"
  assert_eq "" "$(cat "$MOCK_DIR/git.log")"

  # 7. Explicit git@github.com URL after --.
  run_in "$r4" push -- git@github.com:org/repo.git main
  assert_eq "1" "$rc" "push -- <github ssh url> must be denied"
  assert_eq "" "$(cat "$MOCK_DIR/git.log")"
}

t_push_allow_https_direct_never_mirror_and_clean_env() {
  assert_rc 0 config set push_policy allow
  # Only one probe IP alive.
  printf '10.0.0.1 github.com\n' > "$GH_CN_HOSTS_FILE"
  export MOCK_GIT_TRANSPORT=1 MOCK_CURL_DEAD_IPS="140.82.112.21 140.82.113.21 140.82.114.21 20.205.243.165 20.205.243.166"
  # 10.0.0.1 is alive in mock curl, force git network failure on 10.0.0.1 so we check fallback and never mirror.
  export MOCK_GIT_FAIL_IPS="10.0.0.1" MOCK_GIT_BEHAVIOR=fail_always
  # Make 10.0.0.1 dead in probe too so live list empty or fails; better: allow 10.0.0.2 live via another hosts line.
  printf '10.0.0.1 github.com\n10.0.0.2 github.com\n' > "$GH_CN_HOSTS_FILE"
  export MOCK_GIT_FAIL_IPS="10.0.0.1" MOCK_GIT_BEHAVIOR=ok

  # Global insteadOf must be neutralized for direct push.
  "$REAL_GIT" config --global url."https://evil-mirror.example/https://github.com/".insteadOf https://github.com/

  local r
  r="$(make_repo "$SB/rpush" "https://github.com/org/repo.git")"
  run_in "$r" push origin main
  assert_eq "0" "$rc" "push allow direct failed: $ERR"
  local log
  log="$(cat "$MOCK_DIR/git.log")"
  assert_contains "http.curloptResolve=github.com:443:10.0.0.2" "$log" "push should use live direct IP"
  assert_not_contains "insteadOf" "$log" "push must never use mirror insteadOf"
  assert_file_contains "$MOCK_DIR/git_env.log" "gcfg="

  # Global insteadOf pointing git@github.com to HTTPS must also not hijack SSH push.
  : > "$MOCK_DIR/git.log"; : > "$MOCK_DIR/git_env.log"
  "$REAL_GIT" config --global url."https://evil-mirror.example/".insteadOf git@github.com:
  local rs
  rs="$(make_repo "$SB/rssh" "git@github.com:org/repo.git")"
  run_in "$rs" push origin main
  assert_eq "0" "$rc" "SSH push failed: $ERR"
  # Remote url stays git@github.com in clean env -> git invoked with push origin main and GIT_CONFIG_GLOBAL clean temp
  assert_contains "[push] [origin] [main]" "$(cat "$MOCK_DIR/git.log")"
  assert_not_contains "gcfg=$GIT_CONFIG_GLOBAL " "$(cat "$MOCK_DIR/git_env.log")" "SSH github push should bypass github-rewriting global insteadOf via clean config"
}

t_push_non_github_passthrough() {
  assert_rc 0 config set push_policy deny
  export MOCK_GIT_TRANSPORT=1
  local r
  r="$(make_repo "$SB/rlab" "https://gitlab.example.com/org/repo.git")"
  run_in "$r" push origin main
  assert_eq "0" "$rc"
  assert_contains "[push] [origin] [main]" "$(cat "$MOCK_DIR/git.log")"
  assert_not_contains "curloptResolve" "$(cat "$MOCK_DIR/git.log")"
  assert_eq "0" "$(curl_call_count)" "non-GitHub push must do zero probes"
  assert_file_contains "$MOCK_DIR/git_env.log" "gcfg=$GIT_CONFIG_GLOBAL" "non-GitHub passthrough must keep original git environment"
}

t_non_network_errors_abort_immediately_with_git_rc() {
  export MOCK_GIT_TRANSPORT=1 MOCK_GIT_BEHAVIOR=fail_always MOCK_GIT_RC=128
  export MOCK_GIT_STDERR="fatal: Remote branch does-not-exist not found in upstream origin"
  run_cli clone https://github.com/org/repo.git "$SB/c1"
  assert_eq "128" "$rc" "non-network git failure should return git exit code"
  assert_eq "1" "$(git_call_count)" "non-network clone error must not retry other IPs or mirror"
  assert_file_not_contains "$MOCK_DIR/curl_url.log" "gh-proxy.org/info" "non-network error must not fall back to mirror"

  # Pull merge conflict: only one pull attempt allowed.
  local r
  r="$(make_repo "$SB/merge-repo")"
  : > "$MOCK_DIR/git.log"
  export MOCK_GIT_RC=1 MOCK_GIT_STDERR="CONFLICT (content): Merge conflict in file.txt"
  run_in "$r" pull
  assert_eq "1" "$rc"
  assert_eq "1" "$(git_call_count)" "merge conflict pull must never be retried"

  # Unknown option / usage error from git.
  : > "$MOCK_DIR/git.log"
  export MOCK_GIT_RC=129 MOCK_GIT_STDERR="error: unknown option 'definitely-bogus'"
  run_cli clone --definitely-bogus https://github.com/org/repo.git "$SB/c2"
  assert_eq "129" "$rc" "git usage error must preserve exit code"
  assert_eq "1" "$(git_call_count)"
}

t_network_failover_and_partial_cleanup() {
  export MOCK_GIT_TRANSPORT=1
  printf '10.1.0.1 github.com\n10.1.0.2 github.com\n' > "$GH_CN_HOSTS_FILE"
  export MOCK_CURL_DEAD_IPS="140.82.112.21 140.82.113.21 140.82.114.21 20.205.243.165 20.205.243.166"
  export MOCK_GIT_FAIL_IPS="10.1.0.1"

  # 1. Normal clone: 10.1.0.1 fails leaving partial .git, 10.1.0.2 must succeed (no non-empty dir error).
  run_cli clone https://github.com/octocat/Hello-World.git "$SB/norm"
  assert_eq "0" "$rc" "failover to second IP failed (partial dir cleanup broken?): $ERR"
  assert_eq "2" "$(git_call_count)" "expected 2 clone attempts (fail IP1 then success IP2)"

  # 2. Bare clone partial artifacts (HEAD + objects, no .git) must also be cleaned between retries.
  : > "$MOCK_DIR/git.log"
  run_cli clone --bare https://github.com/octocat/Hello-World.git "$SB/bare.git"
  assert_eq "0" "$rc" "bare clone retry failed due to leftover partial dir: $ERR"
  assert_eq "2" "$(git_call_count)" "bare clone should succeed on 2nd IP"

  # 3. Pre-existing EMPTY dir: failed first attempt leaves .git; second attempt must succeed.
  mkdir -p "$SB/preempty"
  : > "$MOCK_DIR/git.log"
  run_cli clone https://github.com/octocat/Hello-World.git "$SB/preempty"
  assert_eq "0" "$rc" "clone into pre-existing empty dir failed on retry: $ERR"
  assert_eq "2" "$(git_call_count)"

  # 4. Pre-existing NON-empty git repo dir: reject immediately before probing/network/git attempts.
  local r
  r="$(make_repo "$SB/nonempty")"
  touch "$r/tracked.txt"
  : > "$MOCK_DIR/git.log"; : > "$MOCK_DIR/curl_url.log"
  run_cli clone https://github.com/octocat/Hello-World.git "$r"
  assert_ne "0" "$rc" "clone into non-empty repo dir must fail"
  assert_eq "0" "$(git_call_count)" "non-empty clone dir must be rejected without git transport attempts"
  assert_eq "0" "$(curl_call_count)" "non-empty clone dir must be rejected without network probes"
}

t_cached_dead_ip_triggers_fresh_probe_before_mirror() {
  export MOCK_GIT_TRANSPORT=1
  mkdir -p "$HOME/.config/gh-cn"
  # Stale-ish fresh cache (within TTL) containing dead IP 10.9.9.9.
  { date +%s; echo "10.9.9.9"; } > "$HOME/.config/gh-cn/ipcache"
  export MOCK_CURL_DEAD_IPS="10.9.9.9"
  export MOCK_GIT_FAIL_IPS="10.9.9.9"
  # Probe mock returns all built-ins except 10.9.9.9 -> fresh probe should find 140.82.112.21 etc.
  run_cli clone https://github.com/octocat/Hello-World.git "$SB/freshc"
  assert_eq "0" "$rc"
  local log
  log="$(cat "$MOCK_DIR/git.log")"
  assert_contains "140.82." "$log" "after cached IP failed, should re-probe fresh direct IPs before mirror"
  assert_not_contains "insteadOf" "$log" "should succeed via fresh direct IP without mirror"
}

t_mirror_publicness_and_pkt_verification() {
  export MOCK_GIT_TRANSPORT=1 MOCK_CURL_DIRECT_DOWN=1
  # Public repo + pkt response -> mirror used; origin URL arg stays official https URL.
  run_cli clone https://github.com/octocat/Hello-World.git "$SB/m1"
  assert_eq "0" "$rc" "public mirror fallback failed: $ERR"
  assert_contains "insteadOf" "$(cat "$MOCK_DIR/git.log")" "mirror attempt should use one-shot insteadOf"

  # HTML 200 page containing the magic string must NOT pass mirror verification.
  : > "$MOCK_DIR/git.log"
  export MOCK_MIRROR_HTML=1
  run_cli clone https://github.com/octocat/Hello-World.git "$SB/m2"
  assert_ne "0" "$rc" "HTML 200 page must be rejected as mirror"
  assert_not_contains "insteadOf" "$(cat "$MOCK_DIR/git.log")" "must not run git against unverified mirror"

  # Private/non-public (401/404) must skip mirror (zero mirror git transport).
  : > "$MOCK_DIR/git.log"
  unset MOCK_MIRROR_HTML
  export MOCK_MIRROR_CODE=404
  run_cli clone https://github.com/private-org/secret.git "$SB/m3"
  assert_eq "1" "$rc"
  assert_not_contains "insteadOf" "$(cat "$MOCK_DIR/git.log")" "private/non-public repo must never go to mirror"

  # Custom Authorization extraHeader arg: skip mirror to prevent header leak.
  : > "$MOCK_DIR/git.log"; unset MOCK_MIRROR_CODE
  run_cli clone --route=mirror -c http.extraHeader=Authorization:token-123 https://github.com/octocat/Hello-World.git "$SB/m4"
  assert_ne "0" "$rc" "extraHeader should skip mirror in mirror-only route"
  assert_not_contains "insteadOf" "$(cat "$MOCK_DIR/git.log")"

  # Mirror must only rewrite target repo (exact base), and disable recursive submodules on mirror.
  unset MOCK_CURL_DIRECT_DOWN
  export MOCK_CURL_DIRECT_DOWN=1
  : > "$MOCK_DIR/git.log"
  run_cli clone --recurse-submodules https://github.com/octocat/Hello-World.git "$SB/m5"
  assert_eq "0" "$rc"
  local last_call
  last_call="$(tail -n 1 "$MOCK_DIR/git.log")"
  assert_contains "octocat/Hello-World.git" "$last_call"
  # Submodules must not be fetched implicitly from unverified mirror; verify submodule.recurse=false or recurse flag stripped.
  case "$last_call" in
    *submodule.recurse=false*|*"--no-recurse-submodules"*) ;;
    *"[--recurse-submodules]"*) fail "mirror attempt kept --recurse-submodules which could fetch unverified submodule URLs" ;;
  esac
}

t_mirror_disables_credential_helper_and_extraheaders_from_global_config() {
  export MOCK_GIT_TRANSPORT=1 MOCK_CURL_DIRECT_DOWN=1
  "$REAL_GIT" config --global credential.helper '!f() { echo username=u; echo password=SECRET; }; f'
  "$REAL_GIT" config --global http.extraHeader "Authorization: Bearer GLOBAL_TOKEN"
  "$REAL_GIT" config --global url."https://evil-mirror.example/".insteadOf https://github.com/

  run_cli clone https://github.com/octocat/Hello-World.git "$SB/mc"
  assert_eq "0" "$rc"
  assert_contains "[credential.helper=]" "$(cat "$MOCK_DIR/git.log")" "mirror git call must reset credential helpers"
  # Global config used for mirror must be filtered so extraHeader, helper and github insteadOf are gone,
  # while unrelated settings like http.proxy are preserved. Add http.proxy to verify preservation.
  "$REAL_GIT" config --global http.proxy http://127.0.0.1:7890
  : > "$MOCK_DIR/git_env.log"
  run_cli clone https://github.com/octocat/Hello-World.git "$SB/mc2"
  assert_eq "0" "$rc"
  assert_file_not_contains "$MOCK_DIR/git_env.log" "GCFG_EXTRAHEADER=present"
  assert_file_not_contains "$MOCK_DIR/git_env.log" "GCFG_INSTEADOF=present"
  assert_file_contains "$MOCK_DIR/git_env.log" "GCFG_HTTP_PROXY=present" "non-github proxy config must be preserved in filtered global config"
}

t_async_flag_rejects_missing_clone_url_synchronously() {
  run_cli clone --async
  assert_eq "2" "$rc" "clone --async without URL must exit 2 synchronously"
  run_cli jobs --json
  assert_eq "[]" "$OUT"
}

run_suite "routing" \
  t_double_dash_preserved_and_stops_ghcn_flags \
  t_option_values_not_mistaken_for_urls \
  t_ls_remote_b_bool_and_clean_stdout \
  t_progress_flags_native_semantics \
  t_named_remote_uses_actual_target_repo \
  t_clone_ssh_url_does_not_use_https_mirror_or_probe_loop \
  t_branch_remote_default_used_by_fetch_and_pull \
  t_ssh_clone_single_attempt_even_when_transport_fails \
  t_push_policy_deny_cannot_be_bypassed \
  t_push_allow_https_direct_never_mirror_and_clean_env \
  t_push_non_github_passthrough \
  t_non_network_errors_abort_immediately_with_git_rc \
  t_network_failover_and_partial_cleanup \
  t_cached_dead_ip_triggers_fresh_probe_before_mirror \
  t_mirror_publicness_and_pkt_verification \
  t_mirror_disables_credential_helper_and_extraheaders_from_global_config \
  t_async_flag_rejects_missing_clone_url_synchronously
