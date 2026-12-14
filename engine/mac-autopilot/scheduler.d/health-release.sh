declare -F hand_priority_state_file >/dev/null 2>&1 || source "$(dirname -- "${BASH_SOURCE[0]}")/../../dispatch-load-guard.sh"
declare -F slow_call_yield >/dev/null 2>&1 || source "$(dirname -- "${BASH_SOURCE[0]}")/lock-free-calls.sh"; declare -F cpu_snapshot >/dev/null 2>&1 || source "$(dirname -- "${BASH_SOURCE[0]}")/cpu-profile.sh"

# 每拍按 NODE-HEALTH.md 的标准给各环节打分：快照写 node-health.txt，UNHEALTHY 写 alerts/node-health.md（每指标每小时一次）；
# 持续 3 小时 UNHEALTHY 的指标自动开/续 pipeline-system issue，由流水线自己修（maintainer 2026-10-20：系统要自己发现并报告异常）。
# flow.* 流动指标越过缺陷阈值时另发一条 supervisor inbox 事件（每越限一次只发一条，#4366）；常规采样只进 dashboard。
node_health_remove_dead_stages() {
  local pending name owner
  for pending in "$A"/node-health.json.quota-*; do
    [[ -e "$pending" ]] || continue
    name="${pending##*/}"
    if [[ "$name" =~ ^node-health\.json\.quota-([1-9][0-9]*)([.-]|$) ]]; then
      owner="${BASH_REMATCH[1]}"
      kill -0 "$owner" 2>/dev/null && continue
    fi
    rm -f -- "$pending" || return 1
  done
}
run_node_health() {
  [[ -f "$HERE/node_health.py" ]] || return 0
  local work=(--file-issues --inbox); [[ ! -e "$PAUSE_FILE" ]] || work=() # paused: score only, open no issues or inbox events
  local tick_limit="${AUTOPI_TICK_LIMIT_SECONDS:-1800}" budget detail rc=0 reason pending cleanup_error="" stage="" deadline_budget
  node_health_remove_dead_stages || cleanup_error="stage cleanup failed"
  budget=$((tick_limit - SECONDS - 60))
  if [[ -n "${AUTOPI_DASHBOARD_DEADLINE_MONOTONIC:-}" ]]; then
    deadline_budget="$(python3 -c 'import sys,time
try:
 print(int(float(sys.argv[1]) - time.monotonic()) - 60)
except (OverflowError, ValueError):
 print(0)' "$AUTOPI_DASHBOARD_DEADLINE_MONOTONIC")"
    (( deadline_budget < budget )) && budget="$deadline_budget"
  fi
  if (( budget <= 0 )); then
    say "node health scoring skipped: budget exhausted elapsed=${SECONDS}s limit=${tick_limit}s"
  elif ! stage="$(mktemp "$A/node-health.json.quota-$BASHPID.XXXXXX" 2>>"$A/autopilot.err")"; then
    say "node health scoring failed: stage creation failed"
  else
    detail="$(ZF_NODE_HEALTH_STAGE="$stage" timeout --foreground --signal=TERM --kill-after=30 "${budget}s" \
      python3 "$HERE/quota_spend.py" --runtime "$A" --hours 5 --alert "${work[@]}" --json "$A/node-health.json" \
      2>&1 > "$A/node-health.txt")" || rc=$?
    [[ -z "$detail" ]] || printf '%s\n' "$detail" >> "$A/autopilot.err"
    if (( rc != 0 )); then
      reason="${detail##*$'\n'}"
      case "$rc" in
        124) reason="timed out after ${budget}s" ;;
        137) reason="exit status 137 (SIGKILL or equivalent; source unknown)" ;;
        *) [[ -n "$reason" ]] || reason="exit status $rc" ;;
      esac
      if [[ -s "$stage" ]] && jq -e 'type == "object" and (.generated_at | type == "string") and (.metrics | type == "array")' "$stage" >/dev/null 2>&1; then
        if ! mv -f -- "$stage" "$A/node-health.json"; then
          reason="$reason; scored stage replacement failed"
        fi
      fi
    fi
    for pending in "$stage"*; do
      [[ -e "$pending" ]] || continue
      rm -f -- "$pending" || cleanup_error="stage cleanup failed"
    done
    if (( rc != 0 )); then
      [[ -z "$cleanup_error" ]] || reason="$reason; $cleanup_error"
      say "node health scoring failed rc=$rc: $reason"
    elif [[ -n "$cleanup_error" ]]; then
      say "node health scoring failed: $cleanup_error"
    fi
  fi
  # Per-station throughput, stall and admission gaps (NODE-HEALTH.md "Stations"); STALLED lines go to the same alerts/node-health.md.
  if [[ -f "$HERE/station_health.py" ]]; then
    python3 "$HERE/station_health.py" --runtime "$A" --pause-file "$PAUSE_FILE" --alert 2>>"$A/autopilot.err" || say "station health failed"
  fi
  # CI 花费采样要逐个取 job（首次几百次 API 调用）：每 30 分钟在后台跑一次，不占调度拍。
  # 没有 pid 文件时不能退成 kill -0 0：0 是本进程组，永远成功，采样就永远不启动（L71 体检时 CI 浪费一直 NO-DATA）。
  local cs_pid cs_log="$A/ci-spend.log" cs_limit="${ZF_CI_SPEND_LOG_MAX_BYTES:-5242880}"
  cs_pid="$(cat "$A/.ci-spend.pid" 2>/dev/null || true)"
  if [[ -f "$HERE/ci_spend.py" ]] && ! { [[ "$cs_pid" =~ ^[1-9][0-9]*$ ]] && kill -0 "$cs_pid" 2>/dev/null; } \
    && [[ -z "$(find "$A" -maxdepth 1 -name ci-spend.json -mmin -30 2>/dev/null)" ]]; then
    if [[ -f "$cs_log" ]] && (( $(wc -c < "$cs_log") > cs_limit )); then
      mv -f -- "$cs_log" "$cs_log.1" || { say "CI spend log rotation failed"; return 0; }
    fi
    (cd "$ROOT" && exec setsid python3 "$HERE/ci_spend.py" --runtime "$A" --hours 5 --engine-repo "${ZF_ENGINE_REPO:-ZenoWangzy/zenoforge}") >> "$cs_log" 2>&1 < /dev/null &
    echo $! > "$A/.ci-spend.pid"
  fi
}
gh_measure_snapshot() {
  local measure_file="${ZF_GH_MEASURE_FILE:-${AGENT_HOME:-${ZF_HOME:-${HOME:-}/.zenoforge}}/measure/gh-calls.tsv}"
  [[ -f "$measure_file" ]] || { printf '0:0:0\n'; return 0; }
  stat -c '%d:%i:%s' "$measure_file" 2>/dev/null || stat -f '%d:%i:%z' "$measure_file" 2>/dev/null
}
log_gh_service_unreachable() {
  local measure_file="${ZF_GH_MEASURE_FILE:-${AGENT_HOME:-${ZF_HOME:-${HOME:-}/.zenoforge}}/measure/gh-calls.tsv}"
  local snapshot="${1:-}" unit summary alert_file stamp hour marker
  [[ "$snapshot" =~ ^[0-9]+:[0-9]+:[0-9]+$ ]] || return 0
  [[ -s "$measure_file" ]] || return 0
  unit="${ZF_GH_MEASURE_UNIT:-$(sed -n 's#.*/\([^/]*\.\(service\|scope\)\)$#\1#p' /proc/self/cgroup 2>/dev/null | tail -1)}"
  unit="${unit:-?}"
  [[ "$unit" != '?' ]] || return 0
  summary="$(python3 "$(dirname -- "${BASH_SOURCE[0]}")/../../gh-measure/summary.py" service-failures "$measure_file" "$unit" "$snapshot")" || return 0
  [[ -n "$summary" ]] || return 0
  say "GitHub unreachable from this service: $summary"
  alert_file="$A/alerts/node-health.md"
  mkdir -p "$A/alerts" || return 0
  stamp="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  hour="${stamp:0:13}"
  marker="NODE-GITHUB-UNREACHABLE service=$unit"
  (
    flock -x 9 2>/dev/null || exit 0
    if ! awk -v hour="[$hour" -v marker="$marker" 'index($0, hour) && index($0, marker) { found = 1 } END { exit !found }' "$alert_file"; then
      printf '[%s] %s %s\n' "$stamp" "$marker" "$summary" >> "$alert_file"
    fi
  ) 9>> "$alert_file" || :
}
# Reliability alert (#425): checks merge-based reverts, falling back to acceptance-based only when absent, plus flow.main_red_hours.
# Alert only: it never changes a limit (zenoforge-no-defensive-limits-2026-11-05). A metric leaves the set only when back to OK;
# WARN, between the two NODE-HEALTH bounds, holds it, so the line does not flap. A missing, stale or unreadable scorecard logs
# nothing. State is the breached set plus the breach-start epoch (since) in reliability-breach.json; each change logs once, and
# the line that clears the set carries secs=<recovery - since>, the ticket's breach-to-recovery time.
log_reliability_breach() {
  local sc="$A/node-health.json" st="$A/reliability-breach.json" prev cur since secs=""
  prev="$(jqf_optional_file "$st" -c '.breached // []' 2>/dev/null)" || prev='[]'
  cur="$(jqf_optional_file "$sc" -c --argjson prev "$prev" --argjson now "$NOW_EPOCH" \
    '(try (.generated_at | fromdateiso8601) catch 0) as $at
     | if $at < $now - 7200 then empty else . as $d |
       ([ $d.metrics[]? | select(.id == "delivery.merge_revert_rate_30d_pct") ][0].id //
        [ $d.metrics[]? | select(.id == "delivery.revert_rate_30d_pct") ][0].id //
        "delivery.merge_revert_rate_30d_pct") as $revert_id
       | [ $revert_id, "flow.main_red_hours" | . as $id
         | ([$d.metrics[]? | select(.id == $id)][0].status // "NO-DATA") as $s
         | select($s == "UNHEALTHY" or ($s == "WARN" and ($prev | index($id)))) | $id ] end' 2>/dev/null)" || cur=""
  [[ -n "$cur" && "$cur" != "$prev" ]] || return 0
  since="$(jqf_optional_file "$st" -r '.since // empty' 2>/dev/null)" || since=""
  [[ "$prev" != '[]' && "$since" =~ ^[0-9]+$ ]] || since="$NOW_EPOCH"
  [[ "$cur" != '[]' ]] || secs=" secs=$((NOW_EPOCH - since))"
  jq -cn --argjson b "$cur" --argjson s "$since" 'if $b == [] then {breached:$b} else {breached:$b, since:$s} end' | write_state "$st"
  say "reliability breach breached=$cur$secs"
}
# A killed tick never prints tick-phases: leave the running phase for loop.sh's TICK-TIMEOUT / REFILL-TIMEOUT line.
# A refill runs beside a full tick, so each keeps its own file.
phase_mark() {
  local f=.tick-phase holder_phase_tmp
  SCHED_LOCK_HOLDER_PHASE="$1"
  if [[ "${SCHED_LOCK_HELD:-false}" == true \
    && "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$BASHPID" ]]; then
    holder_phase_tmp="$SCHED_LOCK/holder-phase.tmp.$BASHPID"
    if printf '%s\t%s\n' "$BASHPID" "$1" > "$holder_phase_tmp" 2>/dev/null \
      && mv -f -- "$holder_phase_tmp" "$SCHED_LOCK/holder-phase" 2>/dev/null; then
      :
    else
      rm -f -- "$holder_phase_tmp" 2>/dev/null || :
    fi
  fi
  [[ "${TICK_LOCAL_REFILL:-false}" != true ]] || f=.refill-phase
  # A station runs beside the tick and shares the file: its phases named the tick's phase in the kill line.
  [[ "${SCHED_STATION:-false}" != true ]] || return 0
  printf '%s\n' "$1" > "$A/$f" || :
}
# One whole-refill budget. The kill counts from the refill's start and no step could see it coming: a preflight that began at 200s died at 300s.
# refill_room <stage> refuses a long step when the seconds spent plus that stage's recent cost pass the limit; a full tick is never refused.
# The cost is the largest of the last 5 measured runs in .refill-stage-cost; a stage with no run yet takes a default.
# It is capped at half the limit, so a refill that has just started always runs the stage and a stale high cost cannot lock it out.
refill_stage_cost() { # stage -> seconds
  local stage="$1" limit="${AUTOPI_REFILL_LIMIT_SECONDS:-300}" secs
  secs="$(awk -v s="$stage" '$1 == s && $2 ~ /^[0-9]+$/ && $2 + 0 > m { m = $2 + 0 } END { print m + 0 }' "$A/.refill-stage-cost" 2>/dev/null)" || secs=0
  if (( secs <= 0 )); then
    case "$stage" in preflight) secs=90 ;; refill_merge_pass) secs=60 ;; *) secs=45 ;; esac
  fi
  (( secs <= limit / 2 )) || secs=$((limit / 2))
  printf '%s\n' "$secs"
}
refill_cost_record() { # stage seconds: refill only; runs under 2s are noise and would push a real cost out of the window
  local f="$A/.refill-stage-cost"
  [[ "${TICK_LOCAL_REFILL:-false}" == true && "$2" =~ ^[0-9]+$ ]] && (( $2 >= 2 )) || return 0
  { cat -- "$f" 2>/dev/null || :; printf '%s %s\n' "$1" "$2"; } \
    | awk '{ line[NR] = $0; key[NR] = $1 } END { for (i = NR; i > 0; i--) if (++seen[key[i]] <= 5) keep[i] = 1; for (i = 1; i <= NR; i++) if (keep[i]) print line[i] }' \
    > "$f.tmp" && mv -f -- "$f.tmp" "$f" || :
}
refill_room() { # stage -> 0 when the stage fits in what is left of the refill, else 1 with one log line
  [[ "${TICK_LOCAL_REFILL:-false}" == true ]] || return 0
  local need limit="${AUTOPI_REFILL_LIMIT_SECONDS:-300}"
  need="$(refill_stage_cost "$1")"
  # 30s short of the kill, as intake's own budget: at 21:11:13Z intake started at 290s with a recorded 9s and was killed at 300s.
  (( SECONDS + need > limit - 30 )) || return 0
  say "refill room refused stage=$1 at ${SECONDS}s need=${need}s limit=${limit}s: it waits for the next refill"
  return 1
}
scheduler_fork_census_mark() {
  [[ -n "${AUTOPI_FORK_CENSUS_MARKERS:-}" ]] || return 0
  { printf '%s\t%s\t%s\t%s\t%s\n' "$EPOCHREALTIME" "$BASHPID" "$1" "$2" "${3:-unknown}" >> "$AUTOPI_FORK_CENSUS_MARKERS"; } 2>/dev/null || :
}
scheduler_fork_census_detach() { scheduler_fork_census_mark detach worker; unset AUTOPI_FORK_CENSUS_MARKERS; }
# Dispatch refreshes itself because running workers may have pushed.
phase() {
  local t0=$SECONDS rc=0 gh_before=0 gh_after=0 gh_delta=0 phase_name="$1" elapsed cpu_before="" CPU_DELTA cg_before cg_delta cg_detail
  SCHEDULER_LOCK_YIELDED=false # stays true after a yield so later snapshot rows are revalidated
  refill_stopped && return 1 # a refused ledger lock wait ended the refill: no later phase runs
  scheduler_fork_census_mark start "$phase_name"
  cpu_snapshot && cpu_before=$CPU_SAMPLE_MS || :
  cgroup_cpu_snapshot; cg_before=$CG_CPU_SAMPLE_USEC
  gh_before="$(tick_gh_calls_count)"
  phase_mark "$phase_name"
  [[ "${TICK_LOCAL_REFILL:-false}" == true || "$phase_name" == dispatch_pending || "$phase_name" == tick_prs_prime ]] || tick_prs_prime || { scheduler_fork_census_mark end "$phase_name"; return 1; }
  "$@" || rc=$?
  cpu_snapshot || :; cpu_delta "$cpu_before" "$CPU_SAMPLE_MS"
  cgroup_cpu_snapshot; cgroup_cpu_delta "$cg_before" "$CG_CPU_SAMPLE_USEC"; cg_delta="$CG_CPU_DELTA"; tick_cgroup_phase_add
  if [[ "$cg_delta" == unknown ]]; then cg_detail='cg=unknown'; else cg_detail="cg=${cg_delta}s"; fi
  scheduler_fork_census_mark end "$phase_name" "$CPU_DELTA"
  elapsed=$((SECONDS - t0))
  gh_after="$(tick_gh_calls_count)"
  (( gh_after >= gh_before )) && gh_delta=$((gh_after - gh_before))
  TICK_PHASE_DETAILS+="${TICK_PHASE_DETAILS:+,}${phase_name}:${elapsed}s/${gh_delta}gh/cpu=${CPU_DELTA}s/${cg_detail}"
  [[ "${TICK_LOCAL_REFILL:-false}" == true || "${SCHED_STATION:-false}" == true ]] || printf '%s\n' "${phase_name}:${elapsed}s/${gh_delta}gh" >> "$A/.tick-phases" || :
  (( elapsed < 5 )) || TICK_PHASES+=" $phase_name=${elapsed}s"
  case "$phase_name" in refill_merge_pass | register_new_issues) refill_cost_record "$phase_name" "$elapsed" ;; esac
  return "$rc"
}
# A refill step that phase() does not wrap: same tick-phases entry, but it runs even after a refused lock wait, as it did before it was timed.
step_timed() { # name command...
  local t0=$SECONDS rc=0 gh_before=0 gh_after=0 gh_delta=0 cpu_before="" CPU_DELTA cg_before cg_delta cg_detail
  scheduler_fork_census_mark start "$1"
  cpu_snapshot && cpu_before=$CPU_SAMPLE_MS || :
  cgroup_cpu_snapshot; cg_before=$CG_CPU_SAMPLE_USEC
  gh_before="$(tick_gh_calls_count)"
  phase_mark "$1"
  "${@:2}" || rc=$?
  cpu_snapshot || :; cpu_delta "$cpu_before" "$CPU_SAMPLE_MS"
  cgroup_cpu_snapshot; cgroup_cpu_delta "$cg_before" "$CG_CPU_SAMPLE_USEC"; cg_delta="$CG_CPU_DELTA"; tick_cgroup_phase_add
  if [[ "$cg_delta" == unknown ]]; then cg_detail='cg=unknown'; else cg_detail="cg=${cg_delta}s"; fi
  scheduler_fork_census_mark end "$1" "$CPU_DELTA"
  gh_after="$(tick_gh_calls_count)"
  (( gh_after >= gh_before )) && gh_delta=$((gh_after - gh_before))
  TICK_PHASE_DETAILS+="${TICK_PHASE_DETAILS:+,}$1:$((SECONDS - t0))s/${gh_delta}gh/cpu=${CPU_DELTA}s/${cg_detail}"
  return "$rc"
}

tick_phases_say() {
  local prefix="$1" suffix="$2" start_usec="$3" cgroup_fields
  cgroup_fields="$(tick_cgroup_fields "$start_usec" "$TICK_CGROUP_PHASE_USEC" "$TICK_CGROUP_PHASE_UNKNOWN")"
  TICK_CGROUP_ACTIVE=false
  say "tick-phases $prefix $cgroup_fields phases=${TICK_PHASE_DETAILS:-none}${suffix:+ $suffix}"
}

stage_slo_watch() {
  local budgets row id stage since key
  budgets="$(jqf -c '.stage_slo_minutes // {"pending":30,"ready-to-merge":120,"landing":60,"supervisor-review":60,"blocked-external":240}' <<<"$CFG")"
  while IFS=$'\t' read -r id stage since key; do
    [[ -n "$id" ]] || continue
    scheduler_lock_yield_between_units || return 1
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]] \
      && ! jqf -e --arg id "$id" --arg stage "$stage" --arg key "$key" \
        'any(.units[]; .id==$id and .stage==$stage and (.slo_alerted // "") != $key
          and (([.history[]? | select(.at != null) | .at] | last // "") as $at | ($stage + "@" + $at)==$key))' "$UNITS" >/dev/null; then
      continue
    fi
    set_unit "$id" ".slo_alerted=$(js "$key")"
    echo "[$STAMP] SLO-BREACH unit=$id stage=$stage waiting ${since}min" >> "$A/alerts/slo.md"
  done < <(jqf -r --argjson b "$budgets" --argjson now "$NOW_EPOCH" '
      .units[] | select(.stage | test("^(closed|landed|merged|done)$") | not)
      | ((.history // []) | map(select(.at != null)) | last | .at // empty) as $at | select($at != null)
      | ($at | sub("\\.[0-9]+"; "") | fromdateiso8601) as $t
      | (if (.stage | endswith("-pending")) then "pending" else .stage end) as $class
      | select($b[$class] != null and ($now - $t) > ($b[$class] * 60))
      | (.stage + "@" + $at) as $key | select((.slo_alerted // "") != $key)
      | "\(.id)\t\(.stage)\t\((($now - $t) / 60) | floor)\t\($key)"' "$UNITS" 2>/dev/null)
  scheduler_lock_yield_between_units || return 1
}

# ---------- 4c. 发布列车：每 15 分钟触发 issue-pipeline 的 release 选择器（单实例） ----------
run_release_train() {
  local train_script="${ZF_RELEASE_TRAIN_SCRIPT:-$HERE/release_train.sh}"
  local engine_dir="${ZF_ENGINE_DIR:-$HERE/..}" repo_dir="${ZF_REPO_DIR:-$ROOT}"
  local config_root="${ZF_CONFIG_ROOT:-$repo_dir/.zenoforge}"
  local lease_script="${ZF_CDP_BROWSER_LEASE_SCRIPT:-$engine_dir/cdp-browser-lease.sh}"
  [[ "$(jqf -r 'if .release_train.enabled == false then "false" else "true" end' <<<"$CFG")" == true ]] || return 0
  if [[ ! -f "$train_script" ]]; then
    # An enabled train with a missing script must be loud: a silent return hid a lost train for days.
    local line="release-train-missing script=$train_script: the release train is enabled but cannot start"
    say "$line"
    (source "$SCHEDULER_AGENT_LIB"; supervisor_inbox_append_once "release-train-missing:$train_script" "$line") \
      || say "release-train-missing alert not delivered"
    return 0
  fi
  [[ ! -f "$A/.release-train" || -n "$(find "$A/.release-train" -mmin +15 2>/dev/null)" ]] || return 0
  systemctl --user is-active --quiet ${UNIT_PREFIX_TRANSIENT}-release-train 2>/dev/null && return 0
  touch "$A/.release-train"
  # 本服务只有大写代理变量；-E 一个未设置的小写名会让 systemd 设成空串，libcurl 优先读小写，
  # 空 https_proxy = 直连被墙的 GitHub（10-22 17:37Z 起委托切片的 git fetch 每次卡 60s 超时）
  local -x http_proxy="${http_proxy:-${HTTP_PROXY:-}}" https_proxy="${https_proxy:-${HTTPS_PROXY:-}}" no_proxy="${no_proxy:-${NO_PROXY:-}}"
  if systemd-run --user --unit ${UNIT_PREFIX_TRANSIENT}-release-train --collect --slice="${ZF_RELEASE_SLICE:-zf-release.slice}" -p RuntimeMaxSec=10800 \
      -E PATH -E HOME -E HTTP_PROXY -E HTTPS_PROXY -E ALL_PROXY -E NO_PROXY \
      -E http_proxy -E https_proxy -E no_proxy -E NODE_USE_ENV_PROXY \
      -E MAC_AUTOPILOT_RUNTIME_DIR="$A" -E MAC_AUTOPILOT_ROOT="$ROOT" \
      -E ZF_ENGINE_DIR="$engine_dir" -E ZF_REPO_DIR="$repo_dir" -E ZF_CONFIG_ROOT="$config_root" \
      -E "ZF_COORD=${ZF_COORD:-off}" -E ZF_COORD_LEASE_SECONDS -E ZF_COORD_RELEASE_LANE_WAIT_SECONDS \
      -E ZF_CDP_BROWSER_LEASE_SCRIPT="$lease_script" \
      -E ZF_RELEASE_TRAIN_SCRIPT="$train_script" -E ZF_RELEASE_TRAIN_LOG="$A/release-train.log" \
      /bin/bash -c 'source "$ZF_ENGINE_DIR/config.sh" || exit 1
source "$ZF_ENGINE_DIR/lib.d/transport.sh" || exit 1
REPO_DIR="$ZF_REPO_DIR"
coord_source_if_enabled
owner="$(coord_new_owner)" || exit $?
wait_seconds="${ZF_COORD_RELEASE_LANE_WAIT_SECONDS:-$COORD_LEASE_SECONDS}"
if coord_lane_acquire release "$owner" "$wait_seconds"; then :; else exit $?; fi
coord_assert_owned lane-release "$owner" || exit $?
if /bin/bash "$ZF_RELEASE_TRAIN_SCRIPT" >> "$ZF_RELEASE_TRAIN_LOG" 2>&1; then status=0; else status=$?; fi
if coord_lane_release release "$owner"; then :; elif (( status == 0 )); then status=3; fi
exit "$status"' >/dev/null 2>&1; then
    say "release train started"
  else
    say "release train launch failed"
  fi
}

# 修 main 单元的共用车道守卫：同 id 幂等；已转人工的旧单元给新的红让位；同一时间只保留一个在途修 main 单元。
main_red_lane_ready() { # unit-id new-red-sha；rc 0 = 可以开新单元
  local id="$1" sha="$2" stale
  jqf -e --arg id "$id" 'any(.units[]; .id == $id)' <(units_history_doc) >/dev/null && return 1
  # 旧 SHA 的修 main 单元已转人工（如只能改 workflow）：新的红不能被它挡住，旧单元作废。
  for stale in $(jqf -r '.units[] | select(.main_red == true and .stage == "supervisor-review") | .id' "$UNITS"); do
    set_unit "$stale" "$(hist superseded "main red again at $sha") | .stage=\"closed\""
    say "main-red unit $stale superseded by a new failure at $sha"
  done
  jqf -e 'any(.units[]; .main_red == true and (.stage | test("^(closed|landed|merged|done)$") | not))' "$UNITS" >/dev/null && return 1
  return 0
}

# main 的门禁工作流红（默认 Pipeline suites；配置了 merge_gate.main_workflow 的仓库是它）：立即开一个修 main 的直落单元（不等 supervisor 5 小时一查；2026-10-19 门禁因此关了 6 小时）。
open_main_red_unit() {
  local status
  if coord_lane_run main-red "${ZF_COORD_MAIN_RED_LANE_WAIT_SECONDS:-120}" open_main_red_unit_owned "$@"; then return 0; else status=$?; fi
  if (( status == 75 )) && [[ "${COORD_LANE_BUSY:-0}" == 1 ]]; then say "main-red lane busy: unit creation deferred"; return 0; fi
  return "$status"
}

open_main_red_unit_owned() {
  local id="main-red-${1:0:9}" failed task attempt="${3:-}" gate_wf
  gate_wf="$(main_gate_workflow)"
  local recovery_session="${AGENT_HOME:-${HOME:-}/.zenoforge}/main-red/$1.json"
  [[ "$attempt" =~ ^[1-9][0-9]*$ ]] || return 0
  if jqf_optional_file "$recovery_session" -e --arg sha "$1" '
    .red_sha == $sha and .red_workflow == "pipeline-suites.yml"
      and (.status == "rerun-requested" or .status == "bisecting"
        or .status == "culprit-found" or .status == "revert-open" or .status == "unattributed")
  ' >/dev/null 2>&1; then
    say "main-red unit $id deferred to the Pipeline suites bisect session"
    return 0
  fi
  main_red_lane_ready "$id" "$1" || return 0
  failed="$(gh run view "$2" --attempt "$attempt" --log-failed 2>/dev/null | grep -oE 'FAILED suite=[^ ]+ exit_code=[^ ]+ first_error=.{0,160}' | sort -u | head -10)"
  task="你是 the product 流水线的实现 subagent。main 的 ${gate_wf} 在 $1 上失败（run $2 attempt ${attempt}），产品合并门禁因此关闭，这是最高优先级。
失败 suite：
${failed:-（日志里没解析出 FAILED suite= 行，用 gh run view $2 --attempt $attempt --log-failed 自查）}
用 gh run view $2 --attempt $attempt --log-failed 看完整失败。根据 CI 日志判断是测试/fixture 跟不上新改动、真实回归，还是 CI 负载下的超时（超时看 engine/run-ci-suites.sh 的 suite_weight_seconds：超时 = 3×权重，按实测刷新）。不在本机或测试 runner 运行测试；修根因、补回归测试，只做静态检查并推送，由 CI 验证。不弱化断言、不删测试。"
  units_update --arg id "$id" --arg sha "$1" --arg task "$task" --arg run "$2" --argjson attempt "$attempt" --arg wf "$(main_gate_workflow)" \
    '.units += [{id:$id, main_red:true, critical:true, ci_sha:$sha, ci_run_id:$run, ci_run_attempt:$attempt, title:("fix red main "+$wf+" at "+$sha[0:9]), stage:"implement-pending", lane:"pr", branch:("agent/"+$id), task:$task, history:[]}]'
  say "main suites red at $1 (run $2) -> opened $id"
  echo "[$STAMP] MAIN-RED unit=$id main=$1 run=$2" >> "$A/alerts/gate.md"
}

# 落地自红的 fast path（2026-10-29 zf-ab 请求）：post-land Pipeline suites 首红，失败 suite 属于
# 最近绿..红 head 窗口内某次落地 changed paths 按 focused-test-paths.mjs 映射出的 suite（含落地直接改的
# 测试文件）时，立即开 fix-forward 单元，不等重跑确认/二分/复现。反例：aec22b350（#4659）改
# ask.cjs，advisor-answer-stall 在 post-land run 40962277656 红，live advisor 坏了约 1 小时才被人工发现。
# post-land run 由 land-direct-main 每次落地 dispatch、去重后只有最新一个跑到完成，红的 head 不一定是
# 罪魁落地本身，所以归属按窗口内逐落地映射。不映射到窗口内任何落地的 suite 不过这里，仍走原有
# 重跑/二分路径。同一落地 SHA + 同一 suite 只开一次（单元 id 幂等）；一拍最多开一个，多个归属单元
# 随后续拍次逐个开出。
open_landed_red_unit() { # red-head-sha run-id attempt
  local head="$1" run="$2" attempt="$3"
  local run_json green_sha candidates c mapped row s owner="" suite="" first_error id repo url task owner_subject failed
  [[ "$head" =~ $SHA_RE && "$run" =~ ^[0-9]+$ && "$attempt" =~ ^[1-9][0-9]*$ ]] || return 0
  main_suites_load
  [[ -n "$MAIN_SUITES_RUNS" ]] || return 0
  run_json="$(jqf -c --argjson id "$run" 'map(select(.databaseId==$id)) | first // empty' <<<"$MAIN_SUITES_RUNS")"
  jqf -e --arg sha "$head" '.headSha==$sha and .status=="completed" and .conclusion=="failure"' <<<"$run_json" >/dev/null || return 0
  green_sha="$(jqf -r --arg at "$(jqf -r '.createdAt // empty' <<<"$run_json")" '
    map(select(.status=="completed" and .conclusion=="success" and (.createdAt // "") < $at))
    | sort_by(.createdAt) | last | .headSha // empty' <<<"$MAIN_SUITES_RUNS")"
  [[ "$green_sha" =~ $SHA_RE ]] || return 0
  git -C "$ROOT" merge-base --is-ancestor "$green_sha" "$head" 2>/dev/null || return 0
  failed="$(gh run view "$run" --attempt "$attempt" --log-failed 2>/dev/null \
    | grep -oE 'FAILED suite=[^ ]+ exit_code=[^ ]+ first_error=.{0,160}' | sort -u || true)"
  [[ -n "$failed" ]] || return 0
  candidates="$(git -C "$ROOT" rev-list "$green_sha..$head" 2>/dev/null | head -50 | tac)"
  while IFS= read -r c; do
    [[ "$c" =~ $SHA_RE ]] || continue
    mapped="$(cd "$ROOT" && node "${ZF_ENGINE_DIR:-$ROOT/engine}/focused-test-paths.mjs" --range "${c}^" "$c" 2>/dev/null || true)"
    [[ -n "$mapped" ]] || continue
    while IFS= read -r row; do
      s="${row#FAILED suite=}"; s="${s%% *}"
      [[ -n "$s" ]] || continue
      printf '%s\n' "$mapped" | grep -qxF "$s" || continue
      owner="$c"; suite="$s"; first_error="${row#*first_error=}"
      break
    done <<< "$failed"
    [[ -n "$owner" ]] && break
  done <<< "$candidates"
  [[ -n "$owner" ]] || return 0
  id="landed-red-${owner:0:9}-$(printf '%s' "$suite" | sha256sum | cut -c1-6)"
  main_red_lane_ready "$id" "$head" || return 0
  owner_subject="$(git -C "$ROOT" log -1 --format=%s "$owner" 2>/dev/null || true)"
  repo="$(git -C "$ROOT" remote get-url origin 2>/dev/null)"
  repo="${repo#*github.com[:/]}"; repo="${repo%.git}"
  if [[ "$repo" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then url="https://github.com/${repo}/actions/runs/${run}"; else url="run ${run}"; fi
  task="你是 the product 流水线的实现 subagent。post-land Pipeline suites 红（${url}，attempt ${attempt}），失败的 suite 按 focused-test-paths.mjs 归属到你落地的提交 ${owner}（${owner_subject}），是本次落地的回归，最高优先级直接修根因。
失败 suite：${suite}
first_error：${first_error}
用 gh run view ${run} --attempt ${attempt} --log-failed 看完整失败，并根据 CI 日志定位根因；不在本机或测试 runner 运行测试，只做静态检查、补回归测试并推送，由 CI 验证。不弱化断言、不删测试。若该 suite 覆盖线上运行面（advisor、调度器等），在报告写明 live 组件是否受影响。"
  units_update --arg id "$id" --arg owner "$owner" --arg suite "$suite" --arg sha "$head" --arg run "$run" \
    --argjson attempt "$attempt" --arg url "$url" --arg task "$task" \
    '.units += [{id:$id, main_red:true, landed_red:true, critical:true, landed_sha:$owner, landed_suite:$suite, ci_sha:$sha, ci_run_id:$run, ci_run_attempt:$attempt, ci_run_url:$url, title:("fix post-land red "+($suite|split("/")|last)+" at "+$owner[0:9]), stage:"implement-pending", lane:"pr", branch:("agent/"+$id), task:$task, history:[]}]'
  say "landed red at $head (run $run): suite $suite owned by landing $owner -> opened $id"
  echo "[$STAMP] LANDED-RED unit=$id landing=$owner suite=$suite run=$run" >> "$A/alerts/gate.md"
}

unpark_resolved_main_red_units() {
  local batch_max unpark_cap unparked=0 id red_sha prior_stage resolved_sha history_update
  batch_max="$(jqf -r '.batch_max // 4' <<<"$CFG")"
  [[ "$batch_max" =~ ^[1-9][0-9]*$ ]] || batch_max=4
  unpark_cap=$((batch_max * 3))
  # The merge lane only scans batch_max*3 candidates per tick. Keep the recovery
  # refill at that same bound; remaining units are picked up on later ticks.
  while IFS=$'\t' read -r id red_sha prior_stage; do
    [[ -n "$id" && "$red_sha" =~ $SHA_RE ]] || continue
    (( unparked < unpark_cap )) || break
    scheduler_lock_yield_between_units || return 1
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]] \
      && ! jqf -e --arg id "$id" --arg red "$red_sha" --arg prior "$prior_stage" \
        'any(.units[]; .id==$id and .stage=="parked" and .parked_reason=="main-red"
          and .parked_main_red_sha==$red and (.parked_from_stage // "")==$prior)' "$UNITS" >/dev/null; then
      continue
    fi
    resolved_sha="$(jqf -r --arg red "$red_sha" '
      first(.units[] | select(.main_red==true and .ci_sha==$red and .stage=="closed"
        and ((.resolved_main_sha // "") | test("^[0-9a-f]{40}$"))) | .resolved_main_sha // empty)
    ' <(units_history_doc))"
    [[ "$resolved_sha" =~ $SHA_RE && "$prior_stage" == ready-to-merge ]] || continue
    history_update="$(hist main-red-unpark "main red SHA $red_sha resolved by green descendant $resolved_sha")"
    set_unit "$id" "$history_update | .stage=\"ready-to-merge\" | del(.parked_reason,.parked_main_red_sha,.parked_from_stage,.parked_head_sha,.parked_check_names,.ci_rerun_sha,.ci_test_checked,.ci_facts_head,.ci_facts)"
    say "main-red CI park unit=$id resumed at ready-to-merge after main green $resolved_sha"
    unparked=$((unparked + 1))
  done < <(jqf -r '
    .units[] | select(.stage=="parked" and .parked_reason=="main-red"
      and ((.parked_main_red_sha // "") | test("^[0-9a-f]{40}$")))
    | [.id,.parked_main_red_sha,(.parked_from_stage // "")] | @tsv
  ' "$UNITS")
  scheduler_lock_yield_between_units || return 1
}

main_suites_load_collect() { main_suites_load; return 0; } # row 898: the run-list fetch runs with the ledger lock released
supersede_resolved_main_red_units() {
  [[ "$MAIN_HEAD" =~ $SHA_RE ]] || return 0
  local pending unmarked_closed green_shas id ci_sha candidate reason history_update resolved_at
  pending="$(jqf -r --slurpfile workers "$WORKERS" '
    .units[] as $unit
    | select($unit.main_red == true and $unit.stage == "implement-pending")
    | select(any($workers[0].workers[]; .unit == $unit.id and .harvested != true) | not)
    | [$unit.id, ($unit.ci_sha // "")] | @tsv
  ' "$UNITS")"
  # Older scheduler versions closed superseded main-red units without persisting
  # the resolving SHA. Reconstruct it from the same green-descendant evidence so
  # already parked main-red rows can resume after this version is deployed.
  unmarked_closed="$(jqf -r '
    .units[] | select(.main_red==true and .stage=="closed"
      and ((.ci_sha // "") | test("^[0-9a-f]{40}$")))
      | select((.resolved_main_sha // "")=="" or (.resolved_main_at // "")=="")
      | [.id,.ci_sha] | @tsv
  ' "$UNITS")"
  if [[ -n "$pending" || -n "$unmarked_closed" ]]; then
    # Row 898: main_suites_load 的 gh run list 让开台账锁；重取后重算候选（窗口里可能有 refill 派出 worker）。
    local pending_before="$pending" unmarked_before="$unmarked_closed"
    slow_call_yield supersede_resolved_main_red_units main_suites_load_collect || return 1
    pending="$(jqf -r --slurpfile workers "$WORKERS" '
    .units[] as $unit
    | select($unit.main_red == true and $unit.stage == "implement-pending")
    | select(any($workers[0].workers[]; .unit == $unit.id and .harvested != true) | not)
    | [$unit.id, ($unit.ci_sha // "")] | @tsv
  ' "$UNITS")"
    unmarked_closed="$(jqf -r '
    .units[] | select(.main_red==true and .stage=="closed"
      and ((.ci_sha // "") | test("^[0-9a-f]{40}$")))
      | select((.resolved_main_sha // "")=="" or (.resolved_main_at // "")=="")
      | [.id,.ci_sha] | @tsv
  ' "$UNITS")"
    [[ "$pending" == "$pending_before" && "$unmarked_closed" == "$unmarked_before" ]] \
      || say "supersede re-read candidates after the ledger lock was released"
    if [[ -n "$MAIN_SUITES_RUNS" ]]; then
      green_shas="$(jqf -r '
        [ .[] | select((.headSha // "") | test("^[0-9a-f]{40}$"))
          | {sha:.headSha, at:(.createdAt // ""), status:(.status // ""), conclusion:(.conclusion // "")}
        ]
        | group_by(.sha)
        | map(sort_by(.at) | last)
        | map(select(.status == "completed" and .conclusion == "success"))
        | sort_by(.at) | reverse | .[].sha
      ' <<<"$MAIN_SUITES_RUNS")"
      if [[ -n "$green_shas" ]]; then
        while IFS=$'\t' read -r id ci_sha; do
          [[ -n "$id" && "$ci_sha" =~ $SHA_RE ]] || continue
          scheduler_lock_yield_between_units || return 1
          if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]] \
            && ! jqf -e --arg id "$id" --arg ci "$ci_sha" --slurpfile workers "$WORKERS" \
              'any(.units[]; .id==$id and .main_red==true and .stage=="implement-pending" and .ci_sha==$ci)
               and ([ $workers[0].workers[]? | select(.unit==$id and .harvested != true) ] | length)==0' "$UNITS" >/dev/null; then
            continue
          fi
          while read -r candidate; do
            [[ "$candidate" =~ $SHA_RE && "$candidate" != "$ci_sha" ]] || continue
            git -C "$ROOT" merge-base --is-ancestor "$ci_sha" "$candidate" 2>/dev/null || continue
            git -C "$ROOT" merge-base --is-ancestor "$candidate" "$MAIN_HEAD" 2>/dev/null || continue
            reason="newer main SHA $candidate passed Pipeline suites"
            resolved_at="$(jqf -r --arg sha "$candidate" '
              [.[] | select(.headSha==$sha and .status=="completed" and .conclusion=="success") | .createdAt // empty]
              | sort | last // empty
            ' <<<"$MAIN_SUITES_RUNS")"
            history_update="$(hist superseded "$reason")"
            set_unit "$id" "$history_update | .stage=\"closed\" | .resolved_main_sha=$(js "$candidate") | .resolved_main_at=$(js "$resolved_at")"
            say "main-red unit $id superseded by green Pipeline suites at $candidate"
            break
          done <<<"$green_shas"
        done <<<"$pending"
        while IFS=$'\t' read -r id ci_sha; do
          [[ -n "$id" && "$ci_sha" =~ $SHA_RE ]] || continue
          scheduler_lock_yield_between_units || return 1
          if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]] \
            && ! jqf -e --arg id "$id" --arg ci "$ci_sha" \
              'any(.units[]; .id==$id and .main_red==true and .stage=="closed"
                and .ci_sha==$ci
                and ((.ci_sha // "") | test("^[0-9a-f]{40}$"))
                and ((.resolved_main_sha // "")=="" or (.resolved_main_at // "")==""))' "$UNITS" >/dev/null; then
            continue
          fi
          while read -r candidate; do
            [[ "$candidate" =~ $SHA_RE && "$candidate" != "$ci_sha" ]] || continue
            git -C "$ROOT" merge-base --is-ancestor "$ci_sha" "$candidate" 2>/dev/null || continue
            git -C "$ROOT" merge-base --is-ancestor "$candidate" "$MAIN_HEAD" 2>/dev/null || continue
            resolved_at="$(jqf -r --arg sha "$candidate" '
              [.[] | select(.headSha==$sha and .status=="completed" and .conclusion=="success") | .createdAt // empty]
              | sort | last // empty
            ' <<<"$MAIN_SUITES_RUNS")"
            history_update="$(hist superseded-resolution-backfill "older main-red close resolved by green descendant $candidate")"
            set_unit "$id" "$history_update | .resolved_main_sha=$(js "$candidate") | .resolved_main_at=$(js "$resolved_at")"
            say "main-red unit $id resolution restored from green Pipeline suites at $candidate"
            break
          done <<<"$green_shas"
        done <<<"$unmarked_closed"
      fi
    fi
  fi
  unpark_resolved_main_red_units
  stop_loss_unpark_sweep
}

# ---------- 4. 新 PR 自动评审（限量：只挑最新 max_pending_reviews 个） ----------
# PR 关联 issue 带 hotfix 时也不登记（#4615）：10-29 #4612/#4613 开出来时漏了 PR 标签，被登记成 unit 后
# ci_wip 掐掉了它们的 CI。关联认分支 agent/issue-<n>-*（含 agent/issue-hf-<n>）和正文 Refs #n。
hotfix_linked_issue_numbers() { # PR JSON → 关联 issue 号数组
  jqf -c '
    ([(.headRefName // "") | match("^agent/issue-(hf-)?([0-9]+)(-|$)") | .captures[1].string | tonumber]
      + [(.body // "") | match("(?im)^[[:space:]]*[-*]?[[:space:]]*refs[[:space:]:]+#([0-9]+)"; "g") | .captures[0].string | tonumber]
    | unique)
  ' <<<"$1"
}
is_hotfix_pr() { # PR JSON → success when config, PR label, or linked issue marks it hotfix
  local pr="$1" label branch prefix linked hot
  label="$(hotfix_lane_label)"
  jqf -e --arg label "$label" 'any(.labels[]?; .name == $label)' <<<"$pr" >/dev/null && return 0
  branch="$(jqf -r '.headRefName // ""' <<<"$pr")"
  while IFS= read -r prefix; do
    [[ -n "$prefix" && "$branch" == "$prefix"* ]] && return 0
  done < <(hotfix_lane_branch_prefixes)
  linked="$(hotfix_linked_issue_numbers "$pr")" || return 1
  [[ "$linked" != "[]" ]] || return 1
  if hotfix_issue_numbers >/dev/null; then hot="$TICK_HOTFIX_ISSUES"; else hot='[]'; fi
  jqf -e --slurpfile linked <(printf '%s' "$linked") --slurpfile hot <(printf '%s' "$hot") \
    'any($linked[0][]; . as $n | $hot[0] | index($n) != null)' <<<"{}" >/dev/null
}
label_hotfix_pr() { # PR number, currently known label names
  local pr="$1" labels="$2" label
  label="$(hotfix_lane_label)"
  jqf -e --arg label "$label" 'index($label) != null' <<<"$labels" >/dev/null && return 0
  tick_prs_changed
  gh pr edit "$pr" --add-label "$label" >/dev/null 2>&1 || { say "hotfix PR#$pr: could not add configured label $label"; return 1; }
  say "hotfix PR#$pr: added configured label $label"
}
register_new_prs() {
  [[ "$(jqf -r .auto_dispatch_new_prs <<<"$CFG")" == "true" ]] || return 0
  local CAP="${MAX_PENDING_REVIEWS:-12}" n_registered=0 n_hotfix_labels=0 pr sha pr_head target branch draft title labels author pr_num critical u wt rep lane body body_file pr_json new_row priority_enabled DISPATCH_ISSUE_STATES='{}' DISPATCH_PR_CENSUS=''
  local -a new_rows=()
  tick_prs_prime
  if jqf -e --slurpfile prs <(printf '%s' "${TICK_PRS:-[]}") 'any(.units[]; . as $unit | any($prs[0][]; .number == $unit.pr and (.author.login // "") != "" and (.author.login != $unit.author.login or .number != $unit.author.pr)))' "$UNITS" >/dev/null; then
    jqf -c --slurpfile prs <(printf '%s' "$TICK_PRS") '($prs[0] | map(select((.author.login // "") != "") | {key:(.number | tostring),value:(.author + {pr:.number})}) | from_entries) as $authors | .units |= map(if $authors[(.pr | tostring)] != null then .author=$authors[(.pr | tostring)] else . end)' "$UNITS" | write_state "$UNITS"
  fi
  while IFS=$'\t' read -r pr sha branch draft title labels author; do
    scheduler_lock_yield_between_units || return 1
    tick_prs_prime
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]] \
      && ! jqf -e --arg pr "$pr" --arg sha "$sha" --arg branch "$branch" --arg draft "$draft" \
        'any(.[]; (.number | tostring)==$pr and .headRefOid==$sha and .headRefName==$branch and ((.isDraft // false) | tostring)==$draft)' <<<"$TICK_PRS" >/dev/null; then
      continue
    fi
    [[ -z "$sha" ]] && continue
    [[ "$pr" =~ ^[0-9]{1,9}$ ]] || { say "skip malformed PR number from gh pr list"; continue; }
    pr_num="$((10#$pr))"
    (( pr_num > 0 )) || { say "skip non-positive PR number from gh pr list"; continue; }
    (( n_registered >= CAP )) && break
    [[ "$draft" == "true" ]] && continue
    pr_json="$(jqf -cn --argjson number "$pr_num" --arg branch "$branch" --argjson labels "$labels" '{number:$number,headRefName:$branch,body:"",labels:[$labels[] | {name:.}]}')"
    if is_hotfix_pr "$pr_json"; then
      if (( n_hotfix_labels < 15 )) && ! jqf -e --arg label "$(hotfix_lane_label)" 'index($label) != null' <<<"$labels" >/dev/null; then label_hotfix_pr "$pr_num" "$labels" || true; n_hotfix_labels=$((n_hotfix_labels + 1)); fi
      say "skip pr-$pr_num: configured hotfix lane"
      continue
    fi
    # 列表不再携带 body（轻量 census）：热修判定要读正文，按 PR 单取（进程内缓存），本拍读不到就留给下一拍
    tick_pr_body "$pr_num" >/dev/null 2>&1 || { say "skip pr-$pr_num: PR body unreadable for hotfix classification"; continue; }
    body="${TICK_PR_BODY[$pr_num]}" # 本 shell 直接调才写得进缓存
    body_file="$(scheduler_jq_arg_file "$body")" || continue
    pr_json="$(jqf -cn --argjson number "$pr_num" --arg branch "$branch" --rawfile body "$body_file" --argjson labels "$labels" \
      '{number:$number,headRefName:$branch,body:$body,labels:[$labels[] | {name:.}]}')"
    rm -f -- "$body_file"
    # CI 准入与新 PR 收单共用 is_hotfix_pr；热修 PR 由 supervisor 负责，scheduler 不登记。
    if is_hotfix_pr "$pr_json"; then
      if (( n_hotfix_labels < 15 )) && ! jqf -e --arg label "$(hotfix_lane_label)" 'index($label) != null' <<<"$labels" >/dev/null; then label_hotfix_pr "$pr_num" "$labels" || true; n_hotfix_labels=$((n_hotfix_labels + 1)); fi
      say "skip pr-$pr_num: configured hotfix lane"
      continue
    fi
    jqf -e --argjson pr_num "$pr_num" '([.units[].pr] | map(select(. != null)) | index($pr_num)) != null' <(units_history_doc) >/dev/null 2>&1 && continue
    critical=false
    has_critical_label "$labels" && critical=true
    if [[ "$FOCUS_MODE" == "release" && "$critical" != "true" && "$(critical_pending_count)" -gt 0 ]]; then
      FOCUS_SKIPPED+=("pr-$pr_num")
      say "skip new PR unit=pr-$pr_num focus=release critical=false"
      continue
    fi
    u="$(jqf -cn --argjson pr_num "$pr_num" --arg title "$title" --arg branch "$branch" --arg author "$author" --argjson labels "$labels" --argjson critical "$critical" '{id:("pr-"+($pr_num|tostring)),title:$title,stage:"review-pending",pr:$pr_num,branch:$branch,author:{login:$author,pr:$pr_num},labels:$labels,critical:$critical,history:[]}')"
    jqf -c --argjson u "$u" '.units += [$u]' "$UNITS" | write_state "$UNITS"
    n_registered=$((n_registered+1))
    if [[ -n "${HANDOFF_PR_CENSUS:-}" ]]; then
      if [[ "${HANDOFF_CENSUS_PARTIAL:-0}" == 1 ]]; then handoff_include_pr "$pr_num" || continue; fi
    fi
    new_rows+=("$pr_num"$'\t'"$branch"$'\t'"$title")
  done < <(tick_prs | jqf -L "$ENGINE_ROOT/engine" --argjson hotfix_lane "$(jqf -c '.hotfix_lane // {}' <<<"$CFG")" --slurpfile priority "$(hand_priority_state_file)" --slurpfile history <(units_history_doc) -r 'import "intake-priority-policy" as intake_policy; ([$history[0].units[].pr | numbers] | unique) as $known | map(select(.isDraft != true) | select(.number as $n | ($known | index($n)) == null)) | sort_by([(. as $pr | if any($pr.labels[]?; .name == ($hotfix_lane.label // "hotfix")) or any($hotfix_lane.branch_prefixes[]?; . as $prefix | ($pr.headRefName // "") | startswith($prefix)) then 0 else intake_policy::intake_dispatch_tier($pr + {pr:$pr.number}; $priority[0]) end), -.number]) | .[] | "\(.number)\t\(.headRefOid)\t\(.headRefName)\t\(.isDraft)\t\(.title | gsub("\t"; " "))\t\([.labels[].name] | @json)\t\(.author.login // "")"' 2>/dev/null)
  scheduler_lock_yield_between_units || return 1
  # One intake pass sees every new unit. A pass takes minutes, and running one per PR took 531s of a tick with 3 new PRs.
  (( ${#new_rows[@]} == 0 )) || [[ -z "${HANDOFF_PR_CENSUS:-}" ]] || register_new_issues 1 reuse
  if (( ${#new_rows[@]} > 0 )); then
    dispatch_capacity_free || return 0
    dispatch_issue_snapshot register_new_prs || return 1
    priority_enabled="$(dispatch_priority_enabled)" || return 1
  fi
  DISPATCH_PR_CENSUS="$(jqf -c 'map({number,author,labels})' <<<"${TICK_PRS:-[]}")"
  for new_row in ${new_rows[@]+"${new_rows[@]}"}; do
    IFS=$'\t' read -r pr_num branch title <<<"$new_row"
    scheduler_lock_yield_between_units || return 1
    if [[ "${SCHEDULER_LOCK_YIELDED:-false}" == true ]]; then
      u="$(jqf -c --arg id "pr-$pr_num" '[.units[] | select(.id==$id and .stage=="review-pending"
        and (.supervisor_owned // false)!=true and (.hotpatch // false)!=true)][0] // empty' "$UNITS")"
      [[ -n "$u" ]] || continue
      jqf -e --arg id "pr-$pr_num" 'any(.workers[]; .unit==$id and .harvested!=true)' "$WORKERS" >/dev/null && continue
    fi
    if [[ -n "${HANDOFF_PR_CENSUS:-}" ]]; then
      jqf -e --arg id "pr-$pr_num" 'any(.units[]; .id == $id and .hold_handoff_waiting == true)' "$UNITS" >/dev/null && continue
      [[ "$(unit_field "pr-$pr_num" '.stage')" == review-pending ]] || continue
    fi
    if [[ "$priority_enabled" == true ]]; then [[ "$(dispatch_first_runnable_id)" == "pr-$pr_num" ]] || continue; fi
    u="$(jqf -c --arg id "pr-$pr_num" '[.units[] | select(.id==$id)][0]' "$UNITS")"
    lane="$(ensure_lane "pr-$pr_num" "$pr_num")" || { say "new PR unit=pr-$pr_num: lane unavailable"; continue; }
    room_for "pr-$pr_num" review || continue
    pick_review_for_unit "$u" || continue
    wt="$(ensure_clone "pr-$pr_num")" || { say "new PR unit=pr-$pr_num: clone unavailable; stays review-pending"; continue; }
    target="$(unit_review_target "pr-$pr_num" "$pr_num" "$lane" "$branch")" || { say "new PR unit=pr-$pr_num: PR head unavailable; stays review-pending"; continue; }
    read -r pr_head sha <<<"$target"
    checkout_pr_head "$wt" "$pr_num" "$sha" "$pr_head" || { say "new PR unit=pr-$pr_num: PR head unavailable; stays review-pending"; continue; }
    rep="review-${pr_num}-${TAG}.md"
    dispatch_if_room "pr-$pr_num" "review" "review" "${rep%.md}.worker.log" "$rep" \
      "$PICK_MODEL" "$PICK_EFFORT" "$(review_prompt "$pr_num" "$title" "$sha" "$rep" "$lane" "$wt")$(review_inputs_rule "$u" "$wt" "$sha")" "$sha" "$wt" "$pr_head" || true
  done
  scheduler_lock_yield_between_units || return 1
}

# 把本拍已经读到的 PR 与 run 事实发布成一份快照（pr-run-snapshot.json，见 runtime-env.sh）：bell、zombie-watch、dashboard 读它，
# 不再各自列 run。每个分区读失败就写 null，读的人把它当"不可用"。快照是这台主机本拍的读缓存，不是权威，别的主机自己重建。
publish_pr_run_snapshot() {
  local prs unfinished ci suites engine_tests infra query_started query_elapsed ci_file ci_pid
  tick_prs_prime
  prs="$(tick_prs 2>/dev/null | jqf -c 'map({number, headRefOid, headRefName, isDraft, title, labels: [.labels[]?.name]})')" || prs=""
  unfinished="$(unfinished_runs)"
  main_suites_load; suites="$MAIN_SUITES_RUNS"
  # main CI 与 infra run 列表并行取。
  query_started=$SECONDS
  ci_file="$(mktemp)" || ci_file=/dev/null
  { gh_run_list_cached --workflow CI --branch main --limit 100 >"$ci_file" || :; } &
  ci_pid=$!
  infra="$(gh_run_list_cached -R "${ZF_INFRA_REPO-example-org/example-infra}" --limit 30)" || infra=""
  wait "$ci_pid" || :
  ci="$(cat "$ci_file" 2>/dev/null)"
  [[ "$ci_file" == /dev/null ]] || rm -f -- "$ci_file"
  engine_tests="$(gh_run_list_cached --workflow engine-tests.yml --branch main --event push --limit 100)" || engine_tests=""
  query_elapsed=$((SECONDS - query_started))
  (( query_elapsed < 2 )) || say "snapshot run_queries=${query_elapsed}s"
  pr_run_snapshot_publish "$A" "$prs" "$unfinished" "$ci" "$suites" "$engine_tests" "$infra" "$MAIN_HEAD" \
    || say "pr-run snapshot not written; readers treat it as unavailable"
}
