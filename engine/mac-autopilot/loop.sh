#!/usr/bin/env bash
unset CLAUDECODE
# autopilot 常驻 loop：每 tick_seconds（默认 120s）一拍慢 scheduler（GitHub 环节：登记→派发→门禁→合并→发布）；
# 慢 tick 同时有本地补派循环（#4628：每 30 秒或 worker 退出后触发）；每 15 拍跑一次可选 watcher。
# 由 systemd 单元（zenoforge-autopilot-scheduler）或 start.sh 托管。
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$HERE/runtime-env.sh"
source "$HERE/../lib.d/scheduler-model-override.sh"
source "$HERE/config-reconcile.sh"
A="$MAC_AUTOPILOT_RUNTIME_DIR"
LIVE="$MAC_AUTOPILOT_SUPERVISOR_DIR/autopi-live"
# 一拍有上限：2026-10-21 22:25 一拍在纯 bash 里处理 50MB 日志转了 17 分钟，期间不派活、不合并、不发布，也没人知道（L76）。
# 历史最长正常拍 1032 秒。--foreground 只终止 scheduler 本身；worker/land 都 setsid 自成进程组，不受影响。
run_tick() {
  local rc=0
  timeout --foreground -k 30 "${AUTOPI_TICK_LIMIT_SECONDS:-1800}" bash "$LIVE/scheduler.sh" >> "$A/loop.out" 2>&1 || rc=$?
  if (( rc == 124 || rc == 137 )); then
    # The one line is also the alert (waste.md), so a kill names its phase and the finished ones without a log read.
    echo "[$(date -u +%FT%TZ)] TICK-TIMEOUT scheduler tick killed after ${AUTOPI_TICK_LIMIT_SECONDS:-1800}s in phase $(cat "$A/.tick-phase" 2>/dev/null || echo unknown) after done: $(paste -sd, "$A/.tick-phases" 2>/dev/null || echo none); the next tick clears the stale lock" \
      | scheduler_log_tee "$A/scheduler.log" >> "$A/alerts/waste.md"
  fi
  (( rc == 75 )) && return 75 # another tick holds .scheduler.lock: loop_cycle retries soon instead of waiting a whole window
  return 0
}
# 补派 tick（#4628）：单独限时，避免本地 clone/dispatch 卡住 refill controller。
# rc 75 = 台账锁被占（#541）：一行可数的 refused 日志，60 秒最多一条。节流状态就是日志里上一条的
# 时间戳（run_refill 在子壳里跑，变量不跨次），不新增文件。
refill_refused_log() {
  local last ts holder
  last="$(grep -F 'refill refused: scheduler lock busy' "$A/scheduler.log" 2>/dev/null | tail -n 1)"
  if [[ "$last" =~ ^\[([0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2})Z\] ]] \
    && ts="$(date -u -d "${BASH_REMATCH[1]}Z" +%s 2>/dev/null)" \
    && (( $(date -u +%s) - ts < 60 )); then
    return 0
  fi
  holder="$(cut -f2 "$A/.scheduler.lock/holder-phase" 2>/dev/null || true)"
  scheduler_log_append "$A/scheduler.log" "[$(date -u +%FT%TZ)] refill refused: scheduler lock busy holder=${holder:-unknown}"
}
run_refill() {
  local rc=0
  timeout --foreground -k 30 "${AUTOPI_REFILL_LIMIT_SECONDS:-300}" bash "$LIVE/scheduler.sh" --refill >> "$A/loop.out" 2>&1 || rc=$?
  (( rc != 75 )) || { refill_refused_log; return 75; } # shared scheduler lock is busy; keep the refill due and retry on the next poll
  if (( rc == 124 || rc == 137 )); then
    echo "[$(date -u +%FT%TZ)] REFILL-TIMEOUT refill tick killed after ${AUTOPI_REFILL_LIMIT_SECONDS:-300}s in phase $(cat "$A/.refill-phase" 2>/dev/null || echo unknown); the next tick clears the stale lock" \
      | scheduler_log_tee "$A/scheduler.log" >> "$A/alerts/waste.md"
  fi
  return 0
}
# Dashboard data on its own cadence, not the tick's: a full tick takes 730-920s and gen_dashboard runs only at its end, so the page
# aged past bell.sh's 900s stale line. A detached `--views dashboard` owns VIEWS_LOCK (overlaps skip themselves), so this never blocks the poll.
launch_dashboard_views() {
  local every="${AUTOPI_DASHBOARD_SECONDS:-180}" live
  [[ "$every" =~ ^[0-9]+$ ]] && (( every >= 30 )) || every=180
  DASH_NEXT="${DASH_NEXT:-$((SECONDS + every))}" # first run one cadence after loop start: the tick-end full run covers the start
  (( SECONDS >= DASH_NEXT )) || return 0
  DASH_NEXT=$((SECONDS + every))
  live="$(cd -- "$LIVE" && pwd -P)" || return 1
  setsid python3 "$live/dashboard_views.py" dashboard >> "$A/views.log" 2>&1 < /dev/null &
}
# ci_admission as its own station (scheduler.sh --ci-admission): a free CI slot must not wait on the 20+ minute tick or the 300 s refill.
# The scheduler holds its own lock and a pass still running makes a new one exit at once, so this only paces the launches. The
# tick skips ci_admission while a pass started recently, and runs it again if this loop is an older one that never launches it.
launch_ci_admission() {
  local every="${AUTOPI_CI_ADMISSION_SECONDS:-120}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every >= 30 )) || every=120
  CI_ADMISSION_NEXT="${CI_ADMISSION_NEXT:-$((SECONDS + every))}" # like the dashboard: the first pass is one cadence after loop start, the tick covers the gap
  (( SECONDS >= CI_ADMISSION_NEXT )) || return 0
  CI_ADMISSION_NEXT=$((SECONDS + every))
  setsid timeout -k 30 "${AUTOPI_CI_ADMISSION_KILL_SECONDS:-600}" bash "$LIVE/scheduler.sh" --ci-admission >> "$A/loop.out" 2>&1 < /dev/null &
}
# The merge lane as its own station (scheduler.sh --merge): a CLEAN PR must not wait for a refill that spent its budget on dispatch, or for a tick that is
# killed before its merge phase (no pass 10:11Z-, 2026-11-08). Same pacing as the CI station: the merge-lane flock makes an overlapping pass skip itself,
# so this only spaces the launches. The refill and the tick merge themselves while no pass started recently (an older loop, or a stuck station).
launch_merge_station() {
  local every="${AUTOPI_MERGE_STATION_SECONDS:-60}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every >= 30 )) || every=60
  MERGE_STATION_NEXT="${MERGE_STATION_NEXT:-$((SECONDS + every))}"
  (( SECONDS >= MERGE_STATION_NEXT )) || return 0
  MERGE_STATION_NEXT=$((SECONDS + every))
  setsid timeout -k 30 "${AUTOPI_MERGE_STATION_KILL_SECONDS:-600}" bash "$LIVE/scheduler.sh" --merge >> "$A/loop.out" 2>&1 < /dev/null &
}
launch_gh_budget_sampler() {
  local every="${AUTOPI_GH_BUDGET_SAMPLE_SECONDS:-60}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every >= 30 )) || every=60
  GH_BUDGET_SAMPLE_NEXT="${GH_BUDGET_SAMPLE_NEXT:-$SECONDS}"
  (( SECONDS >= GH_BUDGET_SAMPLE_NEXT )) || return 0
  GH_BUDGET_SAMPLE_NEXT=$((SECONDS + every))
  setsid timeout -k 5 20 bash "$LIVE/gh-budget-sampler.sh" >> "$A/loop.out" 2>&1 < /dev/null &
}
# The harvest group as its own station (scheduler.sh --harvest-station): finished workers must not wait for the 800-1500 s tick.
# Same pacing as the CI station: the scheduler holds its own lock, so this only spaces the launches, and the tick harvests itself
# while no pass started recently (this loop is an older one, or the station is stuck).
launch_harvest_station() {
  local force="${1:-false}"
  local every="${AUTOPI_HARVEST_STATION_SECONDS:-60}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every >= 30 )) || every=60
  HARVEST_STATION_NEXT="${HARVEST_STATION_NEXT:-$((SECONDS + every))}"
  [[ "$force" == true ]] || (( SECONDS >= HARVEST_STATION_NEXT )) || return 0
  HARVEST_STATION_NEXT=$((SECONDS + every))
  setsid timeout -k 30 "${AUTOPI_HARVEST_STATION_KILL_SECONDS:-600}" bash "$LIVE/scheduler.sh" --harvest-station >> "$A/loop.out" 2>&1 < /dev/null &
}
launch_dispatch_station() {
  local force="${1:-false}"
  local every="${AUTOPI_DISPATCH_STATION_SECONDS:-30}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every >= 5 )) || every=30
  DISPATCH_STATION_NEXT="${DISPATCH_STATION_NEXT:-$((SECONDS + every))}"
  [[ "$force" == true ]] || (( SECONDS >= DISPATCH_STATION_NEXT )) || return 0
  DISPATCH_STATION_NEXT=$((SECONDS + every))
  setsid timeout -k 30 "${AUTOPI_DISPATCH_STATION_KILL_SECONDS:-600}" bash "$LIVE/scheduler.sh" --dispatch-station >> "$A/loop.out" 2>&1 < /dev/null &
}
wake_worker_stations() {
  local signature="$1"
  if [[ -z "$signature" ]]; then WORKER_STATION_WAKE_SIGNATURE=""; return 0; fi
  [[ "$signature" != "${WORKER_STATION_WAKE_SIGNATURE:-}" ]] || return 0
  WORKER_STATION_WAKE_SIGNATURE="$signature"
  launch_harvest_station true
  launch_dispatch_station true
}
# The intake existing walk as its own station (scheduler.sh --existing-walk): units already in the ledger must not wait for the tick to be walked
# through intake's handoff block. Same pacing and fallback as the harvest station; the tick walks itself while no pass started recently.
launch_existing_walk() {
  local every="${AUTOPI_EXISTING_WALK_SECONDS:-60}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every >= 30 )) || every=60
  EXISTING_WALK_NEXT="${EXISTING_WALK_NEXT:-$((SECONDS + every))}"
  (( SECONDS >= EXISTING_WALK_NEXT )) || return 0
  EXISTING_WALK_NEXT=$((SECONDS + every))
  setsid timeout -k 30 "${AUTOPI_EXISTING_WALK_KILL_SECONDS:-600}" bash "$LIVE/scheduler.sh" --existing-walk >> "$A/loop.out" 2>&1 < /dev/null &
}
# The priority judge runs beside intake; per-issue claims protect the tick's stale-station fallback.
launch_intake_judge() {
  local every="${AUTOPI_INTAKE_JUDGE_SECONDS:-60}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every >= 30 )) || every=60
  INTAKE_JUDGE_NEXT="${INTAKE_JUDGE_NEXT:-$((SECONDS + every))}"
  (( SECONDS >= INTAKE_JUDGE_NEXT )) || return 0
  INTAKE_JUDGE_NEXT=$((SECONDS + every))
  setsid timeout -k 30 "${AUTOPI_INTAKE_JUDGE_KILL_SECONDS:-1200}" bash "$LIVE/scheduler.sh" --intake-judge >> "$A/loop.out" 2>&1 < /dev/null &
}
# The dependency release as its own station (scheduler.sh --release-deps): blocked units must not wait for the 800-1500 s tick to be freed.
# Same pacing and fallback as the existing-walk station; the tick runs the pass itself while no pass started recently.
launch_release_deps() {
  local every="${AUTOPI_RELEASE_DEPS_SECONDS:-60}"
  [[ "$every" =~ ^[0-9]+$ ]] && (( every >= 30 )) || every=60
  RELEASE_DEPS_NEXT="${RELEASE_DEPS_NEXT:-$((SECONDS + every))}"
  (( SECONDS >= RELEASE_DEPS_NEXT )) || return 0
  RELEASE_DEPS_NEXT=$((SECONDS + every))
  setsid timeout -k 30 "${AUTOPI_RELEASE_DEPS_KILL_SECONDS:-600}" bash "$LIVE/scheduler.sh" --release-deps >> "$A/loop.out" 2>&1 < /dev/null &
}
# #4628: the slow tick runs beside the refill controller. The scheduler yields the same ledger lock
# around slow GitHub phases; a busy refill returns 75 and is retried five seconds later. Refills run
# in the background so this five-second loop keeps launching the independent stations while they run.
refill_running() {
  local pid
  [[ -n "${REFILL_PID:-}" ]] || return 1
  while IFS= read -r pid; do [[ "$pid" == "$REFILL_PID" ]] && return 0; done < <(jobs -pr)
  return 1
}
refill_window() { # seconds [slow-tick-pid]：慢 tick 存活期间，或下一拍前的补派窗口
  local cadence="${AUTOPI_REFILL_SECONDS:-30}" signature rc resource_signal started=$SECONDS
  REFILL_SINCE="${REFILL_SINCE:-0}"
  REFILL_LAST_EXIT="${REFILL_LAST_EXIT:-}"
  REFILL_PID="${REFILL_PID:-}"
  REFILL_ACTIVE_SIGNATURE="${REFILL_ACTIVE_SIGNATURE:-}"
  REFILL_RESOURCE_WINDOW="${REFILL_RESOURCE_WINDOW:-}"
  while :; do
    if [[ -n "${2:-}" ]]; then
      pid_running "$2" || break
    else
      # wall clock, not summed sleeps: run_refill time inside the window used to stretch the idle gap past tick_seconds (#4686)
      (( SECONDS - started < $1 )) || break
    fi
    sleep 5; REFILL_SINCE=$((REFILL_SINCE + 5))
    launch_dashboard_views
    launch_ci_admission
    launch_merge_station
    launch_gh_budget_sampler
    launch_harvest_station
    launch_dispatch_station
    launch_existing_walk
    launch_intake_judge
    launch_release_deps
    signature="$(exited_worker_signature "$A/workers.json")"
    wake_worker_stations "$signature"
    [[ -n "$signature" ]] || REFILL_LAST_EXIT=""
    if [[ -n "$REFILL_PID" ]] && ! refill_running; then
      rc=0; wait "$REFILL_PID" || rc=$?
      REFILL_PID=""
      if (( rc != 75 )); then
        REFILL_SINCE=0
        [[ -z "$REFILL_ACTIVE_SIGNATURE" ]] || REFILL_LAST_EXIT="$REFILL_ACTIVE_SIGNATURE"
      fi
      REFILL_ACTIVE_SIGNATURE=""
    fi
    resource_signal=""
    if [[ -z "$REFILL_PID" && -n "${AUTOPI_RESOURCE_SAMPLE_FILE:-}" ]] && (( REFILL_SINCE >= 5 )); then
      resource_signal="$(python3 "$LIVE/scheduler.d/resource-capacity.py" probe "$AUTOPI_RESOURCE_SAMPLE_FILE" 2>/dev/null || true)"
    fi
    if [[ -z "$REFILL_PID" ]] && { [[ -n "$signature" && "$signature" != "$REFILL_LAST_EXIT" ]] || (( REFILL_SINCE >= cadence )) || [[ "$resource_signal" == urgent:* && "$resource_signal" != "$REFILL_RESOURCE_WINDOW" ]]; }; then
      [[ "$resource_signal" != urgent:* ]] || REFILL_RESOURCE_WINDOW="$resource_signal"
      REFILL_ACTIVE_SIGNATURE="$signature"
      run_refill & REFILL_PID=$!
    fi
  done
}
exited_worker_signature() {
  local pid
  while IFS= read -r pid; do
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || continue
    pid_running "$pid" || printf '%s\n' "$pid"
  done < <(jq -r '.workers[]? | select(.harvested != true) | .pid' "$1" 2>/dev/null) | sort -n | paste -sd, -
}
pid_running() { # read /proc directly: the 5s refill poll spawned one ps per worker (~14/s, 10-29 load 39)
  pid_live "$1" # proc.sh: that /proc read on Linux, ps on macOS
}
# 落到 main 的机制改动下一拍就生效（维护者：非产品代码做完马上生效）：run-tick 每拍 fast-forward 源 checkout，
# 它的 HEAD 变了就发布 pinned 版本并切换 live 指针。10-22 之前只能手工 start.sh --sync-only，修好的 advisor 与冷却晚生效一小时。
sync_from_main_report_failure() {
  local engine_dir="$1" key="$2" message="$3"
  if ! AGENT_HOME="$AGENT_HOME" ZF_ENGINE_DIR="$engine_dir" ZF_REPO_DIR="$MAC_AUTOPILOT_ROOT" \
    bash -c 'source "$ZF_ENGINE_DIR/lib.sh" && supervisor_inbox_append_once "$1" "$2"' \
      sync-from-main "$key" "$message"; then
    echo "sync_from_main: supervisor inbox append failed for $key" >> "$A/loop.out"
  fi
}
sync_from_main() {
  local src="$MAC_AUTOPILOT_ROOT/engine/mac-autopilot" head
  local active_engine_sha engine_dir failed_key failed_key_file failed_key_temp failure_report_key failure_report_message sync_status=0
  # Immutable 部署在 checkout 里不留 engine 副本（版本目录 + engine-live 才是部署物，2026-10-30 起）：这里的
  # 早退让 .synced-head 冻结在旧 head，每拍空转。没有 checkout 副本时，用 live runtime 自己的 start.sh 同步
  # （经 ZF_ENGINE_DIR 走 engine-versions 版本目录）。
  [[ -f "$src/start.sh" ]] || src="$LIVE"
  [[ -f "$src/start.sh" ]] || return 0
  head="$(git -C "$MAC_AUTOPILOT_ROOT" rev-parse HEAD 2>/dev/null)" || return 0
  engine_dir="$HERE/.."
  active_engine_sha="$(bash "$engine_dir/engine-pin.sh" current 2>/dev/null || true)"
  failed_key_file="$A/.sync-failed-key"
  failed_key="$head"
  if [[ -n "$active_engine_sha" ]]; then
    failed_key="$head:$active_engine_sha"
    [[ "$(cat "$failed_key_file" 2>/dev/null || true)" == "$failed_key" ]] && return 0
  fi
  [[ "$head" == "$(cat "$A/.synced-head" 2>/dev/null)" ]] && return 0
  if bash "$src/start.sh" --sync-only >> "$A/loop.out" 2>&1; then
    echo "$head" > "$A/.synced-head"
    rm -f -- "$failed_key_file"
    scheduler_log_append "$A/scheduler.log" "[$(date -u +%FT%TZ)] SYNC runtime from main $head"
  else
    sync_status=$?
    if [[ -n "$active_engine_sha" ]]; then
      failed_key_temp="$failed_key_file.tmp.$$"
      if ! printf '%s\n' "$failed_key" > "$failed_key_temp" \
        || ! mv -f -- "$failed_key_temp" "$failed_key_file"; then
        rm -f -- "$failed_key_temp"
        scheduler_log_append "$A/scheduler.log" "[$(date -u +%FT%TZ)] SYNC-FAIL could not persist failed key=$failed_key"
      fi
    fi
    scheduler_log_append "$A/scheduler.log" "[$(date -u +%FT%TZ)] SYNC-FAIL runtime from main key=$failed_key rc=$sync_status"
    failure_report_key="sync-from-main-failed:$failed_key"
    failure_report_message="SYNC-FAIL runtime from main key=$failed_key rc=$sync_status"
    if [[ -z "$active_engine_sha" ]]; then
      failure_report_key=sync-from-main-pin-unknown
      failure_report_message="SYNC-FAIL runtime from main pin=unknown rc=$sync_status"
    fi
    sync_from_main_report_failure "$engine_dir" "$failure_report_key" \
      "$failure_report_message"
  fi
}
# A full tick that found the scheduler lock held (exit 75) did nothing. Waiting out a whole tick window after it made the gap a multiple of
# 120 s (2026-11-14: tick_gap_p50 492 s, full tick median 160 s). Retry after this many seconds instead (floor 5).
tick_lock_retry_seconds() {
  local s="${AUTOPI_TICK_LOCK_RETRY_SECONDS:-15}"
  [[ "$s" =~ ^[0-9]+$ ]] && (( s >= 5 )) || s=15
  printf '%s' "$s"
}
# One full tick plus the wait before the next. A real tick waits the tick window. A lock-held skip waits the retry, unless PAUSE is set:
# a paused loop keeps the window. The first skip of a run of skips is logged, then every tenth.
loop_cycle() {
  local slow_pid slow_rc=0 tick wait_for
  run_tick & slow_pid=$!
  tick="$(scheduler_config_json "$HERE/.." "$A/config.json" | jq -r '.tick_seconds // 120' 2>/dev/null)"
  [[ "$tick" =~ ^[0-9]+$ ]] && (( tick >= 30 )) || tick=120
  refill_window 0 "$slow_pid"
  wait "$slow_pid" || slow_rc=$?
  wait_for="$tick"
  if (( slow_rc == 75 )); then
    LOCK_SKIPS=$(( ${LOCK_SKIPS:-0} + 1 ))
    [[ -e "${AUTOPILOT_PAUSE_FILE:-$AGENT_HOME/PAUSE}" ]] || wait_for="$(tick_lock_retry_seconds)"
    (( LOCK_SKIPS == 1 || LOCK_SKIPS % 10 == 0 )) \
      && scheduler_log_append "$A/scheduler.log" "[$(date -u +%FT%TZ)] loop: full tick skipped, scheduler lock held ($LOCK_SKIPS in a row); next try in ${wait_for}s"
  else
    LOCK_SKIPS=0
  fi
  refill_window "$wait_for"
}
[[ "${AUTOPI_LOOP_LIBRARY_ONLY:-false}" == true ]] && return 0
loop_start_checksum="$(cksum "$LIVE/loop.sh" 2>/dev/null)"
bash "$HERE/wait-scheduler-lock.sh" || : # a restart keeps the old tick (KillMode=process); do not start a tick that must skip on its lock
scheduler_model_publish "$A" "${CODEX_MODEL:-}" || echo "scheduler model snapshot unavailable" >> "$A/loop.out"
n=0
while true; do
  if [[ "$(cksum "$LIVE/loop.sh" 2>/dev/null || :)" != "$loop_start_checksum" ]]; then
    if [[ -n "${REFILL_PID:-}" ]]; then
      while refill_running; do sleep 1; done
      wait "$REFILL_PID" || :
    fi
    scheduler_log_append "$A/scheduler.log" "[$(date -u +%FT%TZ)] loop: autopi-live/loop.sh changed since start, exiting for systemd to restart"
    exit 0
  fi
  sync_from_main
  loop_cycle
  n=$((n+1))
  watcher="$MAC_AUTOPILOT_SUPERVISOR_DIR/watcher/watch.sh"
  if (( n % 15 == 0 )) && [[ -f "$watcher" ]]; then
    bash "$watcher" >> "$A/loop.out" 2>&1
  fi
done
