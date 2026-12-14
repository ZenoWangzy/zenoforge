harvest_station_fresh() {
  local at; at="$(cat "$A/.harvest-station-epoch" 2>/dev/null)"
  [[ "$at" =~ ^[0-9]+$ ]] && (( $(date +%s) - at < ${AUTOPI_HARVEST_STATION_FRESH_SECONDS:-600} ))
}
harvest_station_active() {
  [[ -v HARVEST_STATION_ACTIVE && "$HARVEST_STATION_ACTIVE" == true ]]
}
harvest_station_clock() {
  printf '%s\n' "$SECONDS"
}
hs_lock() {
  local t0=$SECONDS
  until acquire_scheduler_lock; do
    if (( SECONDS >= HARVEST_STATION_DEADLINE )); then HS_LOCK_WAIT=$((HS_LOCK_WAIT + SECONDS - t0)); return 1; fi
    lock_poll_pause
  done
  HS_LOCK_WAIT=$((HS_LOCK_WAIT + SECONDS - t0)); HS_HOLD_FROM=$SECONDS
}
hs_unlock() {
  [[ "${SCHED_LOCK_HELD:-false}" == true ]] || return 0
  HS_LOCK_HOLD=$((HS_LOCK_HOLD + SECONDS - HS_HOLD_FROM))
  release_scheduler_lock
}
harvest_worker_cas_check() {
  [[ "${HARVEST_CAS_ACTIVE:-false}" == true ]] || return 0
  [[ "${HARVEST_CAS_STALE:-false}" != true ]] || return 1
  [[ "$HARVEST_CAS_UNIT_ONLY" != true ]] || return 0
  if [[ "${HARVEST_CAS_NO_WORKER:-false}" == true ]]; then
    jqf -e --arg unit "$HARVEST_CAS_UNIT" '[.workers[] | select(.unit==$unit and .harvested != true)] | length == 0' "$WORKERS" >/dev/null || { HARVEST_CAS_STALE=true; return 1; }
    return 0
  fi
  local current
  current="$(jqf -cS --argjson pid "$HARVEST_CAS_PID" --arg unit "$HARVEST_CAS_UNIT" \
    '[.workers[] | select(.pid==$pid and .unit==$unit)][0] // null' "$WORKERS")" \
    || { HARVEST_CAS_STALE=true; return 1; }
  [[ "$current" == "$HARVEST_CAS_WORKER_EXPECTED" ]] || { HARVEST_CAS_STALE=true; return 1; }
}
harvest_unit_cas_check() {
  [[ "${HARVEST_CAS_ACTIVE:-false}" == true ]] || return 0
  harvest_worker_cas_check || return 1
  [[ "$1" == "$HARVEST_CAS_UNIT" ]] || return 0
  local current
  current="$(jqf -cS --arg id "$1" '[.units[] | select(.id==$id)][0] // null' "$UNITS")" \
    || { HARVEST_CAS_STALE=true; return 1; }
  [[ "$current" == "$HARVEST_CAS_EXPECTED" ]] || { HARVEST_CAS_STALE=true; return 1; }
}
harvest_unit_cas_advance() {
  [[ "${HARVEST_CAS_ACTIVE:-false}" == true && "$1" == "$HARVEST_CAS_UNIT" ]] || return 0
  HARVEST_CAS_UNIT_SNAPSHOT="$(jqf -cS --arg id "$1" '[.units[] | select(.id==$id)][0] // null' "$UNITS")" \
    || { HARVEST_CAS_STALE=true; return 1; }
  HARVEST_CAS_EXPECTED="$HARVEST_CAS_UNIT_SNAPSHOT"
}
harvest_worker_cas_advance() {
  [[ "${HARVEST_CAS_ACTIVE:-false}" == true ]] || return 0
  [[ "$HARVEST_CAS_NO_WORKER" != true && "$HARVEST_CAS_UNIT_ONLY" != true ]] || return 0
  HARVEST_CAS_WORKER_EXPECTED="$(jqf -cS --argjson pid "$HARVEST_CAS_PID" --arg unit "$HARVEST_CAS_UNIT" \
    '[.workers[] | select(.pid==$pid and .unit==$unit)][0] // null' "$WORKERS")" \
    || { HARVEST_CAS_STALE=true; return 1; }
}
harvest_station_cas_begin() {
  local id="$1" snapshot
  harvest_station_active || return 0
  hs_lock || return 1
  snapshot="$(jqf -cS --arg id "$id" '[.units[] | select(.id==$id)][0] // null' "$UNITS")" || { hs_unlock; return 1; }
  hs_unlock
  [[ "$snapshot" != null ]] || return 1
  HARVEST_CAS_NO_WORKER=true
  HARVEST_CAS_PID=""
  HARVEST_CAS_UNIT="$id"
  HARVEST_CAS_WORKER_EXPECTED=null
  HARVEST_CAS_UNIT_SNAPSHOT="$snapshot"
  HARVEST_CAS_EXPECTED="$snapshot"
  HARVEST_CAS_STALE=false
  HARVEST_CAS_ACTIVE=true
  HARVEST_CAS_UNIT_ONLY=false
}
harvest_station_cas_unit_only() {
  [[ "$HARVEST_CAS_ACTIVE" == true ]] || return 0
  HARVEST_CAS_NO_WORKER=false
  HARVEST_CAS_UNIT_ONLY=true
  HARVEST_CAS_PID=""
  HARVEST_CAS_WORKER_EXPECTED=null
}
harvest_station_cas_end() {
  harvest_station_active || return 0
  HARVEST_CAS_ACTIVE=false
  HARVEST_CAS_NO_WORKER=false
  HARVEST_CAS_UNIT_ONLY=false
}
harvest_station_cas_update() {
  local rc=0
  set_unit "$@" || rc=$?
  if harvest_station_active; then
    if [[ "$HARVEST_CAS_ACTIVE" == true && "$HARVEST_CAS_STALE" == true ]]; then return 2; fi
  fi
  return "$rc"
}
workers_update() {
  local own_lock=false rc=0 tmp=""
  if [[ "${SCHED_LOCK_HELD:-false}" != true ]]; then
    if [[ "${HARVEST_STATION_ACTIVE:-false}" == true ]]; then hs_lock || return 1; else acquire_scheduler_lock_wait || return 1; fi
    own_lock=true
  fi
  if [[ "${HARVEST_CAS_ACTIVE:-false}" == true ]]; then harvest_unit_cas_check "$HARVEST_CAS_UNIT" || rc=1; fi
  if (( rc == 0 )); then
    tmp="$(mktemp "$WORKERS.update.XXXXXX")" || rc=1
    if (( rc == 0 )); then jqf "$@" "$WORKERS" > "$tmp" || rc=$?; fi
    if (( rc == 0 )) && ! cmp -s "$tmp" "$WORKERS"; then write_state "$WORKERS" < "$tmp" || rc=$?; fi
    if (( rc == 0 )); then harvest_worker_cas_advance || rc=$?; fi
  fi
  [[ -z "$tmp" ]] || rm -f -- "$tmp"
  if [[ "$own_lock" == true ]]; then if [[ "${HARVEST_STATION_ACTIVE:-false}" == true ]]; then hs_unlock; else release_scheduler_lock; fi; fi
  return "$rc"
}
coord_reconcile_scheduler_worker_locked() {
  local worker="$1" action="$2" key owner current expected
  key="$(jqf -r '.claim_key // empty' <<<"$worker")"
  owner="$(jqf -r '.claim_owner // empty' <<<"$worker")"
  current="$(jqf -cS --arg key "$key" --arg owner "$owner" '[.workers[] | select(.claim_key==$key and .claim_owner==$owner)][0] // null' "$WORKERS")" || return 1
  expected="$(jqf -cS . <<<"$worker")"
  [[ "$current" == "$expected" ]] || return 0
  case "$action" in
    release) coord_release "$key" "$owner" >/dev/null 2>&1; (( $? > 1 )) || RECONCILE_SETTLED+=("$owner") ;;
    renew) coord_renew "$key" "$owner" || say "claim renewal lost unit=$(jqf -r '.unit' <<<"$worker")" ;;
  esac
}
coord_reconcile_scheduler_worker_remote() {
  local worker="$1" action="$2" key owner current expected rc=0
  key="$(jqf -r '.claim_key // empty' <<<"$worker")"
  owner="$(jqf -r '.claim_owner // empty' <<<"$worker")"
  current="$(jqf -cS --arg key "$key" --arg owner "$owner" '[.workers[] | select(.claim_key==$key and .claim_owner==$owner)][0] // null' "$WORKERS")" || return 3
  expected="$(jqf -cS . <<<"$worker")" || return 3
  [[ "$current" == "$expected" ]] || return 0
  case "$action" in
    release)
      coord_release "$key" "$owner" >/dev/null 2>&1 || rc=$?
      (( rc > 1 )) || RECONCILE_SETTLED+=("$owner")
      ;;
    renew)
      coord_renew "$key" "$owner" || say "claim renewal lost unit=$(jqf -r '.unit' <<<"$worker")"
      ;;
  esac
}
coord_mark_settled_claims() {
  (( ${#RECONCILE_SETTLED[@]} )) || return 0
  workers_update --argjson owners "$(printf '%s\n' "${RECONCILE_SETTLED[@]}" | jq -Rsc 'split("\n")[:-1]')" \
    '(.workers[] | select(.harvested == true and (.claim_owner as $o | $owners | index($o))) | .claim_released) = true'
}
harvest_unit_snapshot() {
  if [[ "${HARVEST_CAS_ACTIVE:-false}" == true && "$1" == "${HARVEST_CAS_UNIT:-}" ]]; then
    printf '%s\n' "$HARVEST_CAS_UNIT_SNAPSHOT"
  else
    jqf -c --arg id "$1" '[.units[] | select(.id==$id)][0] // {}' "$UNITS"
  fi
}
hs_timed() {
  local name="$1" t0 g0 rc=0 cpu_before="" lock_at_start="$SCHED_LOCK_HELD" elapsed lock_us_before="$LOCK_HOLD_US"; shift
  cpu_snapshot && cpu_before=$CPU_SAMPLE_MS || :
  t0="$(harvest_station_clock "$name" start)"
  phase_mark "$name"
  g0="$(tick_gh_calls_count)"
  "$@" || rc=$?
  elapsed=$(($(harvest_station_clock "$name" end) - t0))
  local ledger_lock_us=$((LOCK_HOLD_US - lock_us_before))
  cpu_snapshot || :
  if [[ "$cpu_before" =~ ^[0-9]+$ && "$CPU_SAMPLE_MS" =~ ^[0-9]+$ ]] && (( CPU_SAMPLE_MS >= cpu_before && ${HS_CPU[$name]:-0} >= 0 )); then HS_CPU[$name]=$(( ${HS_CPU[$name]:-0} + CPU_SAMPLE_MS - cpu_before )); else HS_CPU[$name]=-1; fi
  HS_SECS[$name]=$(( ${HS_SECS[$name]:-0} + elapsed ))
  HS_GH[$name]=$(( ${HS_GH[$name]:-0} + $(tick_gh_calls_count) - g0 ))
  say "harvest-step name=$name secs=$elapsed lock_at_start=$lock_at_start ledger_lock_us=$ledger_lock_us"
  return "$rc"
}
hs_unharvested() {
  jqf -e --argjson pid "${1%%:*}" --arg unit "${1#*:}" \
    '[.workers[] | select(.pid == $pid and .unit == $unit and .harvested != true)] | length > 0' "$WORKERS" >/dev/null 2>&1
}
hs_candidates() {
  local w
  while read -r w; do
    if harvest_worker_alive "$w" && [[ "$1" != true ]]; then continue; fi
    printf '%s:%s\n' "$(jqf -r .pid <<<"$w")" "$(jqf -r .unit <<<"$w")"
  done < <(jqf -c 'sort_by(if .type == "review" or .type == "rereview" then 0 else 1 end) | .[]' <<<"${2:-[]}" 2>/dev/null)
}
harvest_station_pass() {
  local key live_due=false last live_every="${AUTOPI_HARVEST_LIVE_SECONDS:-900}" workers_snapshot worker_snapshot unit harvest_this
  [[ "$live_every" =~ ^[1-9][0-9]*$ ]] || live_every=900
  last="$(cat "$A/.harvest-live-epoch" 2>/dev/null)"
  if [[ ! "$last" =~ ^[0-9]+$ ]] || (( $(date +%s) - last >= live_every )); then live_due=true; date +%s > "$A/.harvest-live-epoch"; fi
  phase_mark harvest_workers
  hs_lock || { HS_DEFERRED=$((HS_DEFERRED + 1)); return 0; }
  workers_snapshot="$(jqf -c '[.workers[] | select(.harvested != true)]' "$WORKERS" 2>/dev/null || echo '[]')"
  hs_unlock
  hs_timed precheck_harvest precheck_harvest || :
  hs_timed recover_orphans recover_orphans || :
  if (( HARVEST_STATION_DEADLINE - SECONDS < 60 )); then say "self-check skipped: station budget left $(( HARVEST_STATION_DEADLINE - SECONDS ))s"; else SELF_CHECK_BOUNDED_YIELD=true hs_timed self_check_harvest self_check_harvest || :; fi
  while IFS= read -r key; do
    if (( HS_WORKERS >= HS_BATCH_SIZE )); then HS_DEFERRED=$((HS_DEFERRED + 1)); break; fi
    HS_WORKERS=$((HS_WORKERS + 1))
    if (( SECONDS >= HARVEST_STATION_DEADLINE )); then HS_DEFERRED=$((HS_DEFERRED + 1)); continue; fi
    hs_lock || { HS_DEFERRED=$((HS_DEFERRED + 1)); continue; }
    worker_snapshot="$(jqf -c --argjson pid "${key%%:*}" --arg unit "${key#*:}" \
      '[.workers[] | select(.pid==$pid and .unit==$unit and .harvested != true)][0] // empty' "$WORKERS" 2>/dev/null)"
    harvest_this=false
    if [[ -n "$worker_snapshot" ]]; then
      unit="${key#*:}"
      HARVEST_CAS_PID="${key%%:*}"; HARVEST_CAS_UNIT="$unit"
      HARVEST_CAS_WORKER_EXPECTED="$(jqf -cS . <<<"$worker_snapshot")"
      HARVEST_CAS_UNIT_SNAPSHOT="$(jqf -cS --arg id "$unit" '[.units[] | select(.id==$id)][0] // null' "$UNITS")"
      HARVEST_CAS_EXPECTED="$HARVEST_CAS_UNIT_SNAPSHOT"
      HARVEST_CAS_STALE=false; HARVEST_CAS_ACTIVE=true; harvest_this=true
    fi
    hs_unlock
    [[ "$harvest_this" == true ]] || continue
    hs_timed harvest_workers harvest_workers false "$key" "$worker_snapshot" || :
    HARVEST_CAS_ACTIVE=false
    hs_lock || { HS_DEFERRED=$((HS_DEFERRED + 1)); continue; }
    if [[ "$HARVEST_CAS_STALE" == true ]]; then
      HS_DEFERRED=$((HS_DEFERRED + 1))
    else
      hs_unharvested "$key" || HS_HARVESTED=$((HS_HARVESTED + 1))
    fi
    hs_unlock
  done < <(hs_candidates "$live_due" "$workers_snapshot")
  phase_mark coord_reap
  hs_timed coord_reap coord_reap_expired || say "claim expiry sweep incomplete; unreadable claims remain fail-closed"
  hs_timed coord_systemd coord_reconcile_systemd_workers || say "issue-pipeline claim reconciliation incomplete; unknown claims remain fail-closed"
  hs_timed coord_scheduler coord_reconcile_scheduler_workers || say "scheduler claim reconciliation incomplete; unknown claims remain fail-closed"
}
harvest_station_tick() {
  local SCHED_STATION=true old limit batch_size gh_calls rest_used name CPU_DELTA phases="" HARVEST_STATION_DEADLINE=0 GH_ETAG_DIR="$A/.gh-etag-harvest" HS_BATCH_SIZE=16
  local LOCK_HOLD_US=0
  local HS_LOCK_WAIT=0 HS_LOCK_HOLD=0 HS_HOLD_FROM=0 HS_WORKERS=0 HS_HARVESTED=0 HS_DEFERRED=0
  local HARVEST_STATION_ACTIVE=true HARVEST_CAS_ACTIVE=false HARVEST_CAS_STALE=false HARVEST_CAS_UNIT="" HARVEST_CAS_PID=""
  local HARVEST_CAS_EXPECTED=null HARVEST_CAS_WORKER_EXPECTED=null HARVEST_CAS_UNIT_SNAPSHOT=null HARVEST_CAS_NO_WORKER=false HARVEST_CAS_UNIT_ONLY=false
  local -A HS_SECS=() HS_GH=() HS_CPU=()
  cd "$ROOT" || { echo "scheduler: root $ROOT unavailable" >&2; return 1; }
  if ! mkdir "$HARVEST_STATION_LOCK" 2>/dev/null; then
    old="$(cat "$HARVEST_STATION_LOCK/pid" 2>/dev/null || true)"
    if [[ "$old" =~ ^[0-9]+$ ]] && kill -0 "$old" 2>/dev/null; then return 0; fi
    rm -rf -- "$HARVEST_STATION_LOCK"
    mkdir "$HARVEST_STATION_LOCK" 2>/dev/null || return 0
  fi
  echo "$$" > "$HARVEST_STATION_LOCK/pid"
  date +%s > "$A/.harvest-station-epoch"
  if ! state_schema_ok; then
    say "state schema invalid; harvest station stopped before external actions"
  else
    limit="${AUTOPI_HARVEST_STATION_LIMIT_SECONDS:-240}"
    [[ "$limit" =~ ^[1-9][0-9]*$ ]] || limit=240
    batch_size="${AUTOPI_HARVEST_STATION_BATCH_SIZE:-16}"
    [[ "$batch_size" =~ ^[1-9][0-9]*$ ]] || batch_size=16
    HS_BATCH_SIZE="$batch_size"
    HARVEST_STATION_DEADLINE=$((SECONDS + limit))
    tick_gh_calls_begin
    MAIN_HEAD="$(git -C "$ROOT" rev-parse -q --verify refs/remotes/origin/main 2>/dev/null)"
    harvest_station_pass || :
    hs_unlock
    gh_calls="$(tick_gh_calls_summary)"
    rest_used="$(tick_rest_usage_summary)"
    for name in harvest_workers coord_reap coord_systemd coord_scheduler self_check_harvest precheck_harvest recover_orphans; do
      if [[ -n "${HS_SECS[$name]:-}" ]]; then cpu_delta 0 "${HS_CPU[$name]:-}"; phases+="${phases:+,}${name}:${HS_SECS[$name]}s/${HS_GH[$name]}gh/cpu=${CPU_DELTA}s"; fi
    done
    say "harvest-station done secs=$SECONDS $gh_calls lock_wait=$HS_LOCK_WAIT lock_hold=$HS_LOCK_HOLD workers=$HS_WORKERS harvested=$HS_HARVESTED deferred=$HS_DEFERRED limit=${limit}s ended=$(date -u +%H:%M:%SZ) phases=${phases:-none} buffer=workers.json batch_size=$HS_BATCH_SIZE $rest_used"
    rm -f -- "$GH_TICK_CALLS_FILE" "$TICK_INTAKE_READS_FILE" "$TICK_INTAKE_READS_FILE.lock" "$TICK_INTAKE_READS_FILE.reached" 2>/dev/null || :
  fi
  [[ "$(cat "$HARVEST_STATION_LOCK/pid" 2>/dev/null)" != "$$" ]] || rm -rf -- "$HARVEST_STATION_LOCK"
}

report_only_pr_requeue_harvest() {
  local unit="$1" worker="$2" report_name="$3" report_path="$4" type="$5" pr head started unit_json current_head gate_report_name gate_report_path reason runs runs_json run run_count repo sha_re="${SHA_RE:-}"
  scheduler_scope_lib gh-key-cache || return 1
  [[ -n "$sha_re" ]] || sha_re='^[0-9a-f]{40}$'
  [[ "$type" == implement || "$type" == repair ]] || return 1
  [[ "$(jqf -r '.incident_report_resume // false' <<<"$worker")" != true ]] || return 1
  pr="$(unit_field "$unit" '.pr // empty')"
  [[ "$pr" =~ ^[1-9][0-9]*$ ]] || return 1
  head="$(jqf -r '.pr_head // empty' <<<"$worker")"; started="$(jqf -r '.started // empty' <<<"$worker")"
  [[ "$head" =~ $sha_re && -n "$started" ]] || return 1
  unit_json="$(jqf -c --arg id "$unit" '[.units[] | select(.id==$id)][0] // {}' "$UNITS")"
  jqf -e --arg type "$type" --arg started "$started" '
    (.history // []) as $h |
    ([$h | to_entries[] | select(.value.stage=="supervisor-requeue") | .key] | last // -1) as $r |
    ([$h | to_entries[] | select(.value.stage=="write-start" and .value.work_type==$type and .value.at==$started) | .key] | last // -1) as $w |
    $r >= 0 and $w > $r
    and (($h[$r].result // "") | ascii_downcase | contains("requeue"))
    and (($h[$r].result // "") | ascii_downcase | test("report[ -]only"))
  ' <<<"$unit_json" >/dev/null 2>&1 || return 1
  current_head="$(jqf -r --argjson pr "$pr" '[.[] | select(.number==$pr) | .headRefOid][0] // empty' <<<"${TICK_PRS:-[]}" 2>/dev/null || true)"
  [[ "$current_head" =~ $sha_re ]] || current_head="$(pr_view "$pr" headRefOid 2>/dev/null || true)"
  [[ "$current_head" == "$head" ]] || return 1
  report_only_requeue_handled=true
  gate_report_name="$report_name"; gate_report_path="$report_path"
  if [[ "$type" == repair ]]; then
    gate_report_name="$(jqf -r --arg n "$report_name" '.implementation_report // $n' <<<"$unit_json")"
    gate_report_path="$SUP/$gate_report_name"
  fi
  set_unit "$unit" ".implementation_report=$(js "$gate_report_name")" || { to_supervisor "$unit" "could not save report-only requeue report $gate_report_name"; return 0; }
  reason="$(decision_log_gate_reason "$unit_json" "$gate_report_path")"
  [[ -n "$reason" ]] || reason="$(how_why_gate_reason "$unit_json" "$gate_report_path")"
  [[ -n "$reason" ]] || reason="$(incident_report_gate_reason "$unit_json" "$gate_report_path" "$(jqf -r '.workdir // empty' <<<"$worker")" "$head")"
  if [[ -n "$reason" ]]; then
    to_supervisor "$unit" "report-only requeue report $gate_report_name failed the report gate: $reason"
    return 0
  fi
  if [[ "$(unit_field "$unit" '.ci_rerun_sha // empty')" != "$head" ]]; then
    runs_json="$(gh_run_list_cached --commit "$head")" \
      && runs="$(jqf -r '.[] | select(.conclusion=="failure" or .conclusion=="cancelled") | .databaseId' <<<"$runs_json")" \
      || { to_supervisor "$unit" "could not list failed or cancelled CI runs for unchanged head $head"; return 0; }
    if [[ -n "$runs" ]]; then
      run_count=0
      for run in $runs; do
        [[ "$run" =~ ^[0-9]+$ ]] || { to_supervisor "$unit" "invalid CI run id for unchanged head $head"; return 0; }
        run_count=$((run_count + 1))
      done
      repo="${REPO:-}"; [[ -n "$repo" ]] || repo='{owner}/{repo}'
      set_unit "$unit" "$(hist report-only-ci-rerun "head $head runs=$run_count") | .ci_rerun_sha=$(js "$head")" \
        || { to_supervisor "$unit" "could not record CI rerun for unchanged head $head"; return 0; }
      for run in $runs; do
        if ! gh api -X POST "repos/$repo/actions/runs/$run/rerun" >/dev/null 2>&1; then
          to_supervisor "$unit" "report-only requeue CI rerun failed for unchanged head $head run $run"
          return 0
        fi
        gh_commit_check_runs_invalidate "$head"
      done
    fi
  fi
  set_unit "$unit" "$(hist report-only-requeue-delivered "$head") | .implementation_report=$(js "$gate_report_name") | .approved_sha=null | .reviewed_sha=null | .reviewed_pr_head=null | .stage=\"review-pending\""
  say "report-only requeue unit=$unit PR#$pr passed the report gate; sent unchanged head $head to review"
}

harvest_implement_worker_result() {
  local unit="$1" type="$2" report_path="$3" report_name="$4" local_only="$5" decision
  if [[ "$type" == implement && -z "$(unit_field "$unit" .pr)" && "$(unit_field "$unit" .lane)" == direct-main ]]; then
    harvest_prless_implement "$unit" "$report_path" "$local_only"
  elif [[ "$type" == implement && -z "$(unit_field "$unit" .pr)" && "$(unit_field "$unit" .lane)" == pr ]]; then
    harvest_pr_implement "$unit" "$report_path"
  else
    decision="$(decision_entry 'Hand off delivered worker result to supervisor' 'the current unit state has no automatic delivery transition' "$report_name" '["Advance the unit without supervisor handling"]' scheduler)"
    set_unit "$unit" "$(hist delivered "" "$decision") | (.stage=\"supervisor-review\")"
    echo "[$STAMP] IMPL-DELIVERED unit=$unit report=$(basename "$report_path")" >> "$A/alerts/events.md"
  fi
}
