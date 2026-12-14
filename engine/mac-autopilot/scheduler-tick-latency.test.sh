#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"

fail() { printf 'scheduler-tick-latency.test.sh: %s\n' "$*" >&2; exit 1; }

fixture="$test_env_root/tick-latency"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$fixture/sessions"
jq '.max_workers=20 | .implement_cap=20 | .auto_merge=false | .release_train.enabled=false
  | .issue_intake={enabled:true,max_upstream:100,max_ready:300,labels:[],product_labels:["ready-for-agent"],ready_buffer:100,remote_reads_per_tick:3}' \
  "$script_dir/config.template.json" > "$fixture/supervisor/autopi/config.json"
printf '{"units":[]}\n' > "$fixture/supervisor/autopi/units.json"
printf '{"workers":[]}\n' > "$fixture/supervisor/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export GH_TEST_CALLS="$fixture/gh-calls" GH_TEST_LOCKS="$fixture/gh-locks" GH_TEST_COUNT=12
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

ROOT="$fixture/repo"; SUP="$fixture/supervisor"; A="$fixture/supervisor/autopi"
UNITS="$A/units.json"; WORKERS="$A/workers.json"; LOG="$A/scheduler.log"
STAMP=tick-latency-test; NOW_EPOCH="$(date +%s)"; MAX=20; IMPLEMENT_CAP=20
INTAKE_CREATED_AT="$(date -u -d "@$((NOW_EPOCH - 60))" +%Y-%m-%dT%H:%M:%SZ)"
ISSUE_INTAKE_REMOTE_READ_CAP=3
SCHED_LOCK="$A/.scheduler.lock"; SCHED_LOCK_HELD=false
TICK_PRS='[]'; HANDOFF_PR_CENSUS='[]'; HANDOFF_CENSUS_PARTIAL=0
TICK_HOTFIX_ISSUES_LOADED=false; TICK_HOTFIX_ISSUES='[]'
TICK_INTAKE_READS_FILE="$A/intake-reads.test"; printf '0\n' > "$TICK_INTAKE_READS_FILE"
: > "$LOG"; : > "$GH_TEST_CALLS"; : > "$GH_TEST_LOCKS"

gh() {
  printf '%s\n' "$*" >> "$GH_TEST_CALLS"
  if [[ -e "$SCHED_LOCK" ]]; then printf 'locked\n' >> "$GH_TEST_LOCKS"; else printf 'unlocked\n' >> "$GH_TEST_LOCKS"; fi
  if [[ "$1 $2" == 'api graphql' ]]; then
    local context='{}' n
    while IFS= read -r n; do
      [[ "$n" =~ ^[1-9][0-9]*$ ]] || continue
      context="$(jq -cn --argjson context "$context" --argjson n "$n" '$context + {("i" + ($n | tostring)):{number:$n,blockedBy:{nodes:[]},subIssues:{totalCount:0,nodes:[]},subIssuesSummary:{total:0,completed:0}}}')"
    done < <(grep -oE 'issue\(number: [0-9]+\)' <<<"$*" | grep -oE '[0-9]+')
    jq -cn --argjson context "$context" '{data:{repository:$context}}'
  elif [[ "$1" == api && "$2" == repos/*/issues\?* ]]; then
    if [[ "$2" == *'labels=hotfix'* ]]; then
      printf '[]\n'
    elif [[ "$2" == *'labels=ready-for-agent'* ]]; then
      jq -cn --argjson n "$GH_TEST_COUNT" --arg at "$INTAKE_CREATED_AT" '[range(1; $n+1) as $i | {number:(7000+$i),title:("candidate "+($i|tostring)),body:"",state:"open",created_at:$at,updated_at:$at,labels:[{name:"ready-for-agent"}],user:{login:"fixture"}}]'
    else
      printf 'unexpected issue-list query: %s\n' "$*" >&2; return 97
    fi
  else
    printf 'unexpected gh query: %s\n' "$*" >&2; return 97
  fi
}
live_workers() { printf '0\n'; }
intake_footprint_snapshot() { printf '[]\n'; }
scheduler_footprint() { printf '[]\n'; }
active_footprint_conflict() { printf '\n'; }
intake_merged_refs_pr_for_issue() { return 1; }
intake_author_gate() { return 0; } # the author gate has its own test (intake-author.test.sh)

failures=()

aged_pr_reservation_batch_case() (
  local batch="$fixture/aged-pr-reservation-batch" log
  rm -rf -- "$batch"
  mkdir -p "$batch/.aged-pr-reservations"
  A="$batch"; log="$batch/recovered"
  AGED_PR_RESERVATION_BATCH_SIZE=2
  aged_pr_resume() { printf '%s\n' "${1##*/}" >> "$log"; command unlink "$1"; }

  aged_pr_recover
  [[ ! -e "$A/.aged-pr-reservations.cursor" ]] || return 1
  grep -q '^processed=0 deferred=0$' "$A/aged-pr-reservations.count" || return 1

  printf '%s\n' '{"pr":2}' > "$A/.aged-pr-reservations/pr-2.json"
  printf '%s\n' '{"pr":10}' > "$A/.aged-pr-reservations/pr-10.json"
  aged_pr_recover
  [[ "$(cat "$log")" == $'pr-2.json\npr-10.json' ]] || return 1
  [[ ! -e "$A/.aged-pr-reservations.cursor" ]] || return 1
  grep -q '^processed=2 deferred=0$' "$A/aged-pr-reservations.count" || return 1

  printf '%s\n' '{"pr":20}' > "$A/.aged-pr-reservations/pr-20.json"
  printf '%s\n' '{"pr":30}' > "$A/.aged-pr-reservations/pr-30.json"
  printf '%s\n' '{"pr":40}' > "$A/.aged-pr-reservations/pr-40.json"
  aged_pr_recover
  [[ "$(cat "$A/.aged-pr-reservations.cursor")" == 30 ]] || return 1
  grep -q '^processed=2 deferred=1$' "$A/aged-pr-reservations.count" || return 1
  aged_pr_recover
  [[ "$(cat "$log")" == $'pr-2.json\npr-10.json\npr-20.json\npr-30.json\npr-40.json' ]] || return 1
  [[ ! -e "$A/.aged-pr-reservations.cursor" ]] || return 1
  grep -q '^processed=1 deferred=0$' "$A/aged-pr-reservations.count" || return 1
  [[ "$(sort "$log" | uniq -d)" == '' ]]
)
if ! aged_pr_reservation_batch_case; then failures+=('aged PR reservation recovery must process a stable, bounded, resumable batch without duplicates'); fi

# The real lock helper releases the ledger around registration's remote reads.
acquire_scheduler_lock || fail 'could not acquire fixture ledger lock'
phase_yield_lock register_new_issues || fail 'issue intake phase failed'
[[ "$SCHED_LOCK_HELD" == true && -d "$SCHED_LOCK" ]] || fail 'yield helper did not reacquire the ledger lock'

calls="$(wc -l < "$GH_TEST_CALLS" | tr -d ' ')"
(( calls <= ISSUE_INTAKE_REMOTE_READ_CAP )) \
  || failures+=("remote reads exceeded cap $ISSUE_INTAKE_REMOTE_READ_CAP: $calls calls")
[[ "$(jq -r '.units | length' "$UNITS")" == "$GH_TEST_COUNT" ]] \
  || failures+=('bounded census did not preserve all eligible issue registrations')
[[ -z "$(grep -v '^unlocked$' "$GH_TEST_LOCKS" || true)" ]] \
  || failures+=('a remote intake read ran while the ledger lock was held')

tick_body="$(sed -n '/^main() {/,/^}/p' "$script_dir/scheduler.sh")"
# Guard the production call sites as well as the worker: all three heavy steps start detached.
grep -Fq 'start_detached_tick_step register_new_issues' <<<"$tick_body" \
  && grep -Fq 'register_new_issues) tick_step_register_issues' "$script_dir/scheduler.d/tick-steps.sh" \
  || failures+=('full-tick issue registration is not a detached step')
grep -Fq 'start_detached_tick_step release_dependency_blocks' <<<"$tick_body" \
  && grep -Fq 'release_dependency_blocks) phase release_dependency_blocks' "$script_dir/scheduler.d/tick-steps.sh" \
  || failures+=('full-tick dependency release is not a detached step')
# The tick's opening holds the lock; a yield around the census prime let a refill in at tick start, and 9 of 37 such refills were killed.
grep -Fq 'phase tick_prs_prime' <<<"$tick_body" && ! grep -Fq 'phase_yield_lock tick_prs_prime' <<<"$tick_body" \
  || failures+=('the full tick yields the ledger lock at tick start, so a refill can queue behind its opening')
# The closing steps (focus alert, snapshot, views, cleanup) run without the ledger lock: 128s of lock hold there blocked a refill's writes.
[[ "${tick_body%%phase_mark flush_focus_alert*}" == *release_scheduler_lock* ]] \
  || failures+=('the full tick still holds the ledger lock through its closing steps')
grep -Fq 'start_detached_tick_step dispatch_pending' <<<"$tick_body" \
  && grep -Fq 'tick_step_lock_run dispatch_pending' "$script_dir/scheduler.d/dispatch-queue.sh" \
  || failures+=('full-tick dispatch is not detached under its step lock')
grep -Fq 'phase dispatch_pending || rc=$?' "$script_dir/scheduler.d/tick-steps.sh" \
  || failures+=('detached full-tick dispatch must not select refill mode')
grep -Fq 'phase_yield_lock_batch run_refill_intake_dispatch_phases' "$script_dir/scheduler.sh" \
  || failures+=('refill issue registration and dispatch do not yield the ledger lock')
grep -Fq -- '--refill) tick_step_run refill' "$script_dir/scheduler.sh" \
  || failures+=('the scheduled refill does not use its own tick-step lock')

# Exercise the full tick call site. The arbiter probe is another process: it must
# be able to acquire the shared ledger lock while dispatch_supervisor_arbiters runs.
(
  arbiter_tick="$fixture/supervisor-arbiter-yield"
  mkdir -p "$arbiter_tick/repo" "$arbiter_tick/supervisor/autopi/alerts"
  ROOT="$arbiter_tick/repo"; SUP="$arbiter_tick/supervisor"; A="$arbiter_tick/supervisor/autopi"
  UNITS="$A/units.json"; WORKERS="$A/workers.json"; LOG="$A/scheduler.log"
  SCHED_LOCK="$A/.scheduler.lock"; SCHED_LOCK_HELD=false; PAUSE_FILE="$A/PAUSE"
  arbiter_lock_taken="$A/arbiter-lock-taken"
  printf '{"units":[]}\n' > "$UNITS"; printf '{"workers":[]}\n' > "$WORKERS"
  GH_TICK_CALLS_FILE=""; TICK_INTAKE_READS_FILE=""; TICK_PHASES=""; TICK_PHASE_DETAILS=""; TICK_LOCK_WAIT=0
  state_schema_ok() { return 0; }
  tick_gh_calls_begin() { :; }; tick_gh_calls_count() { printf '0\n'; }
  tick_roadmap_cache_begin() { :; }; tick_roadmap_cache_end() { :; }
  harvest_station_fresh() { return 0; }; supervisor_marking_deferred() { return 1; }
  start_detached_tick_step() {
    [[ "$1" == dispatch_supervisor_arbiters ]] || return 0
    ( SCHED_LOCK_HELD=false; tick_step_execute "$1" ) &
    arbiter_step_pid=$!
  }
  paused_midrun() { return 1; }; phase_mark() { :; }; say() { :; }
  git() { return 1; }; update_budget() { return 0; }; record_run_spend() { return 0; }
  live_workers() { printf '0\n'; }; dispatch_skip_summary() { printf '\n'; }
  tick_prs_changed() { :; }; run_issue_intake_phases() { :; }
  ci_station_fresh() { return 0; }; merge_station_fresh() { return 0; }
  for stub in rotate_logs budget_alert_if_needed flush_focus_alert publish_pr_run_snapshot launch_views cleanup_tick; do
    eval "$stub() { :; }"
  done
  phase() {
    if [[ "$1" == dispatch_supervisor_arbiters ]]; then dispatch_supervisor_arbiters; fi
  }
  dispatch_supervisor_arbiters() {
    [[ "$SCHED_LOCK_HELD" == false ]] || fail 'detached arbiter dispatch holds the ledger lock'
    (
      acquire_scheduler_lock_wait 5 || exit 1
      printf 'taken\n' > "$arbiter_lock_taken"
      release_scheduler_lock
    ) &
    arbiter_pid=$!
    wait "$arbiter_pid" || fail 'another process could not take the ledger lock during arbiter dispatch'
    [[ -s "$arbiter_lock_taken" ]] || fail 'arbiter lock probe did not run'
  }
  arbiter_step_pid=''
  main
  [[ -n "$arbiter_step_pid" ]] || fail 'the tick did not launch the detached arbiter'
  wait "$arbiter_step_pid" || fail 'the detached arbiter phase failed'
  [[ -s "$arbiter_lock_taken" ]] || fail 'the detached arbiter phase did not run'
  [[ ! -e "$SCHED_LOCK" ]] || fail 'full tick left its ledger lock held'
)

(
  aged_tick="$fixture/aged-step-lock"
  mkdir -p "$aged_tick/repo" "$aged_tick/supervisor/autopi/alerts"
  ROOT="$aged_tick/repo"; A="$aged_tick/supervisor/autopi"; LOG="$A/scheduler.log"
  SCHED_LOCK="$A/.scheduler.lock"; SCHED_LOCK_HELD=false; PAUSE_FILE="$A/PAUSE"
  state_schema_ok() { return 0; }
  tick_gh_calls_begin() { :; }; tick_roadmap_cache_begin() { :; }
  git() { return 1; }; say() { :; }
  intake_census_prime() { HANDOFF_CENSUS_PARTIAL=0; }
  existing_walked_load() { HANDOFF_WAIT_PRS='[42]'; }
  phase() {
    [[ "$1" == aged_pr_lifecycle && "$SCHED_LOCK_HELD" == true ]] || fail 'aged PR decisions ran without the scheduler lock'
    [[ "$HANDOFF_CENSUS_PARTIAL" == 0 && "$HANDOFF_WAIT_PRS" == '[42]' ]] || fail 'aged PR decisions lost the handoff census'
    : > "$A/aged-phase-ran"
  }
  tick_step_execute aged_pr_lifecycle
  [[ -e "$A/aged-phase-ran" ]] || fail 'the detached aged PR phase did not run'
  [[ "$SCHED_LOCK_HELD" == false ]] || fail 'the detached aged PR phase left the scheduler lock held'
)

# Refill dispatches startable work first, then merges, then takes in issues, and dispatches again only when intake added some.
phase() { order+=("$1"); [[ "$1" != register_new_issues ]] || INTAKE_ADDED=$intake_adds; }
for intake_adds in 0 1; do
  order=(); run_refill_intake_dispatch_phases
  want='dispatch_pending refill_merge_pass register_new_issues'; (( intake_adds == 0 )) || want+=' dispatch_pending'
  [[ "${order[*]}" == "$want" ]] || failures+=("refill phase order with $intake_adds new issues was '${order[*]}', want '$want'")
done

# Late in the refill window the post-intake pass is left to the next refill.
for late in 180 240; do
  SECONDS=$late; order=(); intake_adds=1; run_refill_intake_dispatch_phases
  want='dispatch_pending refill_merge_pass register_new_issues dispatch_pending'; (( late < 240 )) || want='dispatch_pending refill_merge_pass register_new_issues'
  [[ "${order[*]}" == "$want" ]] || failures+=("refill phase order at ${late}s was '${order[*]}', want '$want'")
done
SECONDS=0

# The tick starts detached heavy steps: one slow dispatch must not hold up the
# tick, and the next tick skips that step while its per-step flock is held.
full_tick_starts_detached_steps_without_cgroup_cpu_stat() (
  detached="$fixture/detached-steps"
  mkdir -p "$detached/repo" "$detached/supervisor/autopi/alerts" "$detached/worker"
  ROOT="$detached/repo"; SUP="$detached/supervisor"; A="$detached/supervisor/autopi"
  UNITS="$A/units.json"; WORKERS="$A/workers.json"; LOG="$A/scheduler.log"
  STAMP=detached-step-test; NOW_EPOCH="$(date +%s)"; MAX=20; IMPLEMENT_CAP=20
  SCHED_LOCK="$A/.scheduler.lock"; SCHED_LOCK_HELD=false; PAUSE_FILE="$A/PAUSE"
  printf '{"units":[]}\n' > "$UNITS"; printf '{"workers":[]}\n' > "$WORKERS"
  : > "$LOG"

  cat > "$detached/worker/scheduler.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
source "$TICK_CGROUP_LIBRARY"
source "$TICK_PHASE_LIBRARY"
source "$TICK_STEP_LIBRARY"
tick_step_execute() {
  printf 'start %s\n' "$1" >> "$TICK_STEP_CALLS"
  if [[ "$1" == aged_pr_lifecycle || "$1" == dispatch_pending ]]; then
    until [[ -e "$TICK_STEP_RELEASE" ]]; do sleep 0.05; done
  fi
  printf 'finish %s\n' "$1" >> "$TICK_STEP_CALLS"
}
say() { printf '%s\n' "$*" >> "$LOG"; }
tick_step_run "${2:-}"
SH
  chmod +x "$detached/worker/scheduler.sh"
  HERE="$detached/worker"
  export TICK_STEP_LIBRARY="$script_dir/scheduler.d/tick-steps.sh"
  export TICK_CGROUP_LIBRARY="$script_dir/scheduler.d/cpu-profile.sh"
  export TICK_PHASE_LIBRARY="$script_dir/scheduler.d/health-release.sh"
  export TICK_STEP_CALLS="$detached/worker-calls" LOG
  export TICK_STEP_RELEASE="$detached/release-aged"
  export ZF_SCHED_CGROUP_CPU_STAT="$detached/missing-cgroup/cpu.stat"
  trap ': > "$TICK_STEP_RELEASE"; : "$test_env_root"' EXIT
  : > "$TICK_STEP_CALLS"

  state_schema_ok() { return 0; }
  tick_gh_calls_begin() { :; }; tick_gh_calls_count() { printf '0\n'; }
  tick_roadmap_cache_begin() { :; }; tick_roadmap_cache_end() { :; }
  harvest_station_fresh() { return 0; }; ci_station_fresh() { return 0; }; merge_station_fresh() { return 0; }
  existing_walk_fresh() { return 0; }; intake_census_prime() { :; }; existing_walked_load() { :; }
  supervisor_marking_deferred() { return 1; }; paused_midrun() { return 1; }
  phase() { :; }; phase_mark() { :; }; say() { printf '%s\n' "$*" >> "$LOG"; }
  rotate_logs() { :; }; update_budget() { return 0; }; budget_meter_scan() { :; }; budget_alert_if_needed() { :; }
  git() { return 1; }; live_workers() { printf '0\n'; }; dispatch_skip_summary() { printf '\n'; }
  tick_prs_changed() { :; }
  for stub in coord_reap_expired coord_reconcile_systemd_workers coord_reconcile_scheduler_workers \
      reconcile_size_recuts self_check_harvest precheck_harvest recover_orphans recover_orphan_landing \
      live_event_watch retire_terminal_units stuck_worker_disposition retire_landed_pr_units \
      supersede_resolved_main_red_units mark_supervisor_owned_units release_session_pr_units \
      dispatch_supervisor_arbiters dispatch_prompt_evals migrate_legacy_delivery_lanes register_new_prs \
      reconcile_orphan_prs aged_pr_lifecycle run_release_train stage_slo_watch footprint_hog_alert \
      flush_focus_alert publish_pr_run_snapshot launch_views cleanup_tick tick_prs_prime; do
    eval "$stub() { :; }"
  done

  SECONDS=0; main; first_elapsed=$SECONDS
  (( first_elapsed < 2 )) || fail "tick waited for its detached dispatch step (${first_elapsed}s)"
  for step in aged_pr_lifecycle dispatch_supervisor_arbiters dispatch_pending; do
    for _ in $(seq 100); do
      grep -Fxq "start $step" "$TICK_STEP_CALLS" && break
      sleep 0.05
    done
    grep -Fxq "start $step" "$TICK_STEP_CALLS" || fail "the tick did not start detached $step"
  done
  grep -Fq 'cg_tick=unknown cg_unphased=unknown' "$LOG" || fail 'missing cgroup CPU data was not logged as unavailable'
  start_detached_tick_step refill
  for _ in $(seq 100); do
    grep -Fxq 'finish refill' "$TICK_STEP_CALLS" && break
    sleep 0.05
  done
  grep -Fxq 'finish refill' "$TICK_STEP_CALLS" || fail 'refill did not finish while aged PR lifecycle was running'
  ! grep -Fxq 'finish aged_pr_lifecycle' "$TICK_STEP_CALLS" || fail 'aged PR lifecycle finished before the refill probe'
  for _ in $(seq 100); do
    grep -Fxq 'start dispatch_pending' "$TICK_STEP_CALLS" && break
    sleep 0.05
  done
  grep -Fxq 'start dispatch_pending' "$TICK_STEP_CALLS" || fail 'the detached dispatch worker did not start'

  rm -f "$A/.dispatch-station-epoch"
  SCHED_LOCK_HELD=false
  SECONDS=0; main; second_elapsed=$SECONDS
  (( second_elapsed < 2 )) || fail "second tick waited for its detached dispatch step (${second_elapsed}s)"
  for _ in $(seq 100); do
    grep -Fq 'tick-step skipped step=dispatch_pending' "$LOG" && break
    sleep 0.05
  done
  grep -Fq 'tick-step skipped step=dispatch_pending' "$LOG" || fail 'the second tick did not skip the locked dispatch step'
  for _ in $(seq 100); do
    grep -Fq 'tick-step skipped step=aged_pr_lifecycle' "$LOG" && break
    sleep 0.05
  done
  grep -Fq 'tick-step skipped step=aged_pr_lifecycle' "$LOG" || fail 'the second tick did not skip the locked aged PR step'
  : > "$TICK_STEP_RELEASE"
  for _ in $(seq 150); do
    grep -Fxq 'finish dispatch_pending' "$TICK_STEP_CALLS" && break
    sleep 0.05
  done
  grep -Fxq 'finish dispatch_pending' "$TICK_STEP_CALLS" || fail 'the slow detached dispatch worker did not finish'
)
full_tick_starts_detached_steps_without_cgroup_cpu_stat

# loop.sh: a full tick that finds the scheduler lock held (exit 75) retries after AUTOPI_TICK_LOCK_RETRY_SECONDS, not after a whole tick window.
lr="$test_env_root/loop-lock-retry"; calls="$lr/calls"
rm -rf "$lr"; mkdir -p "$lr/sup/autopi" "$lr/home"; echo '{"tick_seconds":120}' > "$lr/sup/autopi/config.json"
lock_retry_case() { # subshell: the loop's own functions with the tick command and the wait stubbed
  export MAC_AUTOPILOT_SUPERVISOR_DIR="$lr/sup" MAC_AUTOPILOT_RUNTIME_DIR="$lr/sup/autopi" AGENT_HOME="$lr/home" ZF_ENGINE_DIR="$lr/sup" ZF_PACK_DIR="$lr/sup"
  AUTOPI_LOOP_LIBRARY_ONLY=true source "$script_dir/loop.sh"
  local stub_rc=0 seq log="$lr/sup/autopi/scheduler.log"
  timeout() { echo tick >> "$calls"; return "$stub_rc"; } # run_tick's command: its exit code is the scheduler's
  refill_window() { [[ "$1" == 0 ]] || echo "window $1" >> "$calls"; } # the wait; the refill inside it is not under test
  : > "$calls"; stub_rc=75; loop_cycle; stub_rc=0; loop_cycle
  seq="$(paste -sd' ' "$calls")"
  [[ "$seq" == 'tick window 15 tick window 120' ]] || { echo "lock held, then free: got '$seq'" >&2; exit 1; }
  : > "$calls"; : > "$lr/home/PAUSE"; stub_rc=75; loop_cycle; rm -f "$lr/home/PAUSE"
  seq="$(paste -sd' ' "$calls")"; [[ "$seq" == 'tick window 120' ]] || { echo "PAUSE keeps the window: got '$seq'" >&2; exit 1; }
  : > "$calls"; stub_rc=75; AUTOPI_TICK_LOCK_RETRY_SECONDS=30 loop_cycle
  seq="$(paste -sd' ' "$calls")"; [[ "$seq" == 'tick window 30' ]] || { echo "retry override: got '$seq'" >&2; exit 1; }
  : > "$calls"; AUTOPI_TICK_LOCK_RETRY_SECONDS=2 loop_cycle; seq="$(paste -sd' ' "$calls")"
  [[ "$seq" == 'tick window 15' ]] || { echo "retry below floor: got '$seq'" >&2; exit 1; }
  LOCK_SKIPS=0; : > "$calls"; : > "$log"; stub_rc=75
  for _ in $(seq 12); do loop_cycle; done
  [[ "$(grep -c 'loop: full tick skipped' "$log")" == 2 ]] || { echo "skip log not throttled: $(grep -c 'loop: full tick skipped' "$log") lines for 12 skips" >&2; exit 1; }
}
if ! lock_retry_case; then failures+=('a full tick that finds the scheduler lock held must retry in the retry window, not wait a tick window (loop.sh loop_cycle)'); fi

rr="$test_env_root/loop-refill-refused"
rm -rf "$rr"; mkdir -p "$rr/sup/autopi" "$rr/home"; echo '{"tick_seconds":120}' > "$rr/sup/autopi/config.json"
refill_refused_case() { # subshell: run_refill with the refill command stubbed to the lock-refused exit
  export MAC_AUTOPILOT_SUPERVISOR_DIR="$rr/sup" MAC_AUTOPILOT_RUNTIME_DIR="$rr/sup/autopi" AGENT_HOME="$rr/home" ZF_ENGINE_DIR="$rr/sup" ZF_PACK_DIR="$rr/sup"
  AUTOPI_LOOP_LIBRARY_ONLY=true source "$script_dir/loop.sh"
  local log="$rr/sup/autopi/scheduler.log" rc=0
  timeout() { return 75; } # the refill's scheduler.sh: the ledger lock is busy
  run_refill || rc=$?
  [[ "$rc" == 75 ]] || { echo "a refused refill should surface rc 75, got $rc" >&2; exit 1; }
  run_refill || rc=$?
  [[ "$(grep -c 'refill refused: scheduler lock busy' "$log")" == 1 ]] \
    || { echo "two refusals within 60 s wrote $(grep -c 'refill refused: scheduler lock busy' "$log" || true) lines" >&2; exit 1; }
  grep -Eq '^\[[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]+Z\] refill refused: scheduler lock busy holder=' "$log" \
    || { echo "the refused line needs a timestamp and a holder field: $(cat "$log")" >&2; exit 1; }
  # the throttle state is the last line's own age: a refusal older than 60 s no longer suppresses a fresh one
  printf '[%s] refill refused: scheduler lock busy holder=aged_pr_lifecycle\n' "$(date -u -d '-90 seconds' +%FT%TZ)" > "$log"
  run_refill || rc=$?
  [[ "$(grep -c 'refill refused: scheduler lock busy' "$log")" == 2 ]] \
    || { echo "a refusal older than 60 s must not throttle the next line: $(cat "$log")" >&2; exit 1; }
}
if ! refill_refused_case; then failures+=('a refill refused by the scheduler lock must log one countable line per 60 s (loop.sh run_refill)'); fi

gh_under_lock_case() (
  uld="$fixture/gh-under-lock"
  rm -rf -- "$uld"; mkdir -p "$uld"
  A="$uld"; LOG="$uld/scheduler.log"; : > "$LOG"; STAMP=gh-under-lock-test
  SCHED_LOCK="$uld/.scheduler.lock"; SCHED_LOCK_HELD=false; SCHED_LOCK_HOLDER_PHASE=harvest_workers
  # the harness gh() stub above shadows the library wrapper: re-source core.sh so the real gh() runs, with the
  # network layer (gh_timeout) stubbed to a recorder before anything can call it
  source "$script_dir/scheduler.d/core.sh"
  gh_stub="$uld/gh-timeout-calls"; : > "$gh_stub"
  gh_timeout() { printf '%s\n' "$*" >>"$gh_stub"; return 0; }
  tick_gh_calls_begin; : > "$gh_stub" # begin's own rate-limit probe goes through the stub; start counting after it
  # fail mode, lock held: rc 97, the line on stderr, gh itself never runs
  ZF_GH_UNDER_LOCK=fail SCHED_LOCK_HELD=true
  rc=0; gh run view 123 --json conclusion >/dev/null 2>"$uld/err" || rc=$?
  [[ "$rc" == 97 ]] || { echo "under-lock fail mode should return 97, got $rc" >&2; exit 1; }
  grep -q '^gh-under-lock phase=harvest_workers caller=gh_under_lock_case args=run view$' "$uld/err" \
    || { echo "fail mode must print the gh-under-lock line to stderr: $(cat "$uld/err")" >&2; exit 1; }
  [[ ! -s "$gh_stub" ]] || { echo "fail mode must not call gh: $(cat "$gh_stub")" >&2; exit 1; }
  # fail mode, lock released: the call runs
  SCHED_LOCK_HELD=false
  rc=0; gh run view 123 --json conclusion >/dev/null 2>&1 || rc=$?
  [[ "$rc" == 0 ]] || { echo "a call with the lock released should run the stub, got $rc" >&2; exit 1; }
  grep -q 'run view 123 --json conclusion' "$gh_stub" || { echo "the stub never ran with the lock released" >&2; exit 1; }
  # default mode: count every under-lock call, still run gh, log one line per caller per tick
  unset ZF_GH_UNDER_LOCK
  tick_gh_calls_begin; : > "$LOG"; : > "$gh_stub"
  SCHED_LOCK_HELD=true
  gh issue view 5 --json state >/dev/null 2>&1 || :
  gh issue view 6 --json state >/dev/null 2>&1 || :
  gh pr close 7 >/dev/null 2>&1 || :
  [[ "$(grep -Ec '^\[[^]]+\] gh-under-lock phase=' "$LOG")" == 1 ]] \
    || { echo "one caller should log one gh-under-lock line per tick, got $(grep -c 'gh-under-lock phase=' "$LOG" || true)" >&2; exit 1; }
  grep -Eq '^\[[^]]+\] gh-under-lock phase=harvest_workers caller=gh_under_lock_case args=issue view$' "$LOG" \
    || { echo "the logged line names phase, caller and the first two args: $(grep gh-under-lock "$LOG")" >&2; exit 1; }
  [[ "$(wc -l < "$gh_stub" | tr -d ' ')" == 3 ]] || { echo "default mode must still run every gh call: $(cat "$gh_stub")" >&2; exit 1; }
  tick_gh_calls_summary | grep -q '^gh_calls=3 gql=[0-9]* rest=[0-9]* gh_locked=3$' \
    || { echo "the summary must count every under-lock call: $(tick_gh_calls_summary)" >&2; exit 1; }
  # a later call with the lock released runs but does not raise the tick's under-lock count
  SCHED_LOCK_HELD=false
  gh api rate_limit >/dev/null 2>&1 || :
  tick_gh_calls_summary | grep -q 'gh_locked=3$' || { echo "summary after release keeps the tick's count: $(tick_gh_calls_summary)" >&2; exit 1; }
)
if ! gh_under_lock_case; then failures+=('the gh() guard must count under-lock calls, log one line per caller per tick, and refuse them under ZF_GH_UNDER_LOCK=fail'); fi

# main(): footprint_hog_alert reads snapshots and appends one line, so it runs after the scheduler lock is released, not under it.
main_src="$script_dir/scheduler.sh"
rel_line="$(awk '/^main\(\) \{/{m=1} m && /^  release_scheduler_lock$/{print NR; exit}' "$main_src")"
hog_line="$(awk '/^main\(\) \{/{m=1} m && /phase footprint_hog_alert/{print NR; exit}' "$main_src")"
if [[ -z "$rel_line" || -z "$hog_line" ]] || (( hog_line <= rel_line )); then
  failures+=("footprint_hog_alert runs under the scheduler lock (release at line '${rel_line:-none}', hog alert at '${hog_line:-none}')")
fi

if ((${#failures[@]})); then
  printf 'not ok - %s\n' "${failures[@]}" >&2
  exit 1
fi
printf 'ok - issue intake caps remote reads and keeps reads outside the ledger lock (%s reads for %s issues; cap %s)\n' \
  "$calls" "$GH_TEST_COUNT" "$ISSUE_INTAKE_REMOTE_READ_CAP"
