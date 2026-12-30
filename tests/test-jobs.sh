#!/usr/bin/env bash
# Async jobs, follow semantics, liveness reconciliation, cancel safety tests.
ROOT_DIR="${ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
source "$ROOT_DIR/tests/helpers.sh"


single_job_id() {
  local f first="" count=0
  for f in "$JOBS_DIR_PATH"/*.state; do
    [ -e "$f" ] || continue
    count=$((count + 1))
    first="${f##*/}"; first="${first%.state}"
  done
  printf '%s' "$first"
}

job_state_val() {
  local f="$JOBS_DIR_PATH/$1.state" line v="" k="$2"
  [ -f "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "$k="*) v="${line#*=}" ;; esac
  done < "$f"
  printf '%s' "$v"
}

t_async_python_fallback_without_setsid() {
  local JOBS_DIR_PATH="$HOME/.config/gh-cn/jobs"
  # Stock macOS has no setsid; must work via python3 execvp (not execv which cannot find "bash").
  export PATH
  PATH="$(make_path_without setsid)"
  export MOCK_GIT_TRANSPORT=1
  run_cli clone --async --depth 1 https://github.com/octocat/Hello-World.git "$SB/pyjob"
  assert_eq "0" "$rc" "start_async failed: $ERR"
  local id
  id="$(single_job_id)"
  [ -n "$id" ] || fail "no job state file created"
  run_cli_bounded 8 job "$id" --follow
  assert_ne "124" "$rc" "job --follow timed out on python fallback async job"
  assert_eq "0" "$rc" "async job via python setsid fallback should succeed: $OUT $ERR"
  assert_eq "done" "$(job_state_val "$id" state)"
  assert_file_contains "$JOBS_DIR_PATH/$id.log" "完成" "job log should capture routed operation output"
}

t_async_failed_job_follow_exit_code_and_full_log() {
  local JOBS_DIR_PATH="$HOME/.config/gh-cn/jobs"
  export MOCK_GIT_TRANSPORT=1 MOCK_GIT_BEHAVIOR=fail_always MOCK_GIT_RC=128
  export MOCK_GIT_STDERR="fatal: tail error line must be visible"
  run_cli clone --async https://github.com/org/repo.git "$SB/fjob"
  assert_eq "0" "$rc"
  local id
  id="$(single_job_id)"
  run_cli_bounded 8 job "$id" --follow
  assert_ne "124" "$rc" "follow hung on failed job"
  assert_eq "1" "$rc" "job --follow must exit 1 when task failed"
  assert_contains "fatal: tail error line must be visible" "$OUT" "follow dropped trailing log output"
  assert_eq "failed" "$(job_state_val "$id" state)"

  run_cli job "$id" --json
  assert_eq "0" "$rc" "job <id> --json rc"
  printf '%s' "$OUT" > "$SB/job.json"
  valid_json_file "$SB/job.json" || fail "job --json invalid JSON: $OUT"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["state"]=="failed", d; assert d["rc"]==128, d; assert isinstance(d["elapsed"], int), d' "$SB/job.json" || fail "unexpected job json fields: $OUT"
}

t_async_noninteractive_env_and_no_duplicate_args_prefix() {
  local JOBS_DIR_PATH="$HOME/.config/gh-cn/jobs"
  export MOCK_GIT_TRANSPORT=1
  run_cli clone --async https://github.com/org/repo.git "$SB/envjob"
  assert_eq "0" "$rc"
  local id
  id="$(single_job_id)"
  run_cli_bounded 8 job "$id" --follow
  assert_eq "0" "$rc"
  assert_file_not_contains "$JOBS_DIR_PATH/$id.state" "args=clone " "state args must not duplicate command prefix"
  assert_file_contains "$MOCK_DIR/git_env.log" "term=0" "async background git must default GIT_TERMINAL_PROMPT=0 to avoid tty hang"
}

t_cancel_kills_child_process_group() {
  local JOBS_DIR_PATH="$HOME/.config/gh-cn/jobs"
  export MOCK_GIT_TRANSPORT=1 MOCK_GIT_SLEEP=15
  run_cli clone --async https://github.com/org/repo.git "$SB/canceljob"
  assert_eq "0" "$rc"
  local id
  id="$(single_job_id)"
  # Wait until mock git child actually starts and records its PID.
  wait_for_file_pattern "$MOCK_DIR/transport_pids" "[0-9]" 80 || fail "mock git transport child never started"
  local gpid
  gpid="$(tail -n 1 "$MOCK_DIR/transport_pids")"
  run_cli_bounded 5 job cancel "$id"
  assert_eq "0" "$rc" "job cancel failed: $ERR"
  assert_eq "cancelled" "$(job_state_val "$id" state)"
  # Git child process must not survive cancellation.
  local i=0 alive=1
  while [ "$i" -lt 20 ]; do
    if ! kill -0 "$gpid" 2>/dev/null; then alive=0; break; fi
    sleep 0.1; i=$((i + 1))
  done
  [ "$alive" = "0" ] || fail "git child process $gpid survived job cancel (orphan process)"
  run_cli_bounded 5 job "$id" --follow
  assert_eq "1" "$rc" "cancelled job follow must exit 1"
}

t_stale_running_jobs_reconciled_and_follow_exits() {
  local JOBS_DIR_PATH="$HOME/.config/gh-cn/jobs"
  mkdir -p "$JOBS_DIR_PATH"
  local now
  now="$(date +%s)"
  # Dead PID (spawn & reap quickly so PID is unused).
  sleep 0.01 & local deadp=$!
  wait "$deadp" 2>/dev/null || true
  printf 'state=running\nop=clone\nargs=x\nstart=%s\n' "$now" > "$JOBS_DIR_PATH/j700001.state"
  printf '%s\n' "$deadp" > "$JOBS_DIR_PATH/j700001.pid"

  # Old state with no pid file at all (> grace window).
  printf 'state=running\nop=clone\nargs=y\nstart=%s\n' "$((now - 60))" > "$JOBS_DIR_PATH/j700002.state"

  # Young state just created without pid yet -> still within startup grace, do not mark failed.
  printf 'state=running\nop=clone\nargs=z\nstart=%s\n' "$now" > "$JOBS_DIR_PATH/j700003.state"

  run_cli status --json
  printf '%s' "$OUT" > "$SB/status.json"
  valid_json_file "$SB/status.json"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["jobs"]==1, d' "$SB/status.json" || fail "status running count should only count live job: $OUT"

  run_cli_bounded 4 job j700001 --follow
  assert_eq "1" "$rc" "dead-pid running job must reconcile to failed and follow exit 1 (rc=$rc)"
  assert_eq "failed" "$(job_state_val j700001 state)"

  run_cli jobs --json
  assert_eq "0" "$rc"
  printf '%s' "$OUT" > "$SB/jobs.json"
  valid_json_file "$SB/jobs.json"
  assert_eq "failed" "$(job_state_val j700002 state)"
}

t_job_id_path_traversal_rejected() {
  local JOBS_DIR_PATH="$HOME/.config/gh-cn/jobs"
  export MOCK_GIT_TRANSPORT=1
  mkdir -p "$JOBS_DIR_PATH"
  local spid
  spid="$(spawn_sleep 300)"
  printf 'state=running\nop=clone\nargs=outside\nstart=100\n' > "$HOME/.config/victim.state"
  printf '%s\n' "$spid" > "$HOME/.config/victim.pid"

  run_cli job cancel ../../victim
  assert_ne "0" "$rc" "path traversal in job cancel must fail"
  kill -0 "$spid" 2>/dev/null || fail "SECURITY: path traversal killed external process $spid"
  assert_file_contains "$HOME/.config/victim.state" "state=running" "external victim.state must not be modified"

  run_cli job 'j../../../etc/passwd'
  assert_ne "0" "$rc"
  run_cli job -- ../../victim
  assert_ne "0" "$rc" "job id after -- must also be validated"

  # Internal __run must not accept traversal ids or overwrite outside jobs dir.
  run_cli __run ../../pwn clone -- https://github.com/org/repo.git
  assert_ne "0" "$rc" "__run with traversal id must be rejected"
  [ ! -e "$HOME/.config/pwn.state" ] || fail "__run wrote state outside jobs dir"
}

t_cancel_pid_reuse_does_not_kill_innocent_process() {
  local JOBS_DIR_PATH="$HOME/.config/gh-cn/jobs"
  mkdir -p "$JOBS_DIR_PATH"
  local spid now
  spid="$(spawn_sleep 300)"
  now="$(date +%s)"
  printf 'state=running\nop=clone\nargs=x\nstart=%s\n' "$now" > "$JOBS_DIR_PATH/j555555.state"
  printf '%s\n' "$spid" > "$JOBS_DIR_PATH/j555555.pid"

  run_cli_bounded 5 job cancel j555555
  kill -0 "$spid" 2>/dev/null || fail "SAFETY: cancel killed unrelated PID-reused process $spid"
  assert_ne "running" "$(job_state_val j555555 state)" "stale job with reused PID should not stay running"
}

t_concurrent_async_unique_job_ids() {
  local JOBS_DIR_PATH="$HOME/.config/gh-cn/jobs"
  export MOCK_GIT_TRANSPORT=1
  local pids="" i
  for i in 1 2 3 4 5 6 7 8 9 10; do
    "$BASH_BIN" "$SCRIPT" clone --async --dry-run https://github.com/octocat/Hello-World.git > "$SB/start.$i.out" 2>&1 &
    pids="$pids $!"
  done
  for p in $pids; do wait "$p" 2>/dev/null || true; done
  local count
  count="$(ls -1 "$JOBS_DIR_PATH"/*.state 2>/dev/null | wc -l | tr -d ' ')"
  assert_eq "10" "$count" "10 concurrent async jobs must get 10 unique state files, got $count (also check starts: $(cat "$SB"/start.*.out | head -n 4))"

  local i=0 running=10 f st
  while [ "$i" -lt 60 ] && [ "$running" -gt 0 ]; do
    running=0
    for f in "$JOBS_DIR_PATH"/*.state; do
      st="$(sed -n 's/^state=//p' "$f" | tail -n 1)"
      [ "$st" = "running" ] && running=$((running + 1))
    done
    [ "$running" -eq 0 ] && break
    sleep 0.1; i=$((i + 1))
  done
  assert_eq "0" "$running" "some concurrent async jobs never finished (stuck running): $(cat "$JOBS_DIR_PATH"/*.state)"
}

t_jobs_json_listing_stable() {
  local JOBS_DIR_PATH="$HOME/.config/gh-cn/jobs"
  run_cli jobs --json
  assert_eq "0" "$rc"
  assert_eq "[]" "$OUT"
  export MOCK_GIT_TRANSPORT=1 MOCK_GIT_BEHAVIOR=fail_always MOCK_GIT_RC=7 MOCK_GIT_STDERR="fatal: unable to access 'https://github.com/': Connection timed out"
  local r="$SB/pr"
  "$REAL_GIT" init -q "$r"
  "$REAL_GIT" -C "$r" remote add origin https://github.com/org/repo.git
  run_in "$r" push --async origin main
  assert_eq "0" "$rc"
  local id
  id="$(single_job_id)"
  run_cli_bounded 8 job "$id" --follow
  assert_eq "1" "$rc" "push failed async must follow exit 1"
  assert_eq "failed" "$(job_state_val "$id" state)"
  run_cli job "$id" --json
  printf '%s' "$OUT" > "$SB/j1.json"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["rc"]==7, d' "$SB/j1.json" || fail "expected recorded exit code 7: $OUT"
  run_cli jobs --json
  printf '%s' "$OUT" > "$SB/j.json"
  valid_json_file "$SB/j.json"
}

run_suite "jobs" \
  t_async_python_fallback_without_setsid \
  t_async_failed_job_follow_exit_code_and_full_log \
  t_async_noninteractive_env_and_no_duplicate_args_prefix \
  t_cancel_kills_child_process_group \
  t_stale_running_jobs_reconciled_and_follow_exits \
  t_job_id_path_traversal_rejected \
  t_cancel_pid_reuse_does_not_kill_innocent_process \
  t_concurrent_async_unique_job_ids \
  t_jobs_json_listing_stable
