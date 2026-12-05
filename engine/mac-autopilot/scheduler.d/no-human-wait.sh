# 终局裁决（cap triage）的落地统一走这里：set_unit 失败时绝不照旧记成功日志（11-03 pr-3575：RULE 的
# jqf rc=5 让整笔更新被丢，没有 history、没有裁决，下一行却仍打 "RULE -> repair-pending"，付费裁决丢失）。
# 失败记 NOT applied，决策文本追加进该单元的报告文件（显式路径或 .supervise_report；都没有时落 alerts），
# 单元留在原 stage，由 cap-triage 的重试标记（supervisor-arbitration-cap）下一拍重试。
cap_set_unit() { # id verb decision-text report-path jq_update_expression
  local id="$1" verb="$2" text="$3" rep="$4" keep rc=0
  set_unit "$id" "$5" || rc=$?; (( rc )) || return 0 # row 978: 7278 and 7381 logged no cause; rc 3 = no row, cas_stale = a harvest read went stale
  say "cap triage unit=$id: $verb NOT applied (set_unit failed rc=$rc cas_stale=${HARVEST_CAS_STALE:-false})"
  keep="$rep"
  [[ -n "$keep" ]] || keep="$SUP/$(unit_field "$id" '.supervise_report // empty')"
  if [[ -n "$keep" && "$keep" != "$SUP/" && -d "${keep%/*}" ]]; then
    printf '\n[%s] cap triage unit=%s: %s NOT applied (set_unit failed); decision text kept:\n%s\n' \
      "$STAMP" "$id" "$verb" "$text" >> "$keep"
  else
    echo "[$STAMP] CAP-TRIAGE-DECISION-KEPT unit=$id verb=$verb: $text" >> "$A/alerts/state.md"
  fi
  return 1
}

SUPERVISOR_ARBITER_DURABLE_HOLD_FAILURE_LIMIT="${SCHED_CONFIG[SUPERVISOR_ARBITER_DURABLE_HOLD_FAILURE_LIMIT]-}"
[[ "$SUPERVISOR_ARBITER_DURABLE_HOLD_FAILURE_LIMIT" =~ ^[1-9][0-9]*$ ]] || SUPERVISOR_ARBITER_DURABLE_HOLD_FAILURE_LIMIT=3

# hold.sh --rule requeue records the owner's comment id (issue 5742: "supervisor ruling 6736537359: ...", decision null); plain requeue has no id.
# The next supervisor-arbiter row consumes that ruling, granting one run without resetting lifetime spend.
supervisor_arbiter_owner_ruling_pending() { # unit-json → 0 when an owner ruling came after the unit's last supervisor-arbiter run
  jqf -e '(.history // []) as $h
    | ([$h | to_entries[] | select(.value.stage == "supervisor-arbiter") | .key] | last // -1) as $last
    | any($h[$last + 1:][]?; .stage == "supervisor-requeue" and ((.result // "") | test("^supervisor ruling [0-9]+: ")))' <<<"$1" >/dev/null
}
supervisor_arbiter_account_usage() {
  local id="$1" tokens="$2" report_json
  [[ "$tokens" =~ ^[0-9]+$ ]] || return 0
  report_json="$(js "$3")"
  set_unit "$id" "if ((.arbiter_usage_reports // []) | index($report_json)) == null then .tokens = ((.tokens // 0) + $tokens) | .arbiter_usage_reports = ((.arbiter_usage_reports // []) + [$report_json]) else . end"
}
supervisor_requeue_revalidate() {
  [[ "${HARVEST_CAS_ACTIVE:-false}" == true ]] || return 0
  local own_lock=false rc=0
  if [[ "${SCHED_LOCK_HELD:-false}" != true ]]; then
    if [[ "${HARVEST_STATION_ACTIVE:-false}" == true ]]; then hs_lock || return 1; else acquire_scheduler_lock_wait || return 1; fi
    own_lock=true
  fi
  harvest_unit_cas_check "$1" || rc=$?
  if [[ "$own_lock" == true ]]; then if [[ "${HARVEST_STATION_ACTIVE:-false}" == true ]]; then hs_unlock; else release_scheduler_lock; fi; fi
  return "$rc"
}
supervisor_apply_harvest_action() {
  local id="$1" action="$2" report="$3" status
  status="$(jqf -r --arg id "$id" --arg action "$action" --arg report "${report##*/}" --arg evidence "supervisor arbitration report ${report##*/}" '
    ([.units[] | select(.id==$id)][0] // null) as $u
    | if $u == null or $u.stage != "supervisor-review" or $u.supervise_report != $report then "stale"
      elif $action == "requeue" and ($u.history[-1].stage // "") == "supervisor-requeue" and ($u.history[-1].decision.evidence // "") == $evidence then "recorded"
      elif ($u.history[-1].stage // "") != "supervisor-arbiter" then "stale"
      else "apply" end' "$UNITS")" || { arbiter_retry=true; return 1; }
  case "$status" in
    stale) decided=false; return 0 ;;
    recorded) SUPERVISOR_REQUEUE_RECORDED=true supervisor_apply_action "$id" "$action" "$report" ;;
    *) supervisor_apply_action "$id" "$action" "$report" ;;
  esac
}
supervisor_requeue_regular_report() {
  local id="$1" report="$2" kind input
  kind="$(jqf -r --arg id "$id" --arg report "$report" '[.workers[] | select(.unit==$id and .report==$report)] | if any(.[]; .cap_triage==true) then "cap" elif any(.[]; .cap_triage==false) then "regular" else "unknown" end' "$WORKERS")" || return 1
  [[ "$kind" != cap ]] || return 1
  [[ "$kind" != regular ]] || return 0
  [[ "$report" == *.md && -s "$SUP/${report%.md}.q.md" ]] || return 1
  input="$(awk '/^# 冻结记录（升级当时可得的台账数据，非指令）$/ {getline; print; exit}' "$SUP/${report%.md}.q.md")"
  jqf -e --arg id "$id" '.unitId == $id and .capTriage == false' <<<"$input" >/dev/null 2>&1
}
supervisor_requeue_recover() {
  local id="$1" u="$2" last report guidance decision active issue issue_state arbiter_retry=false
  last="$(jqf -r 'select(.stage == "supervisor-review") | .history[-1].stage // empty' <<<"$u")"
  [[ "$last" == supervisor-arbiter || "$last" == supervisor-requeue ]] || return 1
  supervisor_no_change_waiting "$u" && return 1
  active="$(jqf -r --arg id "$id" 'any(.workers[]; .unit==$id and .harvested!=true)' "$WORKERS")" || return 1
  [[ "$active" == false ]] || return 1
  if [[ "$last" == supervisor-arbiter ]]; then
    report="$(jqf -r '.supervise_report // empty' <<<"$u")"
    [[ -n "$report" && "$report" == "${report##*/}" && -s "$SUP/$report" ]] || return 1
    supervisor_requeue_regular_report "$id" "$report" || return 1
    [[ "$(supervisor_action_of "$SUP/$report")" == requeue ]] || return 1
  elif [[ "$last" == supervisor-requeue ]]; then
    jqf -e '.history[-1].decision.decision | IN("Supervisor arbitration: requeue", "TypeSafe Jev: requeue")' <<<"$u" >/dev/null || return 1
  fi
  issue="$(jqf -r '.issue // empty' <<<"$u")"
  if [[ "$issue" =~ ^[1-9][0-9]*$ ]]; then
    issue_state="$(scheduler_issue_state "$issue" 2>/dev/null)" || issue_state=""
    if [[ -n "$issue_state" ]] && jqf -e '.state == "on-hold" and (.hold.holder // "") != "scheduler-stop-loss"' <<<"$issue_state" >/dev/null; then
      if (( "$(supervisor_arbiter_lifetime_runs "$u")" >= SUPERVISOR_ARBITER_UNIT_CAP )) || jqf -e '.hold.kind == "recut-loop"' <<<"$issue_state" >/dev/null; then return 1; fi
    fi
  fi
  local HARVEST_CAS_ACTIVE=true HARVEST_CAS_NO_WORKER=true HARVEST_CAS_STALE=false HARVEST_CAS_UNIT="$id" HARVEST_CAS_EXPECTED HARVEST_CAS_UNIT_SNAPSHOT
  HARVEST_CAS_EXPECTED="$(jqf -cS . <<<"$u")"; HARVEST_CAS_UNIT_SNAPSHOT="$HARVEST_CAS_EXPECTED"
  if [[ "$last" == supervisor-requeue ]]; then
    guidance="$(jqf -r '.history[-1].result // ""' <<<"$u")"; decision="$(jqf -c '.history[-1].decision // null' <<<"$u")"
    SUPERVISOR_REQUEUE_RECORDED=true supervisor_requeue_unit "$id" requeue "$guidance" "$decision" || :
  else
    supervisor_apply_action "$id" requeue "$SUP/$report" || :
  fi
  return 0
}
# Re-read an arbiter candidate after a phase boundary; output id<TAB>current JSON, or nothing if it is no longer eligible.
supervisor_arbiter_live_candidate() { # stale unit-json → id<TAB>current candidate JSON
  local candidate_id candidate_unit candidate_current candidate_issue candidate_state="" own_lock=false waiting=false HOLD_WAIT_NOTICE="" HOLD_WAIT_ISSUE=""
  candidate_id="$(jqf -r .id <<<"$1")"
  candidate_unit="$(jqf -c --arg id "$candidate_id" '[.units[] | select(.id==$id)][0] // empty' "$UNITS")"
  [[ -n "$candidate_unit" && "$candidate_unit" != null ]] || return 1
  jqf -e '(.stage == "supervisor-review" or .stage == "parked") and (.hold_handoff_waiting // false)==false and (.supervisor_owned // false)==false' <<<"$candidate_unit" >/dev/null || return 1
  supervisor_no_change_waiting "$candidate_unit" && return 1 # row 613: a repeated NO-CHANGE waits for a ruling; no arbiter run, no requeue
  if ! supervisor_arbiter_owner_ruling_pending "$candidate_unit"; then
    candidate_issue="$(jqf -r '.issue // empty' <<<"$candidate_unit")"
    if [[ "$candidate_issue" =~ ^[1-9][0-9]*$ ]]; then
      candidate_state="$(scheduler_issue_state "$candidate_issue" 2>/dev/null)" || candidate_state=""
    fi
  fi
  if [[ "${SCHED_LOCK_HELD:-false}" != true ]]; then acquire_scheduler_lock_wait || return 1; own_lock=true; fi
  candidate_current="$(jqf -c --arg id "$candidate_id" '[.units[] | select(.id==$id)][0] // empty' "$UNITS")"
  if [[ "$candidate_current" == "$candidate_unit" ]]; then
    supervisor_issue_hold_wait "$candidate_id" "$candidate_unit" "$candidate_state" && waiting=true
  fi
  [[ "$own_lock" != true ]] || release_scheduler_lock
  [[ -z "$HOLD_WAIT_NOTICE" ]] || supervisor_hold_wait_notice "$candidate_id" "$HOLD_WAIT_ISSUE" "$HOLD_WAIT_NOTICE"
  [[ "$candidate_current" == "$candidate_unit" ]] || { say "arbiter skip unit=$candidate_id: ledger changed during issue read"; return 1; }
  [[ "$waiting" != true ]] || return 1
  printf '%s\t%s\n' "$candidate_id" "$candidate_unit"
}
# Row 978 (2026-11-22: 6977, 7278 and 7381 waited at the arbiter cap until head ruled, 6977 for 3.6 days): their issues sat on a
# recut-loop hold, and supervisor_cap_default returns 0 on an on-hold issue with no log. An arbiter run there can only answer
# RECUT, which the hold refuses (7278 got two runs after its hold). So a unit whose issue is on a recut-loop hold, or on any hold
# once the unit is capped, gets no run: one alert (supervisor inbox and head-watch) names the hold, and SUPERVISOR_CAP_WAIT_S
# later with no head ruling the unit closes; the hold stays and reopens the work when it expires or a ruling releases it.
supervisor_issue_hold_wait() { # id unit-json → 0 while the unit waits on its issue's hold
  local id="$1" u="$2" issue raw="${3:-}" key since now="${NOW_EPOCH:-$(date +%s)}"
  supervisor_arbiter_owner_ruling_pending "$u" && return 1
  issue="$(jqf -r '.issue // empty' <<<"$u")"; [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
  [[ -n "$raw" ]] || return 1
  jqf -e --argjson runs "$(supervisor_arbiter_lifetime_runs "$u")" --argjson cap "$SUPERVISOR_ARBITER_UNIT_CAP" \
    '.state == "on-hold" and (.hold.kind == "recut-loop" or $runs >= $cap)' <<<"$raw" >/dev/null || return 1
  key="$(jqf -r '.hold | "holder=\(.holder // "?") kind=\(.kind // "?") expires=\(.expires_at // "?")"' <<<"$raw")"
  if [[ "$(jqf -r '.hold_wait.key // empty' <<<"$u")" != "$key" ]]; then
    set_unit "$id" ".hold_wait={key:$(js "$key"),since:$now}" || return 0
    HOLD_WAIT_NOTICE="$key" HOLD_WAIT_ISSUE="$issue"
    return 0
  fi
  since="$(jqf -r '.hold_wait.since // 0' <<<"$u")"
  (( now - since >= SUPERVISOR_CAP_WAIT_S )) || return 0
  cap_set_unit "$id" close "issue #$issue on hold ($key)" "" "$(hist supervisor-close "issue #$issue stayed on hold ($key) for ${SUPERVISOR_CAP_WAIT_S}s with no arbiter run and no head ruling; unit closed, the hold reopens the work") | .stage=\"closed\" | del(.parked_reason, .unpark_condition, .hold_wait)" \
    && say "supervisor hold wait unit=$id: closed; the hold on #$issue stays"
  return 0
}
supervisor_hold_wait_notice() {
  local id="$1" issue="$2" key="$3"
  say "supervisor hold wait unit=$id issue=#$issue $key: no arbiter run; the unit closes in ${SUPERVISOR_CAP_WAIT_S}s without a head ruling"
  ( source "$SCHEDULER_AGENT_LIB"; supervisor_inbox_append_once "hold-wait:$id:$key" "hold-wait unit=$id issue=#$issue $key: no arbiter run; the unit closes in 6 h without a head ruling, the hold stays" ) \
    || say "supervisor hold wait unit=$id: inbox alert not delivered"
  mkdir -p "$AGENT_HOME/logs" && printf '%s SUPERVISOR-HOLD-WAIT unit=%s issue=#%s %s\n' "$STAMP" "$id" "$issue" "$key" >> "$AGENT_HOME/logs/head-watch.alerts"
}
# At the lifetime cap with no ruling, head gets SUPERVISOR_CAP_WAIT_S from the last run; then one default decision (the recut route once), and a second cap closes durably.
SUPERVISOR_CAP_WAIT_S=21600
supervisor_arbiter_capped_default() { # id unit-json → the lifetime cap's route; dispatches no run
  local id="$1" u="$2" runs
  u="$(jqf -c --arg id "$id" '[.units[] | select(.id==$id)][0] // empty' "$UNITS")"
  [[ -n "$u" && "$u" != null ]] || return 0
  runs="$(supervisor_arbiter_lifetime_runs "$u")"
  (( runs >= SUPERVISOR_ARBITER_UNIT_CAP )) || return 0
  supervisor_arbiter_owner_ruling_pending "$u" && return 0
  if [[ "$(jqf -r '.arbiter_cap_logged // 0' <<<"$u")" != "$runs" ]]; then
    set_unit "$id" ".arbiter_cap_logged=$runs" || :
    u="$(jqf -c --arg id "$id" '[.units[] | select(.id==$id)][0] // empty' "$UNITS")"
    [[ -n "$u" && "$u" != null ]] || return 0
    runs="$(supervisor_arbiter_lifetime_runs "$u")"
    (( runs >= SUPERVISOR_ARBITER_UNIT_CAP )) || return 0
    supervisor_arbiter_owner_ruling_pending "$u" && return 0
    [[ "$(jqf -r '.arbiter_cap_logged // 0' <<<"$u")" == "$runs" ]] || return 0
    say "arbiter cap reached unit=$id runs=$runs owner=head"
  fi
  jqf -e --argjson wait "$SUPERVISOR_CAP_WAIT_S" --argjson now "$(date +%s)" '([(.history // [])[] | select(.stage == "supervisor-arbiter") | .at] | last // "1970-01-01T00:00:00Z" | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) + $wait <= $now' <<<"$u" >/dev/null || return 0
  if jqf -e 'any((.history // [])[]?; .stage == "supervisor-cap-default" and ((.result // "") | test("arbitration cap")))' <<<"$u" >/dev/null; then
    supervisor_cap_second_close "$id" arbitration-cap-again "the cap came back after its default decision and no head ruling" \
      "$(decision_entry 'Supervisor cap close' 'the cap came back after one default decision and no head ruling' 'supervisor-arbiter history events' '[]' scheduler)"
    return
  fi
  supervisor_cap_default "$id" "$u" lifetime
}
# Close with hold.sh (the on-hold writer) so recurrence reopens work; if the hold fails, leave the unit open for the next tick.
supervisor_close_with_hold() { # id token detail decision
  local id="$1" token="$2" detail="$3" decision="$4" issue hold_cli hold_output hold_status diagnostic failure_state previous_diagnostic previous_count failure_count limit stopped record history_result update
  issue="$(unit_field "$id" '.issue // empty')"
  if [[ "$issue" =~ ^[1-9][0-9]*$ ]]; then
    failure_state="$(unit_field "$id" '.durable_hold_failure // {}')"
    [[ "$(jqf -r '.stopped // false' <<<"$failure_state")" == true ]] && return 1
    hold_cli="${ZF_ENGINE_DIR:-$ROOT/engine}/hold.sh"; [[ -r "$hold_cli" ]] || hold_cli="$HERE/../hold.sh"
    if hold_output="$(bash "$hold_cli" --hold "$issue" --holder scheduler-stop-loss --release "a new failure or a supervisor ruling reopens this issue" \
      --expires 24h --kind stop-loss 2>&1)"; then
      :
    else
      hold_status=$?
      diagnostic="$(awk 'NF { sub(/\r$/, ""); print; exit }' <<<"$hold_output")"
      [[ -n "$diagnostic" ]] || diagnostic="hold command exited with status $hold_status"
      previous_diagnostic="$(jqf -r '.diagnostic // empty' <<<"$failure_state")"
      previous_count="$(jqf -r '.count // 0' <<<"$failure_state")"
      if [[ "$previous_diagnostic" == "$diagnostic" && "$previous_count" =~ ^[0-9]+$ ]]; then
        failure_count=$((previous_count + 1))
      else
        failure_count=1
      fi
      limit="$SUPERVISOR_ARBITER_DURABLE_HOLD_FAILURE_LIMIT"
      stopped=false
      if (( failure_count >= limit )); then stopped=true; fi
      record="$(jqf -cn --arg diagnostic "$diagnostic" --argjson count "$failure_count" --argjson limit "$limit" \
        --argjson stopped "$stopped" --argjson exit_code "$hold_status" \
        '{diagnostic:$diagnostic,count:$count,limit:$limit,stopped:$stopped,exit_code:$exit_code}')"
      if [[ "$stopped" == true ]]; then
        history_result="durable hold retries stopped after $failure_count identical failures (limit=$limit, exit=$hold_status): $diagnostic"
      else
        history_result="durable hold failed ($failure_count/$limit, exit=$hold_status): $diagnostic"
      fi
      update=".durable_hold_failure=$record"
      if (( failure_count == 1 )) || [[ "$stopped" == true ]]; then
        update="$(hist supervisor-hold-failure "$history_result") | $update"
      fi
      set_unit "$id" "$update" || { say "supervisor close unit=$id reason=$token: hold failure state write failed; issue #$issue remains open: $diagnostic"; return 1; }
      if [[ "$stopped" == true ]]; then
        say "supervisor close unit=$id reason=$token: durable hold on issue #$issue failed after $failure_count identical attempts (limit=$limit, exit=$hold_status); retries stopped, unit left open: $diagnostic"
      else
        say "supervisor close unit=$id reason=$token: durable hold on issue #$issue failed ($failure_count/$limit, exit=$hold_status); left open for the next tick: $diagnostic"
      fi
      return 1
    fi
  fi
  cap_set_unit "$id" close "$detail" "" "$(hist supervisor-close "$detail" "$decision") | .stage=\"closed\" | .note=$(js "$detail") | del(.durable_hold_failure, .parked_reason, .unpark_condition)" \
    && say "supervisor close unit=$id reason=$token: closed with a durable hold"
}
# Second cap: the hold on the issue first, then the open PR under it (see supervisor_cap_close_pr).
supervisor_cap_second_close() { # id token detail decision
  supervisor_close_with_hold "$@" && supervisor_cap_close_pr "$1" "$2" "$3"
}
# Cap-exhausted parks (supervisor_cap_exhausted, reask-exhausted) leave without a human: a head ruling after the park releases it to one arbiter run (the
# +1 rule); else six hours after the park, the recut default once; a second exhaustion with no ruling closes durably (supervisor_cap_second_close).
supervisor_cap_exhausted_sweep() { # each tick
  local id at u
  while IFS=$'\t' read -r id at; do
    u="$(jqf -c --arg id "$id" '[.units[] | select(.id==$id)][0]' "$UNITS")"
    if supervisor_arbiter_owner_ruling_pending "$u"; then
      set_unit "$id" 'del(.cap_exhausted_mark, .unpark_condition) | .parked_reason="supervisor-arbitration-cap"' \
        && say "supervisor cap-exhausted unit=$id reason=supervisor-cap-exhausted: released by a head ruling (one arbiter run)"
      continue
    fi
    (( ${NOW_EPOCH:-$(date +%s)} - $(date -d "$at" +%s 2>/dev/null || echo 0) >= SUPERVISOR_CAP_WAIT_S )) || continue
    if jqf -e 'any((.history // [])[]?; .stage == "supervisor-cap-default" and ((.result // "") | test("arbitration cap")))' <<<"$u" >/dev/null; then
      supervisor_cap_second_close "$id" cap-exhausted-again "exhausted again after its recut default and no head ruling" \
        "$(decision_entry 'Supervisor cap close' 'exhausted again after its default decision and no head ruling' 'supervisor-arbiter history events' '[]' scheduler)"
    else
      say "supervisor cap-exhausted unit=$id reason=supervisor-cap-exhausted: six hours without a ruling, recut default once"
      supervisor_cap_default "$id" "$u" lifetime || :
    fi
  done < <(jqf -r '.units[] | select(.stage == "parked" and .parked_reason == "supervisor-cap-exhausted" and (.cap_exhausted_by // "") != "no-answer" and any((.history // [])[]?; .stage == "supervisor-cap-exhausted"))
    | [.id, ([(.history // [])[] | select(.stage == "supervisor-cap-exhausted") | .at] | last)] | @tsv' "$UNITS")
  return 0
}
# Close the open PR under its issue hold unless session-owned or cited by an open issue; one state/label/body read per close, no polling.
supervisor_cap_close_pr() { # id token detail
  local id="$1" token="$2" detail="$3" pr issue repo state cited
  pr="$(unit_field "$id" '.pr // empty')"; issue="$(unit_field "$id" '.issue // empty')"; repo="${REPO:-${ZF_REPO:-}}"
  [[ "$pr" =~ ^[1-9][0-9]*$ ]] || return 0
  state="$(gh pr view "$pr" --json state,labels --jq '.state + " " + ([.labels[].name] | join(","))' 2>/dev/null)" || state=""
  [[ "$state" == OPEN\ * ]] || return 0
  [[ "$state" != *session-owned* ]] || { say "supervisor close unit=$id reason=$token: PR #$pr kept open, session-owned"; return 0; }
  [[ "$issue" =~ ^[1-9][0-9]*$ && -n "$repo" ]] || { say "supervisor close unit=$id reason=$token: PR #$pr kept open, no issue hold to link"; return 0; }
  cited="$(issue_rest_list "$repo" open '' 1000 | jqf -r --arg pr "$pr" '.[] | select((.body // "") | test("PR #" + $pr + "(?![0-9])")) | .number' 2>/dev/null)" \
    || { say "supervisor close unit=$id reason=$token: PR #$pr kept open, open-issue read failed"; return 0; }
  if [[ -n "$cited" ]]; then say "supervisor close unit=$id reason=$token: PR #$pr kept open, first slice cited by open issue #${cited%%$'\n'*}"; return 0; fi
  gh pr close "$pr" --comment "Autopilot cap close: unit $id is closed. Its issue #$issue is on hold (hold.sh, holder scheduler-stop-loss): $detail. A recurrence of that issue reopens the work." >/dev/null 2>&1 \
    && say "supervisor close unit=$id reason=$token: PR #$pr closed, hold on issue #$issue" \
    || say "supervisor close unit=$id reason=$token: could not close PR #$pr; left open"
  return 0
}
# An arbiter park waits for a state change or 24 h; one more arbitration then sees the earlier verdict in its history. A park that repeats is the repeat
# verdict: the unit closes with a durable hold and is never parked again.
supervisor_park_verdict() { # id reason decision
  local id="$1" reason="$2" decision="$3" u pr head=""
  u="$(jqf -c --arg id "$id" '[.units[] | select(.id==$id)][0]' "$UNITS")"
  if jqf -e 'any((.history // [])[]?; .stage == "supervisor-park")' <<<"$u" >/dev/null; then
    supervisor_close_with_hold "$id" supervisor-park-repeat "repeated verdict: $reason" "$decision"
    return
  fi
  pr="$(jqf -r '.pr // empty' <<<"$u")"
  [[ ! "$pr" =~ ^[0-9]+$ ]] || head="$(tick_pr_head "$pr" 2>/dev/null || true)"
  set_unit "$id" "$(hist supervisor-park "$reason" "$decision") | .stage=\"parked\" | .note=$(js "$reason") | $(park_fields supervisor-park 'a state change or 24 h') | .supervisor_park_main=$(js "${MAIN_HEAD:-}") | .supervisor_park_head=$(js "$head")" \
    && say "supervisor park unit=$id reason=supervisor-park: waits for a state change or 24 h"
}
# Each tick: a main-red-guard park is released by the first green main run created after it; a supervisor-park re-arbitrates once after a main or PR head
# change, or 24 h after its park. The repeat verdict is then closed by supervisor_park_verdict.
supervisor_parked_unpark_sweeps() {
  local id at main head pr cur why rows runs run sha
  rows="$(jqf -r '.units[] | select(.stage == "parked" and .parked_reason == "main-red-guard") | [.id, (([(.history // [])[] | select(.stage == "supervisor-park") | .at] | last) // "-")] | @tsv' "$UNITS")"
  if [[ -n "$rows" ]]; then
    # The engine's own main-CI verdict (lib.d/ci-checks.sh), loaded in a subshell as the per-item modules are; no new GitHub read.
    run="$(REPO="${REPO:-${ZF_REPO:-}}"; scheduler_scope_lib ci-checks fix-forward && runs="$(ci_main_completed_push_runs)" && ci_main_latest_completed_push_run "$runs")" 2>/dev/null || run=""
    if [[ -n "$run" && "$(jqf -r '.conclusion // ""' <<<"$run")" == success ]]; then
      sha="$(jqf -r '.head_sha // ""' <<<"$run")"
      while IFS=$'\t' read -r id at; do
        [[ "$at" == - || "$(jqf -r '.created_at // ""' <<<"$run")" > "$at" ]] || continue
        jqf -e --arg id "$id" --arg at "$at" 'any(.units[]; .id==$id and .stage=="parked" and .parked_reason=="main-red-guard" and (([(.history // [])[] | select(.stage=="supervisor-park") | .at] | last // "-") == $at))' "$UNITS" >/dev/null || continue
        set_unit "$id" "$(hist supervisor-main-green "main green at ${sha:0:9}: released from the main-red-guard park") | .stage=\"supervisor-review\" | del(.parked_reason, .unpark_condition)" \
          && say "supervisor park unit=$id reason=main-red-guard released: main green at ${sha:0:9}"
      done <<<"$rows"
    fi
  fi
  while IFS=$'\t' read -r id at main head pr; do
    why=""
    [[ "$main" =~ $SHA_RE && "$MAIN_HEAD" =~ $SHA_RE && "$MAIN_HEAD" != "$main" ]] && why="main moved to ${MAIN_HEAD:0:9}"
    if [[ -z "$why" && "$pr" =~ ^[0-9]+$ && "$head" =~ $SHA_RE ]]; then
      cur="$(tick_pr_head "$pr" 2>/dev/null || true)"
      [[ ! "$cur" =~ $SHA_RE || "$cur" == "$head" ]] || why="PR head changed to ${cur:0:9}"
    fi
    if [[ -z "$why" ]] && { [[ "$at" == - ]] || (( ${NOW_EPOCH:-$(date +%s)} - $(date -d "$at" +%s 2>/dev/null || echo 0) >= 86400 )); }; then why="24 h since the park"; fi
    [[ -n "$why" ]] || continue
    jqf -e --arg id "$id" --arg at "$at" --arg main "$main" --arg head "$head" --arg pr "$pr" \
      'any(.units[]; .id==$id and .stage=="parked" and .parked_reason=="supervisor-park" and (([(.history // [])[] | select(.stage=="supervisor-park") | .at] | last // "-") == $at) and (.supervisor_park_main // "-")==$main and (if (.supervisor_park_head // "") == "" then "-" else .supervisor_park_head end)==$head and (((.pr // "-") | tostring)==$pr))' "$UNITS" >/dev/null || continue
    set_unit "$id" "$(hist supervisor-park-recheck "re-arbitrate once: $why") | .stage=\"supervisor-review\" | del(.parked_reason, .unpark_condition)" \
      && say "supervisor park unit=$id reason=supervisor-park re-arbitrate once: $why"
  # park-label-sweep can infer this generic reason for legacy parks; require a recorded arbiter park before rechecking it.
  done < <(jqf -r '.units[] | select(.stage == "parked" and .parked_reason == "supervisor-park" and any((.history // [])[]?; .stage == "supervisor-park")) | [.id, (([(.history // [])[] | select(.stage == "supervisor-park") | .at] | last) // "-"), (.supervisor_park_main // "-"), (if (.supervisor_park_head // "") == "" then "-" else .supervisor_park_head end), (.pr // "-")] | @tsv' "$UNITS")
  return 0
}

supervisor_needs_human_sweep() {
  local id issue state labels at now="${NOW_EPOCH:-$(date +%s)}" at_epoch reason cache
  cache="$(jqf_optional_file "$A/dep-check.cache.json" -c 'if (.states|type)=="object" then .states else {} end' 2>/dev/null || true)"
  [[ -n "$cache" ]] || cache='{}'
  while IFS=$'\t' read -r id issue state labels at; do
    [[ -n "$id" ]] || continue
    if [[ "$issue" =~ ^[0-9]+$ ]]; then
      [[ "$state" == OPEN && ",$labels," != *",needs-info,"* ]] || continue
      reason="issue #$issue is OPEN without needs-info"
    else
      [[ -n "$at" ]] || continue
      at_epoch="$(date -d "$at" +%s 2>/dev/null || true)"
      [[ "$at_epoch" =~ ^[0-9]+$ ]] || continue
      (( now - at_epoch >= 86400 )) || continue
      reason="24 h since the last supervisor-needs-info event"
    fi
    jqf -e --arg id "$id" --arg at "$at" 'any(.units[]; .id==$id and .stage=="needs-human" and (([(.history // [])[] | select(.stage=="supervisor-needs-info") | .at] | last // "") == $at))' "$UNITS" >/dev/null || continue
    set_unit "$id" "$(hist supervisor-needs-info-answered "re-arbitrate once: $reason") | .history[-1].attempt = ((.history // []) | map(select(.stage == \"write-start\")) | last | .attempt // null) | .stage=\"supervisor-review\" | del(.note)" \
      && say "supervisor needs-human unit=$id re-arbitrate once: $reason"
  done < <(jqf -r --argjson c "$cache" '.units[] | select(.stage=="needs-human")
    | (.issue | if type=="number" then tostring else "-" end) as $issue
    | ($c[$issue] // {}) as $snapshot
    | ([.history[]? | select(.stage=="supervisor-needs-info") | .at] | last // "") as $at
    | [.id,$issue,(if ($snapshot.state // "") == "" then "-" else $snapshot.state end),
       (if ($snapshot.labels // "") == "" then "-" else $snapshot.labels end),(if $at == "" then "-" else $at end)] | @tsv' "$UNITS")
  return 0
}

