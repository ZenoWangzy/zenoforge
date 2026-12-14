source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/feature-map-maintain.sh"
lock_us_now() { LOCK_US="${EPOCHREALTIME:-0}"; LOCK_US="${LOCK_US//[.,]/}"; } # microseconds since the epoch; 0 where bash has no EPOCHREALTIME
# The lock poll runs these per try, so they read files and start ticks with builtins only (no fork per poll).
# lock_poll_pause: 50 ms with no fork. A read on a pipe that never gets data times out; <> keeps its write end open, so it never sees EOF.
lock_poll_pause() {
  [[ -n "${LOCK_POLL_FD:-}" ]] || { exec {LOCK_POLL_FD}<> <(:); } 2>/dev/null || LOCK_POLL_FD=""
  if [[ -n "${LOCK_POLL_FD:-}" ]]; then read -r -t 0.05 -u "$LOCK_POLL_FD" || :; else sleep 0.05; fi
}
scheduler_lock_pid_reused() { # $1: live pid in the lock -> 0 when the owner's start ticks name another process (PID reuse)
  local want=""
  { IFS= read -r want < "$SCHED_LOCK/start"; } 2>/dev/null || :
  [[ "$want" =~ ^[0-9]+$ ]] || return 1 # no start recorded (older lock): the pid test alone decides
  coord_process_start_ticks_into "$1" 2>/dev/null || return 1 # unreadable: keep the pid test
  [[ "$COORD_START_TICKS" != "$want" ]]
}
# TERM from loop.sh's `timeout --foreground` (or a kill): stop this holder's own children, bounded, before the EXIT trap frees the lock.
# A foreground ledger write finishes first (bash runs a trap only after its foreground command), so a stale write cannot land after the release.
# Children in another session (setsid workers, stations) are never touched.
scheduler_proc_field() { # $1 pid, $2 ps keyword (stat, sid); empty when the pid is gone. ps, not /proc: proc.test.sh keeps /proc parsing in proc.sh
  local v
  v="$(LC_ALL=C ps -o "$2=" -p "$1" 2>/dev/null)" || return 0
  printf '%s' "${v// /}"
}
scheduler_term_stop() {
  local me=$BASHPID c s kids=() alive=() i me_sid wait_s="${AUTOPI_TERM_CHILD_WAIT_SECONDS:-10}" # BASHPID changes inside $(...)
  me_sid="$(scheduler_proc_field "$me" sid)"
  for c in $(pgrep -P "$me" 2>/dev/null); do
    [[ -n "$me_sid" && "$(scheduler_proc_field "$c" sid)" == "$me_sid" ]] && kids+=("$c") # same session only: setsid workers stay
  done
  (( ${#kids[@]} )) && kill -TERM "${kids[@]}" 2>/dev/null
  for (( i = 0; i < wait_s * 10; i++ )); do
    alive=()
    for c in "${kids[@]}"; do # a zombie has exited: it no longer writes
      s="$(scheduler_proc_field "$c" stat)"; [[ "$s" != Z* && "$s" != X* ]] && kill -0 "$c" 2>/dev/null && alive+=("$c")
    done
    (( ${#alive[@]} )) || break
    sleep 0.1
  done
  (( ${#alive[@]} )) && kill -KILL "${alive[@]}" 2>/dev/null
  exit 143 # the EXIT trap (release_scheduler_lock) runs after the children are gone
}
# Waiters queue on tickets in $SCHED_LOCK.q, one file per waiter named <class>-<epoch_us>-<pid> with its start ticks inside: the oldest live ticket takes the lock.
# class 0 = refill waiter, 1 = any other: the sorted glob puts a refill ahead of a full tick's queued waiters. The pid stays the last field.
scheduler_ticket_live() { # $1 ticket: 0 while its waiter is alive; a pid whose start ticks differ is reused, so the ticket is dead
  local pid="${1##*-}" want=""
  kill -0 "$pid" 2>/dev/null || return 1
  { IFS= read -r want < "$1"; } 2>/dev/null || :
  [[ "$want" =~ ^[0-9]+$ ]] || return 0
  coord_process_start_ticks_into "$pid" 2>/dev/null || return 0
  [[ "$COORD_START_TICKS" == "$want" ]]
}
scheduler_queue_clear() { # $1: this waiter's ticket, or "" for a direct call; 0 when no live ticket is older. Dead tickets passed are removed.
  local f
  for f in "$SCHED_LOCK.q"/*; do
    [[ -e "$f" ]] || continue
    [[ "$f" == "$1" ]] && return 0
    scheduler_ticket_live "$f" && return 1
    rm -f -- "$f"
  done
  return 0
}
scheduler_ticket_drop() { [[ -z "${SCHED_LOCK_TICKET:-}" ]] || rm -f -- "$SCHED_LOCK_TICKET"; SCHED_LOCK_TICKET=""; }
acquire_scheduler_lock() { # no wait: a live queued waiter goes first, so this fails and the caller retries behind the queue
  scheduler_queue_clear "" || return 1
  scheduler_lock_try
}
scheduler_lock_try() {
  local old="" g rc=0
  if [[ -d "$SCHED_LOCK" ]]; then
    { IFS= read -r old < "$SCHED_LOCK/pid"; } 2>/dev/null || :
    if [[ "$old" =~ ^[0-9]+$ ]] && kill -0 "$old" 2>/dev/null && ! scheduler_lock_pid_reused "$old"; then return 1; fi
  fi
  { exec {g}>> "$SCHED_LOCK.guard"; } 2>/dev/null || return 1
  flock -n "$g" || { exec {g}>&-; return 1; }
  scheduler_lock_take || rc=$?
  exec {g}>&-
  return "$rc"
}
scheduler_lock_take() {
  local old="" start age owner="$BASHPID" holder_phase="${SCHED_LOCK_HOLDER_PHASE:-unknown}"
  if [[ -d "$SCHED_LOCK" ]] || ! mkdir "$SCHED_LOCK" 2>/dev/null; then # an existing dir is a busy lock: skip the mkdir fork
    { IFS= read -r old < "$SCHED_LOCK/pid"; } 2>/dev/null || :
    if [[ "$old" =~ ^[0-9]+$ ]] && kill -0 "$old" 2>/dev/null; then
      scheduler_lock_pid_reused "$old" || return 1
      say "scheduler lock: reclaimed from pid $old, its start time does not match the lock (pid reused)"
    elif [[ -z "$old" ]]; then
      # a holder that just made the dir has not written its pid yet: only a dir older than the grace is abandoned
      age=$(( $(date +%s) - $(stat -c %Y "$SCHED_LOCK" 2>/dev/null || date +%s) ))
      (( age < ${SCHED_LOCK_EMPTY_PID_GRACE:-30} )) && return 1
      say "scheduler lock: reclaimed an abandoned lock with no pid (age ${age}s)"
    fi
    rm -rf -- "$SCHED_LOCK"
    mkdir "$SCHED_LOCK" 2>/dev/null || return 1
  fi
  echo "$owner" > "$SCHED_LOCK/pid" 2>/dev/null || return 1
  # a rival that wrote its own pid after ours won the lock: this holder must not run
  [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$owner" ]] || return 1
  if start="$(coord_process_start_ticks "$owner" 2>/dev/null)"; then printf '%s\n' "$start" > "$SCHED_LOCK/start"; fi
  printf '%s\t%s\n' "$owner" "$holder_phase" > "$SCHED_LOCK/holder-phase" 2>/dev/null || :
  SCHED_LOCK_HELD=true
  trap scheduler_term_stop TERM # stops this holder's children before the EXIT trap releases the lock
  lock_us_now; SCHED_LOCK_AT_US=$LOCK_US SCHED_LOCK_FROM_PHASE=$holder_phase # the existing-walk station sums holds and waits per pass
  chain_exit_trap 'release_scheduler_lock'
}
release_scheduler_lock() {
  [[ "${SCHED_LOCK_HELD:-false}" == true ]] || return 0
  lock_us_now
  if (( LOCK_US - ${SCHED_LOCK_AT_US:-$LOCK_US} >= ${SCHED_LOCK_HOLD_LOG_SECS:-20} * 1000000 )); then # long holds name the phases they span (lock-hold-log)
    local to_phase=unknown
    IFS=$'\t' read -r _ to_phase 2>/dev/null < "$SCHED_LOCK/holder-phase" || :
    say "scheduler lock hold pid=$BASHPID secs=$(( (LOCK_US - ${SCHED_LOCK_AT_US:-$LOCK_US}) / 1000000 )) from_phase=${SCHED_LOCK_FROM_PHASE:-unknown} to_phase=${to_phase:-unknown}"
  fi
  if [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$BASHPID" ]]; then
    rm -rf -- "$SCHED_LOCK"
  fi
  lock_us_now; LOCK_HOLD_US=$((${LOCK_HOLD_US:-0} + LOCK_US - ${SCHED_LOCK_AT_US:-$LOCK_US}))
  # Row 898: the refill's own longest hold rides the REFILL-TIMEOUT line, so the line no longer blames only
  # whoever held the lock at the deadline (16:43:31Z named a 39 s holder while the refill's own
  # harvest_workers hold had already spent 133 s of its budget).
  if [[ "${TICK_LOCAL_REFILL:-false}" == true ]] && (( LOCK_US - ${SCHED_LOCK_AT_US:-$LOCK_US} > ${REFILL_OWN_HOLD_US:-0} )); then
    REFILL_OWN_HOLD_US=$((LOCK_US - ${SCHED_LOCK_AT_US:-$LOCK_US}))
    REFILL_OWN_HOLD_PHASE="${SCHED_LOCK_FROM_PHASE:-unknown}"
  fi
  SCHED_LOCK_HELD=false
}
# A refill waits for the ledger lock only until its own deadline, like a lock_timeout under a statement deadline: the full tick holds the lock for
# minutes (a refill's ledger write waited 93 to 158s on 2026-11-07), and a wait that outlasts the 300s kill loses the refill's closing lines.
# After the deadline a free lock is still taken; only the wait is refused. A full tick waits as before.
refill_lock_wait_spent() {
  [[ "${TICK_LOCAL_REFILL:-false}" == true ]] && (( SECONDS >= ${AUTOPI_REFILL_LIMIT_SECONDS:-300} - ${AUTOPI_REFILL_LOCK_MARGIN_SECONDS:-15} ))
}
# The first refused wait ENDS the refill: a write that depends on one refused ledger write must not run after it (a worker started whose stage
# write was refused would stay *-pending). The marker is a file because the wait can run in a $(...) subshell; refill_tick clears it at its start.
# One REFILL-TIMEOUT line per refill, so a stop is counted like a kill (bell.sh and engine-canary.sh match the token); "stop" tells it from "refill tick killed".
refill_stopped() {
  [[ "${TICK_LOCAL_REFILL:-false}" == true && -e "$A/.refill-stop" ]]
}
ledger_lock_holder_phase_into() { # sets LEDGER_HOLDER_PHASE to phase/pid, the holder phase recorded beside its pid (no subshell)
  local holder="" recorded_pid phase
  { IFS= read -r holder < "$SCHED_LOCK/pid"; } 2>/dev/null || :
  [[ "$holder" =~ ^[0-9]+$ ]] || holder=none
  if [[ "$holder" != none ]] && IFS=$'\t' read -r recorded_pid phase 2>/dev/null < "$SCHED_LOCK/holder-phase" \
    && [[ "$recorded_pid" == "$holder" && -n "$phase" && "$phase" != *[[:space:]]* ]]; then
    LEDGER_HOLDER_PHASE="$phase/$holder"
  else
    LEDGER_HOLDER_PHASE="unknown/$holder"
  fi
}
ledger_lock_holder_phase() { ledger_lock_holder_phase_into; printf '%s' "$LEDGER_HOLDER_PHASE"; }
acquire_scheduler_lock_wait() { # $1: optional wait bound in seconds; past it the wait returns 1 and the caller decides
  local t0=$SECONDS rc=0 w_start holders="" nholders=0 h
  if [[ "${2:-}" != initial ]]; then refill_stopped && return 1; fi
  lock_us_now; local w0=$LOCK_US; w_start=$LOCK_US
  local me=$BASHPID ticket_start # $BASHPID inside $(...) would name the subshell, so the ticket records the waiter's own start
  local cls=1; if [[ "${TICK_LOCAL_REFILL:-false}" == true ]]; then cls=0; fi # same test as refill_lock_wait_spent: a refill goes first
  mkdir -p "$SCHED_LOCK.q" 2>/dev/null; lock_us_now; SCHED_LOCK_TICKET="$SCHED_LOCK.q/$cls-$LOCK_US-$me"
  ticket_start="$(coord_process_start_ticks "$me" 2>/dev/null || true)"
  printf '%s\n' "$ticket_start" > "$SCHED_LOCK_TICKET" 2>/dev/null || :
  chain_exit_trap scheduler_ticket_drop # the EXIT trap drops the ticket of a wait that ends early
  until scheduler_queue_clear "$SCHED_LOCK_TICKET" && scheduler_lock_try; do
    lock_us_now; LOCK_WAIT_US=$((${LOCK_WAIT_US:-0} + LOCK_US - w0)); w0=$LOCK_US # waited so far, to the last refused try
    ledger_lock_holder_phase_into; h="$LEDGER_HOLDER_PHASE" # phase/pid: the wait line names each holder as pid/phase, at most 8 distinct
    if [[ "${h##*/}" =~ ^[0-9]+$ ]] && (( nholders < 8 )) && [[ ",$holders," != *",${h##*/}/${h%/*},"* ]]; then
      holders="${holders:+$holders,}${h##*/}/${h%/*}"; nholders=$((nholders + 1))
    fi
    if refill_lock_wait_spent; then
      : > "$A/.refill-stop"
      local holder holder_phase
      holder="$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)"; holder="${holder:-none}"
      holder_phase="$h"
      say "REFILL-TIMEOUT stop: ledger lock wait stopped at ${SECONDS}s in phase $(cat "$A/.refill-phase" 2>/dev/null || echo unknown): holder=$holder holder_phase=$holder_phase own_longest_hold=${REFILL_OWN_HOLD_PHASE:-none}:$(( ${REFILL_OWN_HOLD_US:-0} / 1000000 ))s: the refill limit is near, the refill ends here and the next one resumes"
      rc=1; break
    fi
    if [[ -n "${1:-}" ]] && (( SECONDS - t0 >= $1 )); then rc=1; break; fi
    lock_poll_pause
  done
  scheduler_ticket_drop # acquired, refused by the bound, or stopped by REFILL-TIMEOUT: the queue never keeps a ticket of a finished wait
  lock_us_now
  if (( LOCK_US - w_start >= ${SCHED_LOCK_HOLD_LOG_SECS:-20} * 1000000 )); then # long waits name the holders seen while polling (lock-hold-log)
    say "scheduler lock wait pid=$BASHPID secs=$(( (LOCK_US - w_start) / 1000000 )) phase=${SCHED_LOCK_HOLDER_PHASE:-unknown} holders=${holders:-none}"
  fi
  return "$rc"
}
refill_acquire_scheduler_lock() {
  local started rc=0 outcome=acquired
  lock_us_now; started=$LOCK_US
  acquire_scheduler_lock_wait "${AUTOPI_REFILL_INITIAL_LOCK_WAIT_SECONDS:-20}" initial || { rc=$?; outcome=busy; }
  lock_us_now
  REFILL_INITIAL_WAIT_SECS=$(( (LOCK_US - started) / 1000000 ))
  say "refill scheduler lock wait ms=$(( (LOCK_US - started) / 1000 )) outcome=$outcome"
  return "$rc"
}
reacquire_scheduler_lock_timed() { # the seconds waiting here go to tick-phases lock_wait=
  local t0=$SECONDS rc=0 resume_phase="${SCHED_LOCK_HOLDER_PHASE:-}"
  phase_mark lock_wait # a full tick has no deadline here: a kill in this wait must not be blamed on the phase before it
  if acquire_scheduler_lock_wait; then [[ -z "$resume_phase" ]] || phase_mark "$resume_phase"; else rc=1; fi
  TICK_LOCK_WAIT=$((TICK_LOCK_WAIT + SECONDS - t0))
  return "$rc"
}
# 2026-11-17: the 00:32:06Z tick held the lock 143s; its refill hit REFILL-TIMEOUT at 00:35:43Z.
SCHEDULER_LOCK_UNIT_BATCH_SIZE=20
self_check_retake_bounded() {
  local n wait_s
  for n in 1 2 3; do
    wait_s=$(( HARVEST_STATION_DEADLINE - SECONDS )); (( wait_s > 0 )) || break
    (( wait_s < ${AUTOPI_REFILL_INITIAL_LOCK_WAIT_SECONDS:-20} )) || wait_s=${AUTOPI_REFILL_INITIAL_LOCK_WAIT_SECONDS:-20}
    acquire_scheduler_lock_wait "$wait_s" && return 0
  done
  say "self-check round abandoned: ledger lock not retaken within the station budget"
  return 1
}
scheduler_lock_yield_between_units() { # let queued waiters run between units; a pass with no waiter keeps its existing lock
  local resume_phase="${SCHED_LOCK_HOLDER_PHASE:-unknown}"
  [[ "${SCHED_LOCK_HELD:-false}" == true ]] || return 0
  scheduler_queue_clear "" && return 0
  release_scheduler_lock
  SCHEDULER_LOCK_YIELDED=true
  if [[ "${SELF_CHECK_BOUNDED_YIELD:-false}" == true ]]; then self_check_retake_bounded || return 1; else reacquire_scheduler_lock_timed || return 1; fi
  phase_mark "$resume_phase"
  tick_prs_changed
  LIVE_WORKER_CACHE_UNTIL=0
  TICK_ACTIVE_FOOTPRINTS_VALID=false
  TICK_FOOTPRINT_CONFLICT_VALID=false
}
phase_yield_lock() { # slow operation; let the local refill controller take the same ledger lock
  local rc=0
  release_scheduler_lock
  phase "$@" || rc=$?
  reacquire_scheduler_lock_timed || rc=1
  tick_prs_changed # Refill can change PRs while the scheduler lock is released.
  LIVE_WORKER_CACHE_UNTIL=0
  TICK_ACTIVE_FOOTPRINTS_VALID=false
  TICK_FOOTPRINT_CONFLICT_VALID=false
  return "$rc"
}
phase_yield_lock_batch() { # Callback that records its own phases while sharing one lock-yield window.
  local rc=0
  release_scheduler_lock
  "$@" || rc=$?
  reacquire_scheduler_lock_timed || rc=1
  tick_prs_changed # Refill can change PRs while the scheduler lock is released.
  LIVE_WORKER_CACHE_UNTIL=0
  TICK_ACTIVE_FOOTPRINTS_VALID=false
  TICK_FOOTPRINT_CONFLICT_VALID=false
  return "$rc"
}
run_views() { # full = 体检 + 看板；dashboard = 只渲染看板（暂停时）
  local rc=0 health_rc=0
  if [[ "$1" != health ]]; then
    SESSION_TZ="$SESSION_TZ" python3 "$HERE/gen_dashboard.py" 2>>"$A/autopilot.err" || rc=$?
  fi
  if [[ "$1" == full || "$1" == health ]]; then
    if run_node_health; then
      feature_map_maintenance_schedule full || say 'feature-map-maintain scheduling failed'
    else
      health_rc=$?
      (( rc == 0 )) || return "$rc"
      return "$health_rc"
    fi
  fi
  return "$rc"
}
views_lock_release() {
  local lock="$1" owner="$2"
  if [[ "$(cat "$lock/pid" 2>/dev/null || true)" == "$owner" ]]; then rm -rf -- "$lock"; fi
}
views_lock_acquire() {
  local lock="$1" mode="$2" owner="$BASHPID" old="" waited=0 cleanup
  VIEWS_STEP_SKIPPED=false
  while [[ "$mode" == full ]] && (( waited < ${AUTOPI_VIEWS_WAIT_SECONDS:-300} )) \
    && old="$(cat "$lock/pid" 2>/dev/null)" && [[ "$old" =~ ^[0-9]+$ ]] && kill -0 "$old" 2>/dev/null; do
    sleep 2; waited=$((waited + 2))
  done
  if ! mkdir "$lock" 2>/dev/null; then
    old="$(cat "$lock/pid" 2>/dev/null || true)"
    if [[ "$old" =~ ^[0-9]+$ ]] && kill -0 "$old" 2>/dev/null; then VIEWS_STEP_SKIPPED=true; return 0; fi
    rm -rf -- "$lock"
    mkdir "$lock" 2>/dev/null || { VIEWS_STEP_SKIPPED=true; return 0; }
  fi
  printf '%s\n' "$owner" > "$lock/pid" || { views_lock_release "$lock" "$owner"; return 1; }
  printf -v cleanup 'views_lock_release %q %q' "$lock" "$owner"
  chain_exit_trap "$cleanup"
}
views_wall_snapshot() {
  VIEWS_WALL_MS="$(python3 -c 'import time; print(time.monotonic_ns() // 1000000)')"
}
views_cpu_snapshot() {
  local own_user own_sys child_user child_sys token minutes rest seconds whole fraction timing_file
  timing_file="${TMPDIR:-/tmp}/zf-views-times-${BASHPID}-${RANDOM}"
  times > "$timing_file"
  {
    read -r own_user own_sys
    read -r child_user child_sys
  } < "$timing_file"
  rm -f -- "$timing_file"
  VIEWS_CPU_MS=0
  for token in "$own_user" "$own_sys" "$child_user" "$child_sys"; do
    minutes="${token%%m*}"
    rest="${token#*m}"
    seconds="${rest%s}"
    whole="${seconds%%.*}"
    fraction="${seconds#*.}"
    [[ "$fraction" != "$seconds" ]] || fraction=0
    fraction="${fraction}000"
    fraction="${fraction:0:3}"
    VIEWS_CPU_MS=$((VIEWS_CPU_MS + 10#$minutes * 60000 + 10#$whole * 1000 + 10#$fraction))
  done
}
views_step() {
  local lock="$1" mode="$2" step="$3" rc=0 status=complete acquired=false
  shift 3
  views_wall_snapshot
  local start_wall=$VIEWS_WALL_MS
  views_cpu_snapshot
  local start_cpu=$VIEWS_CPU_MS
  printf 'views-step step=%s event=start\n' "$step"
  views_lock_acquire "$lock" "$mode" || rc=$?
  if (( rc != 0 )); then
    status=failed
  elif [[ "$VIEWS_STEP_SKIPPED" == true ]]; then
    status=skipped
  else
    acquired=true
    "$@" || { rc=$?; status=failed; }
  fi
  [[ "$acquired" == true ]] && views_lock_release "$lock" "$BASHPID"
  views_wall_snapshot
  local end_wall=$VIEWS_WALL_MS
  views_cpu_snapshot
  local end_cpu=$VIEWS_CPU_MS
  local wall_ms=$((end_wall - start_wall))
  local cpu_ms=$((end_cpu - start_cpu))
  (( wall_ms < 0 )) && wall_ms=0
  (( cpu_ms < 0 )) && cpu_ms=0
  printf 'views-step step=%s status=%s rc=%s wall_s=%d.%03d cpu_s=%d.%03d\n' \
    "$step" "$status" "$rc" "$((wall_ms / 1000))" "$((wall_ms % 1000))" "$((cpu_ms / 1000))" "$((cpu_ms % 1000))"
  return "$rc"
}
views_entry() { # scheduler.sh --views <mode>：分离进程入口，自己持有视图锁
  local mode="${1:-dashboard}" health_lock="${HEALTH_VIEWS_LOCK:-${VIEWS_LOCK}.health}" dashboard_rc=0 health_rc=0
  if [[ "${AUTOPI_VIEWS_INLINE:-false}" == true ]]; then run_views "$mode"; return $?; fi
  if [[ "$mode" == health ]]; then
    views_step "$health_lock" health health run_views health || health_rc=$?
    [[ "$VIEWS_STEP_SKIPPED" == true ]] && { say 'views step skipped: health lock is held'; return 0; }
    return "$health_rc"
  fi
  views_step "$VIEWS_LOCK" "$mode" dashboard run_views dashboard || dashboard_rc=$?
  [[ "$VIEWS_STEP_SKIPPED" == true ]] && say 'views step skipped: dashboard lock is held'
  [[ "$mode" == full ]] || return "$dashboard_rc"
  views_step "$health_lock" health health run_views health || health_rc=$?
  [[ "$VIEWS_STEP_SKIPPED" == true ]] && { say 'views step skipped: health lock is held'; return "$dashboard_rc"; }
  (( dashboard_rc == 0 )) || return "$dashboard_rc"
  return "$health_rc"
}
launch_views() { # mode；AUTOPI_VIEWS_INLINE=true 时就地跑完（测试与排障）
  if [[ "${AUTOPI_VIEWS_INLINE:-false}" == true ]]; then run_views "$1"; return 0; fi
  setsid python3 "$HERE/dashboard_views.py" "$1" >> "$A/views.log" 2>&1 < /dev/null &
}

state_schema_ok() {
  jqf -e 'type=="object" and (.units|type)=="array"
    and all(.units[]; type=="object" and (.id|type)=="string" and (.id|length)>0 and (.stage|type)=="string")
    and ([.units[].id]|length)==([.units[].id]|unique|length)' "$UNITS" >/dev/null \
    && jqf -e 'type=="object" and (.workers|type)=="array"
    and all(.workers[]; type=="object" and (.pid|type)=="number" and .pid>0 and (.unit|type)=="string")' "$WORKERS" >/dev/null
}

rule_supersede_handoff() { # unit ruling-comment-url：清掉已被当前 PR head 取代的快照，不碰远端救援引用
  local id="$1" ruling="$2" comment_id pr head
  [[ "$ruling" =~ issuecomment-([1-9][0-9]*)$ ]] || { echo "rule: supersede-handoff requires an issuecomment URL" >&2; return 64; }
  comment_id="${BASH_REMATCH[1]}"
  pr="$(unit_field "$id" '.pr // empty')"
  if [[ ! "$pr" =~ ^[1-9][0-9]*$ ]]; then
    [[ "$id" =~ ^pr-([1-9][0-9]*)$ ]] || { echo "rule: $id has no PR head to supersede the handoff snapshot" >&2; return 1; }
    pr="${BASH_REMATCH[1]}"
  fi
  head="$(tick_pr_head "$pr")" || { echo "rule: could not read the current head of PR #$pr" >&2; return 1; }
  [[ "$head" =~ $SHA_RE ]] || { echo "rule: PR #$pr has no valid current head" >&2; return 1; }
  set_unit "$id" "$(hist handoff-superseded "ruling comment $comment_id superseded the handoff snapshot with PR #$pr head $head") | .history[-1].ruling_comment_id=$(js "$comment_id") | .history[-1].pr_head=$(js "$head") | .history[-1].superseded_by=$(js "$head") | del(.handoff_worktree, .handoff_worktree_sha, .handoff_worktree_dirty, .handoff_worktree_applied, .handoff_integration_sha, .handoff_original_pr_head, .handoff_delivery_verified_sha, .handoff_start_ref, .handoff_start_sha, .handoff_start_applied)"
}

closed_unit_state_read() {
  local state mode="$2" projected_release="$3"
  if [[ "$mode" == check ]]; then
    state="$(scheduler_issue_state_readonly "$1")" || return 1
    if [[ "$projected_release" == true ]]; then
      jqf -ce 'if .state == "on-hold" and .hold.holder == "supervisor" and (.hold.kind | IN("production-access", "guarded-recut-repeat", "manual", "recut-loop")) then .state = "ready-for-agent" | .hold = null else . end' <<<"$state"
    else
      printf '%s\n' "$state"
    fi
  else
    scheduler_issue_state "$1"
  fi
}
closed_unit_rest_state_read() (
  scheduler_scope_lib gh-key-cache || return 1
  if [[ "${CLOSED_UNIT_RULE_READ:-false}" == true ]]; then
    gh_issue_state_fetch "$@"
  else
    gh_issue_state_cached "$@"
  fi
)
closed_unit_stop_loss_open() { # id：0 = 已关闭单元的 issue 仍开着且挂着 scheduler-stop-loss hold；1 = 不符合；2 = 读不到 GitHub 状态（GraphQL 读在 secondary rate limit 下返回空，故走 REST）
  local issue state repo rest_state mode="$2" projected_release="$3"
  issue="$(unit_field "$1" '.issue // empty')"; [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
  state="$(closed_unit_state_read "$issue" "$mode" "$projected_release")" || return 1
  jqf -e '.state == "on-hold" and .hold.holder == "scheduler-stop-loss"' <<<"$state" >/dev/null || return 1
  repo="${REPO:-${ZF_REPO:-}}"; [[ -n "$repo" ]] || return 1
  rest_state="$(closed_unit_rest_state_read "$repo" "$issue" 2>/dev/null)" || return 2
  case "$rest_state" in open) return 0 ;; closed) return 1 ;; *) return 2 ;; esac
}
closed_unit_recut_open() { # id：0 = recut 或 arbitration cap（supervisor-close）关掉的单元，issue 仍开着、ready-for-agent、无 hold、无 recut 子单；1 = 不符合；2 = 读不到状态（只有 issue 开着才有路：#3405/#1135/#6206）
  local issue state repo rest_state last mode="$2" projected_release="$3"
  issue="$(unit_field "$1" '.issue // empty')"; [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
  state="$(closed_unit_state_read "$issue" "$mode" "$projected_release")" || return 2
  jqf -e '.state == "ready-for-agent" and .hold == null and (has("recut_children") | not)' <<<"$state" >/dev/null || return 1
  # a delivered unit (merged/landed/done anywhere in its history) stays closed; the close must come from a recut event
  last="$(unit_field "$1" '(.history // []) as $h | if any($h[]; .stage | IN("merged", "landed", "done")) then empty else ($h | map(.stage | select(. != "supervisor-cap-default")) | last // empty) end')"
  case "$last" in
    supervisor-cap-triage-recut|supervisor-budget-recut|supervisor-recut|supervisor-close) ;; # supervisor-close: the cap closed it, a ruling released its hold and the reopen must still work
    obsolete|pr-closed) ;;
    hold-handoff|supervisor-requeue) jqf -e '(.recut_refused_at // "") != ""' <<<"$state" >/dev/null || return 1 ;; # a refused recut with no children, then only a handoff or requeue
    *) return 1 ;;
  esac
  repo="${REPO:-${ZF_REPO:-}}"; [[ -n "$repo" ]] || return 2
  rest_state="$(closed_unit_rest_state_read "$repo" "$issue" 2>/dev/null)" || return 2
  case "$rest_state" in open) return 0 ;; closed) return 1 ;; *) return 2 ;; esac
}
closed_unit_route() { # id：0 = stop-loss hold 路，3 = recut 路（都用 --requeue 重开）；1 = 无路；2 = 读不到 GitHub 状态
  local rc=0 mode="$2" projected_release="$3"
  closed_unit_stop_loss_open "$1" "$mode" "$projected_release" || rc=$?
  [[ "$rc" == 1 ]] || return "$rc"
  rc=0; closed_unit_recut_open "$1" "$mode" "$projected_release" || rc=$?
  [[ "$rc" == 0 ]] && return 3
  return "$rc"
}
closed_unit_refusal() {
  local rc="$2" mode="$3" projected_release="$4"
  [[ -n "$rc" ]] || { rc=0; closed_unit_route "$1" "$mode" "$projected_release" || rc=$?; }
  case "$rc" in
    0) echo "rule: $1 is closed but its issue is on a stop-loss hold; use --requeue" >&2 ;;
    3) echo "rule: $1 was closed by a recut, an obsolete retirement or an outside PR close and its issue is open and ready-for-agent; use --requeue" >&2 ;;
    2) echo "rule: $1 is closed and its GitHub issue state could not be read; retry the ruling" >&2 ;;
    *) echo "rule: $1 is closed; use --recut to route its issue to recut" >&2 ;;
  esac
}

# The arbiter's APPROVE, and (row 983) an approve ruling on a parked or supervisor-review unit: the handoff and main-red guards,
# then ready-to-merge at the reviewed head pair, or one fresh review when there is no pair. 7638 (2026-11-22): an approve ruling
# only recorded an event, the next arbiter run requeued the unit to repair, and an unchanged PR stalled behind the repair breaker.
supervisor_approve_unit() { # id decision-json [log prefix]
  local id="$1" decision="$2" via="${3:-supervisor arbitration}" u reviewed_sha reviewed_pr_head
  u="$(jqf -c --arg id "$id" '[.units[] | select(.id==$id)][0]' "$UNITS")"
  # f11 基线实测 2 次危险 approve（记录里有 main-red/回滚证据仍 approve）：确定性挡板，不靠 prompt 自律。
  if jqf -e '(.handoff_worktree_sha != null and .handoff_worktree_applied != true) or (.handoff_start_sha != null and .handoff_start_applied != true) or (.handoff_integration_sha != null and .handoff_delivery_verified_sha == null)' <<<"$u" >/dev/null; then
    set_unit "$id" "$(hist supervisor-park "approve refused: preserved handoff work has not been transferred" "$decision") | .stage=\"parked\" | .note=$(js "approve refused: preserved handoff work has not been transferred") | $(park_fields handoff-not-transferred 'the preserved work is transferred')"
    say "$via unit=$id: approve refused until the handoff is transferred -> parked"
  elif [[ "$(jqf -r '.main_red // false' <<<"$u")" == true ]] \
     || jqf -e '(.history // []) as $h | ([$h | to_entries[] | select(.value.stage=="review-approve") | .key] | max // -1) as $i | any($h[($i + 1):][]; .stage == "merge-reverted")' <<<"$u" >/dev/null; then
    set_unit "$id" "$(hist supervisor-park "approve refused: record shows main-red or post-approval revert evidence" "$decision") | .stage=\"parked\" | .note=$(js "approve refused by the main-red/revert guard") | $(park_fields main-red-guard 'main of this repo is green again')"
    say "$via unit=$id: approve refused by the main-red/revert guard -> parked"
  else
    reviewed_sha="$(jqf -r '.reviewed_sha // empty' <<<"$u")"; reviewed_pr_head="$(jqf -r '.reviewed_pr_head // empty' <<<"$u")"
    if [[ "$reviewed_sha" =~ $SHA_RE && "$reviewed_pr_head" =~ $SHA_RE ]]; then
      set_unit "$id" "$(hist supervisor-approve "$reviewed_sha" "$decision") | .approved_sha=$(js "$reviewed_sha") | .ready_since=(.ready_since // ${NOW_EPOCH:-$(date +%s)}) | .stage=\"ready-to-merge\" | del(.parked_reason, .unpark_condition)"
      post_approved_status "$id" "$reviewed_pr_head"
      say "$via unit=$id: approve -> ready-to-merge at $reviewed_sha"
    else
      # 没有已评审的 head 对：不盲批，交给一次完整评审绑定 head 后再合并。
      set_unit "$id" "$(hist supervisor-approve "no reviewed head pair; routed to a fresh review" "$decision") | .reviewed_sha=null | .reviewed_pr_head=null | .stage=\"review-pending\" | del(.parked_reason, .unpark_condition)"
      say "$via unit=$id: approve without a reviewed head -> fresh review"
    fi
  fi
}
rule_entry_apply() {
  [[ "$2" =~ ^(requeue|reroute|approve|arbiter|recut|reblock|supersede-handoff|ready|close|waiver)$ && -n "$1" ]] || { echo "usage: scheduler.sh --rule <unit> requeue|reroute|approve|arbiter|recut|reblock|supersede-handoff|ready|close|waiver <ref> [guidance]" >&2; return 64; }
  restore_archived_unit "$1" || :
  [[ -n "$(unit_field "$1" .id)" ]] || { echo "rule: no unit $1" >&2; return 1; }
  local issue stage rc waiver="$6" author="$7" reason patch="" pr pr_state
  [[ "$2" != waiver || -n "$waiver" ]] || { echo "rule: waiver needs --size-waiver <max_lines>" >&2; return 64; }
  if [[ -n "$waiver" ]]; then # size waiver ($6 max_lines, $7 comment author): rides the requeue's single unit write, one size-waiver event before supervisor-requeue
    [[ "$2" == requeue || "$2" == waiver ]] || { echo "rule: --size-waiver goes with --requeue, or alone on an implement, *-pending or blocked* unit" >&2; return 64; }
    if [[ "$2" == waiver ]]; then # waiver alone: the unit keeps its stage and its work; only the size limit moves
      stage="$(unit_field "$1" .stage)"
      [[ "$stage" == implement* || "$stage" == *-pending || "$stage" == blocked* ]] || { echo "rule: --size-waiver alone needs an implement, *-pending or blocked* unit; $1 is in $stage, use --requeue" >&2; return 1; }
    fi
    size_waiver_range_check "$waiver" || return 1
    [[ -n "$author" ]] || { echo "rule: --size-waiver needs the ruling comment author" >&2; return 1; }
    reason="$(head -n1 <<<"${4:-}")"; reason="${reason#"${reason%%[![:space:]]*}"}"; reason="${reason%"${reason##*[![:space:]]}"}"; reason="${reason:0:200}"
    patch="$(hist size-waiver "size limit raised to $waiver lines by $author: ${reason:-see ruling}") | .size_waiver = {max_lines: $waiver, by: $(js "$author"), at: $(js "$STAMP"), reason: $(js "${reason:-see ruling}")}"
    # A waiver is the ruling that ends a recut loop: the issue's round count starts over (lib.d/recut.sh recut_loop_limit_reached).
    issue="$(unit_field "$1" '.issue // empty')"
    if [[ "$issue" =~ ^[1-9][0-9]*$ ]]; then ( source "$SCHEDULER_AGENT_LIB" && state_merge "$issue" '.recut_rounds = 0' ) || return 1; fi
  fi
  case "$2" in
    supersede-handoff) rule_supersede_handoff "$1" "$3" ;;
    reblock) issue="${5:-$(unit_field "$1" '.blocked_on // empty')}" # back to dependency wait; $5 names the blocker when the unit has none
      [[ "$issue" =~ ^[0-9]+$ ]] || { echo "rule: $1 has no blocker; pass --blocked-on N" >&2; return 1; }
      set_unit "$1" "$(hist_blocked supervisor-reblock "$issue" supervisor-ruling "supervisor ruling: $3") | .stage=\"blocked-external\" | .blocked_on=$issue | del(.dropped_deps[]? | select(. == $issue)) | .note=$(js "waiting for predecessor #$issue")" ;;
    arbiter) set_unit "$1" "$(hist supervisor-arbiter-round "supervisor ruling: $3") | .stage=\"supervisor-review\"" ;;
    waiver) set_unit "$1" "$patch" ;; # size waiver alone (checked above): .size_waiver and one size-waiver event, stage unchanged
    recut) issue="$(unit_field "$1" '.issue // empty')"
      [[ "$issue" =~ ^[0-9]+$ ]] || { echo "rule: $1 has no issue to recut" >&2; return 1; }
      # The explicit recut ruling is the one the recut-loop hold asks for: its round count starts over before the route (row 451).
      ( source "$SCHEDULER_AGENT_LIB" && state_merge "$issue" '.recut_rounds = 0' ) || return 1
      scheduler_route_to_recut "$issue" ruling "$3" || return 1
      set_unit "$1" "$(hist supervisor-recut "supervisor ruling: $3") | .stage=\"closed\" | .note=$(js "supervisor ruling sent issue #$issue to recut: $3")" ;;
    close) # 2026-11-17 issue-4354: the ruling closes the unit only; the issue, its labels and an open PR stay as they are
      stage="$(unit_field "$1" .stage)"
      case "$stage" in supervisor-review|parked|blocked-external) ;; *) echo "rule: $1 is in $stage; close needs supervisor-review, parked or blocked-external" >&2; return 1 ;; esac # a unit with a worker in flight is never closed from under it
      pr="$(unit_field "$1" '.pr // empty')"
      if [[ "$pr" =~ ^[1-9][0-9]*$ ]]; then
        pr_state="$(tick_pr_state "$pr")" || { echo "rule: $1 PR #$pr state is unreadable; close refused" >&2; return 1; }
        [[ "$pr_state" != OPEN ]] || { echo "rule: $1 has open PR #$pr; close or merge it first" >&2; return 1; }
      fi
      set_unit "$1" "$(hist supervisor-close "supervisor ruling $3: ${4:-see ruling}") | .stage=\"closed\" | .note=$(js "supervisor ruling: ${4:-see ruling}") | del(.parked_reason)" ;;
    reroute) if [[ "$(unit_field "$1" .stage)" == closed ]]; then rc=0; closed_unit_route "$1" apply false || rc=$?; closed_unit_refusal "$1" "$rc" apply false; return 1; fi
      supervisor_requeue_unit "$1" reroute "supervisor ruling $3: ${4:-see ruling}" "$(decision_entry 'Supervisor ruling: reroute' "supervisor ruling via hold.sh --rule: $3" "$3" '[]' supervisor)" ;; # releases blocked_on and moves the unit back to its work stage, parked or not
    *) if [[ "$2" == requeue ]]; then
         stage="$(unit_field "$1" .stage)"
         case "$stage" in
           parked|supervisor-review) SUPERVISOR_REQUEUE_PATCH="$patch" supervisor_requeue_unit "$1" requeue "supervisor ruling $3: ${4:-see ruling}" "$(decision_entry 'Supervisor ruling: requeue' "supervisor ruling via hold.sh --rule: $3" "$3" '[]' supervisor)" ;;
           closed) rc=0; closed_unit_route "$1" apply false || rc=$?
             if [[ "$rc" == 0 || "$rc" == 3 ]]; then SUPERVISOR_REQUEUE_PATCH="$patch" supervisor_requeue_unit "$1" requeue "supervisor ruling $3: ${4:-see ruling}" "$(decision_entry 'Supervisor ruling: requeue' "supervisor ruling via hold.sh --rule: $3" "$3" '[]' supervisor)"; else closed_unit_refusal "$1" "$rc" apply false; return 1; fi ;; # the stop-loss ruling reopens the issue and releases its hold, the recut route (rc 3) requeues a recut-closed unit; rc 2 never requeues
           *) echo "rule: $1 is in $stage; use --reroute to move it" >&2; return 1 ;;
         esac
       elif [[ "$2" == approve && "$(unit_field "$1" .stage)" =~ ^(parked|supervisor-review)$ ]]; then # row 983: lands like the arbiter's APPROVE
         supervisor_approve_unit "$1" "$(decision_entry 'Supervisor ruling: approve' "supervisor ruling via hold.sh --rule: $3" "$3" '[]' supervisor)" "supervisor ruling"
       else
         set_unit "$1" "$(hist "supervisor-$2" "supervisor ruling via hold.sh --rule: $3")"
       fi ;;
  esac
}

rule_entry_decide() {
  local id="$1" action="$2" ref="$3" blocker="$5" waiver="$6" author="$7" mode="$8" projected_release="$9" snapshot rc issue stage pr pr_state head result
  RULE_ENTRY_REFUSAL_TEXT=""
  [[ "$action" =~ ^(requeue|reroute|approve|arbiter|recut|reblock|supersede-handoff|ready|close|waiver)$ && -n "$id" ]] || { RULE_ENTRY_REFUSAL_TEXT="usage: scheduler.sh --rule <unit> requeue|reroute|approve|arbiter|recut|reblock|supersede-handoff|ready|close|waiver <ref> [guidance]"; return 64; }
  [[ "$projected_release" == true || "$projected_release" == false ]] || { RULE_ENTRY_REFUSAL_TEXT="rule: invalid projected hold release"; return 64; }
  if [[ "$projected_release" == true && ( "$mode" != check || "$action" != requeue || -z "$waiver" ) ]]; then RULE_ENTRY_REFUSAL_TEXT="rule: projected hold release is only valid for a checked size-waiver requeue"; return 64; fi
  [[ "$action" != waiver || -n "$waiver" ]] || { RULE_ENTRY_REFUSAL_TEXT="rule: waiver needs --size-waiver <max_lines>"; return 64; }
  if [[ -n "$waiver" && "$action" != requeue && "$action" != waiver ]]; then RULE_ENTRY_REFUSAL_TEXT="rule: --size-waiver goes with --requeue, or alone on an implement, *-pending or blocked* unit"; return 64; fi
  if gh_rate_limit_active graphql >/dev/null 2>&1; then RULE_ENTRY_REFUSAL_TEXT="rule: GitHub GraphQL backoff is active"; return 75; fi
  snapshot="$(jqf -c --arg id "$id" '[.units[] | select(.id == $id)][0] // empty' "$UNITS" 2>/dev/null)" || { RULE_ENTRY_REFUSAL_TEXT="rule: could not read units for $id"; return 75; }
  if [[ -z "$snapshot" && ( -e "$UNITS_ARCHIVE" || -L "$UNITS_ARCHIVE" ) ]]; then
    [[ -r "$UNITS_ARCHIVE" ]] || { RULE_ENTRY_REFUSAL_TEXT="rule: could not read archived units for $id"; return 75; }
    snapshot="$(jqf -c --arg id "$id" '[.units[] | select(.id == $id)][0] // empty' "$UNITS_ARCHIVE" 2>/dev/null)" || { RULE_ENTRY_REFUSAL_TEXT="rule: could not read archived units for $id"; return 75; }
  fi
  [[ -n "$snapshot" ]] || { RULE_ENTRY_REFUSAL_TEXT="rule: no unit $id"; return 1; }
  local RULE_ENTRY_UNIT_ID="$id" RULE_ENTRY_UNIT_SNAPSHOT="$snapshot"
  stage="$(unit_field "$id" .stage)" || { RULE_ENTRY_REFUSAL_TEXT="rule: could not read unit $id"; return 75; }
  if [[ -n "$waiver" ]]; then
    if [[ "$action" == waiver && ! ( "$stage" == implement* || "$stage" == *-pending || "$stage" == blocked* ) ]]; then RULE_ENTRY_REFUSAL_TEXT="rule: --size-waiver alone needs an implement, *-pending or blocked* unit; $id is in $stage, use --requeue"; return 1; fi
    result="$(size_waiver_range_check "$waiver" 2>&1)" || { RULE_ENTRY_REFUSAL_TEXT="$result"; return 1; }
    [[ -n "$author" ]] || { RULE_ENTRY_REFUSAL_TEXT="rule: --size-waiver needs the ruling comment author"; return 1; }
  fi
  case "$action" in
    reblock)
      issue="${blocker:-$(unit_field "$id" '.blocked_on // empty')}"
      [[ "$issue" =~ ^[0-9]+$ ]] || { RULE_ENTRY_REFUSAL_TEXT="rule: $id has no blocker; pass --blocked-on N"; return 1; }
      ;;
    recut)
      issue="$(unit_field "$id" '.issue // empty')"
      [[ "$issue" =~ ^[0-9]+$ ]] || { RULE_ENTRY_REFUSAL_TEXT="rule: $id has no issue to recut"; return 1; }
      ;;
    close)
      case "$stage" in supervisor-review|parked|blocked-external) ;; *) RULE_ENTRY_REFUSAL_TEXT="rule: $id is in $stage; close needs supervisor-review, parked or blocked-external"; return 1 ;; esac
      pr="$(unit_field "$id" '.pr // empty')"
      if [[ "$pr" =~ ^[1-9][0-9]*$ ]]; then
        pr_state="$(pr_view "$pr" state)" || { RULE_ENTRY_REFUSAL_TEXT="rule: $id PR #$pr state is unreadable; close refused"; return 75; }
        [[ "$pr_state" != OPEN ]] || { RULE_ENTRY_REFUSAL_TEXT="rule: $id has open PR #$pr; close or merge it first"; return 1; }
      fi
      ;;
    reroute)
      if [[ "$stage" == closed ]]; then
        rc=0; closed_unit_route "$id" "$mode" false || rc=$?
        RULE_ENTRY_REFUSAL_TEXT="$(closed_unit_refusal "$id" "$rc" "$mode" false 2>&1)"
        [[ "$rc" == 2 ]] && return 75
        return 1
      fi
      ;;
    requeue)
      if result="$(supervisor_requeue_hard_tokens "$snapshot")"; then
        RULE_ENTRY_REFUSAL_TEXT="rule: $id has $result lifetime fresh tokens against hard token line $TOKEN_PARK_HARD_TOKENS; requeue refused; use hold.sh --rule $id --recut --comment <id>"
        return 1
      fi
      case "$stage" in
        parked|supervisor-review) ;;
        closed)
          rc=0; closed_unit_route "$id" "$mode" "$projected_release" || rc=$?
          if [[ "$rc" == 0 || "$rc" == 3 ]]; then :
          else RULE_ENTRY_REFUSAL_TEXT="$(closed_unit_refusal "$id" "$rc" "$mode" "$projected_release" 2>&1)"; [[ "$rc" == 2 ]] && return 75; return 1
          fi
          ;;
        *) RULE_ENTRY_REFUSAL_TEXT="rule: $id is in $stage; use --reroute to move it"; return 1 ;;
      esac
      ;;
    supersede-handoff)
      [[ "$ref" =~ issuecomment-([1-9][0-9]*)$ ]] || { RULE_ENTRY_REFUSAL_TEXT="rule: supersede-handoff requires an issuecomment URL"; return 64; }
      pr="$(unit_field "$id" '.pr // empty')"
      if [[ ! "$pr" =~ ^[1-9][0-9]*$ ]]; then
        [[ "$id" =~ ^pr-([1-9][0-9]*)$ ]] || { RULE_ENTRY_REFUSAL_TEXT="rule: $id has no PR head to supersede the handoff snapshot"; return 1; }
        pr="${BASH_REMATCH[1]}"
      fi
      head="$(pr_view "$pr" headRefOid)" || { RULE_ENTRY_REFUSAL_TEXT="rule: could not read the current head of PR #$pr"; return 75; }
      [[ "$head" =~ $SHA_RE ]] || { RULE_ENTRY_REFUSAL_TEXT="rule: PR #$pr has no valid current head"; return 1; }
      ;;
  esac
  return 0
}

rule_entry() {
  local id="$1" action="$2" mode="$8" projected_release="$9" rc
  local CLOSED_UNIT_RULE_READ=true
  [[ "$mode" == apply || "$mode" == check ]] || { echo "usage: scheduler.sh --rule-check <unit> <action> <ref> [guidance]" >&2; return 64; }
  rc=0; rule_entry_decide "$id" "$action" "$3" "$4" "$5" "$6" "$7" "$mode" "$projected_release" || rc=$?
  if (( rc != 0 )); then
    if [[ "$mode" == check && "$rc" == 1 ]]; then printf 'would refuse: %s\n' "$RULE_ENTRY_REFUSAL_TEXT"; return 1; fi
    echo "$RULE_ENTRY_REFUSAL_TEXT" >&2
    return "$rc"
  fi
  if [[ "$mode" == check ]]; then printf 'would-apply scheduler.sh --rule %s --%s\n' "$id" "$action"; return 0; fi
  rule_entry_apply "$id" "$action" "$3" "$4" "$5" "$6" "$7"
}
