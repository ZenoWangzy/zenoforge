declare -F hand_priority_state_file >/dev/null 2>&1 || source "$(dirname -- "${BASH_SOURCE[0]}")/../../dispatch-load-guard.sh"
declare -F slow_call_yield >/dev/null 2>&1 || source "$(dirname -- "${BASH_SOURCE[0]}")/lock-free-calls.sh"
# Per-row step timing for dispatch_pending: dmark charges the microseconds since the last mark to a named step, dispatch_steps_say logs
# the pass's `dispatch detail steps` line (name=secs/count). All use dispatch_pending's locals (dynamic scope, like intake_mark).
# dstep runs a command and marks it; dcapture does the same for `var="$(command)"`; both return the command's status, so the call sites
# keep their `|| continue`. A row's unmarked skip, park or escalate path lands in after_<last step> at the next row's top.
source "$(dirname -- "${BASH_SOURCE[0]}")/dispatch-timing.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/risk-tiered-review.sh"
source "$(dirname -- "${BASH_SOURCE[0]}")/dispatch-runnable.sh"; declare -F ci_priority_queue_refresh >/dev/null 2>&1 || source "${BASH_SOURCE[0]%/*}/ci-runner-priority.sh"
declare -F cpu_snapshot >/dev/null 2>&1 || source "$(dirname -- "${BASH_SOURCE[0]}")/cpu-profile.sh"
dispatch_live_prime() { local started=$SECONDS; refresh_live_worker_cache; TICK_LIVE_CENSUS_READY=true; TICK_LIVE_CENSUS_SECS=$((SECONDS - started)); say "dispatch detail pass_live_census_secs=${TICK_LIVE_CENSUS_SECS}s"; dmark live_workers; }
migrate_direct_main_units_to_pr() {
  local id pr stage active next policy approved reviewed pending=false marker tmp candidates active_workers='{}'
  [[ -n "${A:-}" ]] || return 1
  marker="$A/.direct-main-lanes-migrated"
  [[ ! -e "$marker" ]] || return 0
  policy="$(lane_policy_blob)"
  if [[ -r "$WORKERS" ]]; then
    active_workers="$(jqf -c 'reduce (.workers[]? | select(.harvested!=true)) as $worker ({}; .[$worker.unit]=true)' "$WORKERS")" || return 1
  fi
  candidates="$(jqf -r --argjson active "$active_workers" '.units[] | select((.lane=="direct-main" and .stage!="landed" and .stage!="closed")
    or (.legacy_direct_main==true and (.pr // null)==null and (.stage|IN("review-pending","rereview-pending","repair-pending","ready-to-merge","landing"))))
    | [.id, (.pr // "-"), .stage, ($active[.id] // false)] | @tsv' "$UNITS")" || return 1
  while IFS=$'\t' read -r id pr stage active; do
    [[ -n "$id" ]] || continue
    if [[ "$active" == true ]]; then
      pending=true
      continue
    fi
    next="$stage"
    if [[ "$pr" == - && "$stage" =~ ^(review-pending|rereview-pending|repair-pending|ready-to-merge|landing)$ ]]; then
      next=implement-pending
      set_unit "$id" "$(hist delivery-lane-migrated 'direct-main retired; implementation must publish a PR branch') | .lane=\"pr\" | .legacy_direct_main=true | .lane_policy=$(js "$policy") | .stage=\"$next\" | .approved_sha=null | .reviewed_sha=null | .reviewed_pr_head=null" || return 1
    else
      [[ "$pr" == - || "$stage" != landing ]] || next=ready-to-merge
      approved="$(unit_field "$id" '.approved_sha // empty')"
      reviewed="$(unit_field "$id" '.reviewed_pr_head // empty')"
      if [[ "$pr" != - && "$next" == ready-to-merge && "$approved" =~ $SHA_RE && "$reviewed" =~ $SHA_RE && "$reviewed" != "$approved" ]]; then
        set_unit "$id" "$(hist delivery-lane-migrated 'direct-main retired; stale approval must be reviewed on the PR head') | .lane=\"pr\" | .lane_policy=$(js "$policy") | .stage=$(js "$next") | .approved_sha=null | .reviewed_sha=null | .reviewed_pr_head=null" || return 1
      else
        set_unit "$id" "$(hist delivery-lane-migrated 'direct-main retired; routing through PR') | .lane=\"pr\" | .lane_policy=$(js "$policy") | .stage=$(js "$next")$( [[ "$pr" == - ]] && printf ' | .legacy_direct_main=true' )" || return 1
      fi
    fi
  done <<< "$candidates"
  [[ "$pending" != true ]] || return 0
  tmp="$marker.tmp"
  printf '%s\n' complete > "$tmp" && mv -- "$tmp" "$marker"
}
# checkout_pr_head 拒绝检出时（本地分支带未推送的修复提交）：分支严格领先 PR head 且含 origin/main 没有的提交就快进推送，
# 下一拍评审新 head；只有分叉分支转 supervisor 并写明两个 head，瞬时失败静默返回、下一拍重试（row 553，issue-6965 循环 3 h）。
recover_local_ahead_head() { if [[ -z "${AGED_PR_ADMISSION_FD:-}" ]] && declare -F aged_pr_admission_run >/dev/null 2>&1; then aged_pr_admission_run recover_local_ahead_head "$@"; return $?; fi
  local id=$1 wt=$2 pr_head=$3 branch=$4 local_head push_out pr_num; if declare -F aged_pr_reserved >/dev/null 2>&1 && aged_pr_reserved "$(unit_field "$id" '.pr // empty')" "$(unit_field "$id" '.issue // empty')"; then return 1; fi
  local_head="$(git -C "$wt" rev-parse -q --verify "refs/heads/$branch^{commit}" 2>/dev/null || true)"
  # 下面四种情况 checkout_pr_head 没有拒绝分支，失败是瞬时的（拉取失败、PR head 刚被推动）：静默返回，下一拍重试。
  [[ "$local_head" =~ $SHA_RE && "$local_head" != "$pr_head" ]] || return 1
  git -C "$wt" fetch -q origin main 2>/dev/null || true
  if git -C "$wt" merge-base --is-ancestor "$local_head" "$pr_head" 2>/dev/null \
    || git -C "$wt" merge-base --is-ancestor "$local_head" refs/remotes/origin/main 2>/dev/null; then
    return 1
  fi
  if ! pr_branch_writer_gate "$id" "$(unit_field "$id" '.pr // empty')" "$pr_head"; then [[ -z "$(git -C "$wt" status --porcelain)" ]] || return 1; pr_num="$(unit_field "$id" '.pr // empty')"; git check-ref-format "refs/autopi/local-ahead/$id/$local_head" >/dev/null 2>&1 || return 1; checkout_pr_head "$wt" "$pr_num" "$pr_head" "$pr_head" || return 1; git -C "$wt" update-ref "refs/autopi/local-ahead/$id/$local_head" "$local_head" && git -C "$wt" update-ref "refs/heads/$branch" "$pr_head" "$local_head" && git -C "$wt" checkout -q "$branch" || return 1; say "review checkout restored teammate-owned PR head=$pr_head; preserved local head=$local_head unit=$id"; return 0; fi
  if ! git -C "$wt" merge-base --is-ancestor "$pr_head" "$local_head" 2>/dev/null; then
    # 分叉：既不在 PR head 之上，也不在 origin/main 之内，会每拍循环，只有这种情况转 supervisor。
    to_supervisor "$id" "PR head $pr_head unavailable: local $branch $local_head diverged from the PR head and from origin/main"
    return 1
  fi
  if push_out="$(git -C "$wt" push origin "refs/heads/$branch:refs/heads/$branch" 2>&1)"; then
    set_unit "$id" "$(hist review-push-recovered "engine pushed local $local_head to $branch over PR head $pr_head")"
    say "review-push-recovered unit=$id: $pr_head -> $local_head on $branch"
    return 0
  fi
  push_out="$(grep -am1 -E '(! \[remote rejected\]|^error:|^fatal:|^remote:)' <<<"$push_out" | cut -c1-160)"
  to_supervisor "$id" "local $local_head on $branch is ahead of PR head $pr_head but publishing it failed: ${push_out:-git push exited nonzero}"
  return 1
}
implement_report_sections() {
  local unit="${1:-${u:-}}" criteria row unit_key rc
  cat <<'EOF'
报告必须包含以下章节（标题行只写章节名，例如单独一行 `## how`，说明写在标题下一行）：
## how
说明触及代码目前如何工作。
## why
说明当初如此编写的原因，引用至少一个 7 位以上十六进制提交 SHA 或 #N issue。
## decision-log
记录尝试、失败原因、最终选择和验证；最后一个非空行写成 `Next lever: none`，或 `Next lever: <action> | evidence: <source> | proof: <check>`。
EOF
  [[ -n "$unit" ]] || return 0
  if incident_labels_match_json "$unit" "${INCIDENT_LABELS:-$INCIDENT_DEFAULT_LABELS_JSON}"; then
    cat <<'EOF'
## root-cause
指出系统首次出错的位置，并引用原始日志行和仓库 file:line。
## recurrence-guard
kind: <architecture|state|script|lint|test>
escape-test: <package>/<test>（kind=test 时填写并注册；其他 kind 可删除此行）
写明 guard file:line；测试类型的 guard 要注册对应的 escape test。
## prior-art
研究成熟方案，说明采用的方案并给出直接 http(s) 来源；提到升级时附上 Escalation reference。
EOF
  fi
  unit_key="$(jqf -r '.id // .issue // empty' <<<"$unit")"
  criteria="$(jqf -r '.task // empty' <<<"$unit" | python3 "$(dirname -- "${BASH_SOURCE[0]}")/acceptance-criteria-coverage.py" --criteria-markdown 2>/dev/null)" || {
    rc=$?
    say "implement_report_sections unit=$unit_key rc=$rc acceptance-criteria-coverage.py"
    return 0
  }
  [[ "$criteria" == *'- [ ] '* ]] || return 0
  printf '%s\n' '## acceptance-criteria coverage' \
    '本 issue 有验收标准，self-check 会逐条核对这一节：保留下面的表头，每条标准一行，第一列逐字照抄，第二列写实现它的生产代码 file:line（不能是测试文件）。' \
    '| Acceptance criterion | Production call site (file:line) |' '| --- | --- |'
  while IFS= read -r row; do
    [[ "$row" == '- [ ] '* ]] || continue
    row="${row#- \[ \] }"; printf '| %s | |\n' "${row//|/\\|}"
  done <<<"$criteria"
}
feature_verification_prompt() { # lane brief → product feature evidence instructions
  local verify_command proof_command=''
  verify_command="$(jqf -r '.verify_command // empty' <<<"$2")"
  if [[ -n "$verify_command" ]]; then
    proof_command="Run python3 $PROOF_BROWSER_RUN_SCRIPT_PATH --json <proof-path> -- $verify_command <proof-path> only when a candidate target already serves this build."
  fi
  cat <<EOF
Feature verification plan (from ticket-declared paths): $2
After implementation, refresh IDs from the actual changed paths with node $VERIFICATION_PLAN_SCRIPT_PATH --root . --base origin/main --head HEAD.
$proof_command
The wrapper records shared-browser lock wait and proof run time in the proof JSON and proof-browser-runs.jsonl. Record the absolute path on one report line, Proof: <path>. If no candidate target exists, record Proof: unavailable <reason> and do not build a local stack. Review requires a valid proof for head when the plan matches a feature: a missing, invalid, stale or failing proof, or Proof: unavailable, sends the unit back to repair once and then to the supervisor. Pending or red CI never blocks the merge lane through this path.
EOF
}
# Why a unit did not start: one `dispatch why` line when its gate differs from the last gate logged for it. dispatch_skip, room_for and
# footprint_room pass the unit as why_unit (dynamic scope). The last gate per unit lives in $A/.dispatch-why (unit TAB gate); a start clears it.
declare -gA DISPATCH_WHY_LAST=()
DISPATCH_WHY_DIRTY=false
declare -gA DISPATCH_CAP_TRIED=() TICK_FOOTPRINT_CAP_TRIED=()
# Units this pass set or cleared (value gate, or "-" for cleared). Save merges only these into the file: a refill that overlaps a full tick
# saved its whole stale map over the tick's newer gates (issue-5802 stayed on self-fix-refill in the file after host-capacity was logged),
# so the next change for that unit was judged "same gate" and never logged.
declare -gA DISPATCH_WHY_TOUCHED=()
dispatch_why() { # unit gate [detail]
  local why_key="${2:-}"
  [[ -n "${1:-}" && -n "${2:-}" ]] || return 0
  [[ "$2" != footprint-error || -z "${3:-}" ]] || why_key+=" detail=$3"
  [[ "${DISPATCH_WHY_LAST[$1]:-}" != "$why_key" ]] || return 0
  DISPATCH_WHY_LAST[$1]="$why_key"; DISPATCH_WHY_TOUCHED[$1]="$why_key"; DISPATCH_WHY_DIRTY=true
  say "dispatch why unit=$1 gate=$2${3:+ detail=$3}"
  if declare -F factory_dispatch_record_gate >/dev/null; then
    factory_dispatch_record_gate "$1" "$2" || say "factory dispatch event append failed unit=$1 gate=$2"
  fi
}
dispatch_why_reason() { [[ -n "${1:-}" && -n "${2:-}" ]] || return 0; say "dispatch why unit=$1 reason=$2"; }
dispatch_cap_tried_load() {
  local unit
  DISPATCH_CAP_TRIED=()
  [[ -n "${A:-}" && -r "$A/.dispatch-cap-tried" ]] || return 0
  while IFS= read -r unit; do [[ -n "$unit" ]] && DISPATCH_CAP_TRIED[$unit]=true; done < "$A/.dispatch-cap-tried"
  return 0
}
dispatch_cap_tried_order() { # rows: keep the existing order within both groups, but visit never-tried units first
  local tried issue_states="${DISPATCH_ISSUE_STATES:-}"; [[ -n "$issue_states" ]] || issue_states='{}'
  tried="$(printf '%s\n' "${!DISPATCH_CAP_TRIED[@]}" | jqf -Rsc 'split("\n") | map(select(length > 0))')"
  jqf -L "$ENGINE_ROOT/engine" --argjson intake "$(jqf -c '.intake_priority // {}' <<<"$CFG")" --slurpfile config "$(hand_priority_state_file)" --slurpfile prs <(printf '%s' "${DISPATCH_PR_CENSUS:-${TICK_PRS:-[]}}") --slurpfile issues <(printf '%s' "$issue_states") -sc --argjson tried "$tried" 'import "intake-priority-policy" as p; ($intake + {teammate_pr_authors:$config[0].teammate_pr_authors,reporter_label:$config[0].reporter_label}) as $cfg | ($prs[0] | p::intake_dispatch_prs) as $authors | to_entries | sort_by([(if p::intake_priority_enabled($cfg) then (p::intake_dispatch_tier(p::intake_dispatch_current(.value; $authors; $issues[0]; $cfg); $cfg) | if . < 3 then . else 3 end) else 3 end), (.value.id as $id | $tried | index($id)) != null, .key]) | .[].value' <<<"$1"
}
dispatch_cap_tried_save() { # persist this epoch's cap slots; clear it once every pending dispatch unit has had one
  local ids unit complete=true tmp
  local -A pending=() next=()
  local -a pending_order=()
  [[ -n "${A:-}" && -n "${UNITS:-}" ]] || return 0
  ids="$(jqf -r '.units[] | select(.stage | IN("implement-pending","repair-pending","review-pending","rereview-pending")) | .id' "$UNITS" 2>/dev/null)" || return 0
  while IFS= read -r unit; do
    [[ -n "$unit" ]] || continue
    pending[$unit]=true; pending_order+=("$unit")
  done <<<"$ids"
  for unit in "${!DISPATCH_CAP_TRIED[@]}"; do [[ -n "${pending[$unit]+x}" ]] && next[$unit]=true; done
  for unit in "${!TICK_FOOTPRINT_CAP_TRIED[@]}"; do [[ -n "${pending[$unit]+x}" ]] && next[$unit]=true; done
  for unit in "${pending_order[@]}"; do [[ -n "${next[$unit]+x}" ]] || { complete=false; break; }; done
  [[ "$complete" != true ]] || next=()
  tmp="$A/.dispatch-cap-tried.tmp"
  {
    for unit in "${pending_order[@]}"; do
      [[ -n "${next[$unit]+x}" ]] || continue
      printf '%s\n' "$unit"
    done
  } > "$tmp" && mv -f -- "$tmp" "$A/.dispatch-cap-tried" || :
  DISPATCH_CAP_TRIED=()
  for unit in "${!next[@]}"; do DISPATCH_CAP_TRIED[$unit]=true; done
  return 0
}
dispatch_why_clear() { # unit: it started, so its next skip is news again
  [[ -n "${1:-}" && -n "${DISPATCH_WHY_LAST[$1]:-}" ]] || return 0
  unset 'DISPATCH_WHY_LAST[$1]'; DISPATCH_WHY_TOUCHED[$1]=-; DISPATCH_WHY_DIRTY=true
}
dispatch_why_load() {
  local unit gate
  DISPATCH_WHY_LAST=(); DISPATCH_WHY_TOUCHED=(); DISPATCH_WHY_DIRTY=false
  [[ -n "${A:-}" && -r "$A/.dispatch-why" ]] || return 0
  while IFS=$'\t' read -r unit gate; do [[ -n "$unit" && -n "$gate" ]] && DISPATCH_WHY_LAST[$unit]="$gate"; done < "$A/.dispatch-why"
  return 0
}
dispatch_why_save() { # merges this pass's changes into the file as it is now; prunes units that left the ledger; rewrites only when something changed
  local unit gate ids
  local -A merged=() live_ids=()
  [[ -n "${A:-}" && -n "${UNITS:-}" ]] || return 0 # a caller without a state dir (a pack stub test) keeps no file
  ids="$(jqf -r '.units[].id' "$UNITS" 2>/dev/null)" || return 0
  while IFS= read -r unit; do [[ -n "$unit" ]] && live_ids["$unit"]=true; done <<<"$ids"
  if [[ -r "$A/.dispatch-why" ]]; then
    while IFS=$'\t' read -r unit gate; do [[ -n "$unit" && -n "$gate" ]] && merged[$unit]="$gate"; done < "$A/.dispatch-why"
  fi
  for unit in "${!DISPATCH_WHY_TOUCHED[@]}"; do
    if [[ "${DISPATCH_WHY_TOUCHED[$unit]}" == - ]]; then unset 'merged[$unit]'; else merged[$unit]="${DISPATCH_WHY_TOUCHED[$unit]}"; fi
  done
  for unit in "${!merged[@]}"; do
    [[ -n "${live_ids[$unit]+x}" ]] || { unset 'merged[$unit]'; DISPATCH_WHY_DIRTY=true; }
  done
  for unit in "${!DISPATCH_WHY_LAST[@]}"; do
    [[ -n "${live_ids[$unit]+x}" ]] || { unset 'DISPATCH_WHY_LAST[$unit]'; DISPATCH_WHY_DIRTY=true; }
  done
  [[ "$DISPATCH_WHY_DIRTY" == true ]] || return 0
  for unit in "${!merged[@]}"; do printf '%s\t%s\n' "$unit" "${merged[$unit]}"; done > "$A/.dispatch-why.tmp" \
    && mv -f -- "$A/.dispatch-why.tmp" "$A/.dispatch-why" || :
  DISPATCH_WHY_TOUCHED=(); DISPATCH_WHY_DIRTY=false
}
source "${BASH_SOURCE[0]%/*}/dispatch-host-capacity.sh"

dispatch_order_row_stream() {
  jqf -rsj '
    map([
      (.id | tostring),
      (.stage | tostring),
      (if .issue == null or .issue == false then "" else (.issue | tostring) end),
      (if .branch == null or .branch == false then "" else (.branch | tostring) end),
      (if .pr == null or .pr == false then "" else (.pr | tostring) end),
      (if .dep_wait_delivery == null or .dep_wait_delivery == false then "" else (.dep_wait_delivery | tostring) end),
      ((.hold_handoff_waiting // false) | tostring),
      ((.supervisor_owned // false) | tostring),
      (if .advisor_pid == null or .advisor_pid == false or .advisor_pid == "" then "" else (.advisor_pid | tostring) end),
      ((.self_fix_pending // false) | tostring),
      (if .title == null or .title == false then "" else (.title | tostring) end),
      (if .lane == null or .lane == false then "" else (.lane | tostring) end),
      (try ((.spend_runs // []) as $runs
        | if all($runs[]; if (.fresh_tokens | type) == "number" then .fresh_tokens >= 0 and .fresh_tokens == (.fresh_tokens | floor) else false end)
          then (([$runs[].fresh_tokens] | add // 0) | tostring) else "unknown" end) catch "unknown"),
      tojson
    ]) | .[] | .[] | . + "\u0000"
  ' <<<"$1"
}
dispatch_pending_pass() {
  if [[ -n "${PAUSE_FILE:-}" && -e "$PAUSE_FILE" ]]; then
    say "dispatch pass paused by $PAUSE_FILE: no candidate read"
    return 0
  fi
  if declare -F scheduler_scope_lib >/dev/null 2>&1; then
    scheduler_scope_lib gh-key-cache || return 1
  elif ! declare -F gh_key_cache_repo >/dev/null 2>&1; then
    source "${SCHEDULER_SCOPE_LIB_DIR:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../lib.d" && pwd -P)}/gh-key-cache.sh" || return 1
  fi
  TICK_DISPATCH_SKIPS=(); TICK_PRIORITY_HOLD_EXPIRED=()
  TICK_PRIORITY_ADMISSION_CACHE=()
  TICK_CONTAINER_RUNTIME=""
  local TICK_DAGGER_PATH_MAP=''
  local local_refill="${1:-false}" local_refill_prs_primed=false marked_dep blocked_dep u id why_unit stage self_fix self_check_output self_check_route_rc rounds total since allowed branch title pr_num rep wt prompt failure sha pr_head target prev_sha prev_pr_head prev_report task lane hint deliver verify_rule issue key subject stack_branch stack_sha route route_head resume_branch resume_sha decision budget hold_cli handoff_status handoff_original budget_started budget_elapsed escalate_started step_started step_elapsed plan_started plan_elapsed dispatch_rc environment_class final_fix final_fix_head ordered='' DISPATCH_ISSUE_STATES='{}' DISPATCH_PR_CENSUS='' DISPATCH_TEAMMATE_CLAIMS='unknown' DISPATCH_TEAMMATE_PR_CENSUS="${DISPATCH_TEAMMATE_PR_CENSUS:-}"
  local TICK_DISPATCH_PENDING_ACTIVE=true TICK_LIVE_CENSUS_READY=false TICK_LIVE_CENSUS_SECS=0 LIVE_WORKER_CACHE_UNTIL=0 LIVE_WORKER_CACHE_TOTAL=0 TICK_FOOTPRINT_WAIT_CACHE_VALID=false TICK_FOOTPRINT_WAIT_CACHE_SECS=0 TICK_FOOTPRINT_PREFLIGHT_SECS=0 TICK_FOOTPRINT_MUTEX_ENABLED='' TICK_STARTED_WIP_COUNT="" TICK_REVIEW_WAITS="" TICK_FOOTPRINT_ROOM_USEC=0 TICK_FOOTPRINT_ROOM_CALLS=0 TICK_FOOTPRINT_ROOM_WAITS=0 TICK_DISPATCH_HOST_CAPACITY_BLOCKED=false TICK_DISPATCH_HOST_CAPACITY_WHY="" dispatch_host_capacity_skipped=0 pending_started=$SECONDS revalidate_secs loop_started TICK_FOOTPRINT_TEAMMATE_PR_ROWS='' TICK_FOOTPRINT_TEAMMATE_PR_ROWS_FILE='' TICK_FOOTPRINT_TEAMMATE_PR_ROWS_LOADED=false
  # A refill tick carries its start; a standalone dispatch pass starts on entry.
  local dispatch_refill_started="${TICK_REFILL_STARTED:-$SECONDS}" refill_elapsed dispatch_batch_limit="${2:-0}" dispatch_candidate_limit="${2:-0}" dispatch_selection_limit="${2:-0}" dispatch_candidate_count dispatch_next_cursor
  if [[ "${DISPATCH_STATION_ACTIVE:-false}" == true && "$dispatch_candidate_limit" =~ ^[1-9][0-9]*$ ]]; then dispatch_selection_limit=$((dispatch_candidate_limit + 1)); fi
  local -A dispatch_step_secs=() dispatch_step_counts=() LIVE_WORKER_CACHE_TYPES=() TICK_FOOTPRINT_WAIT_CACHE=() TICK_FOOTPRINT_WAIT_EPOCH=() TICK_FOOTPRINT_WAIT_STAGE=() TICK_DISPATCH_URGENT=() TICK_DISPATCH_FRESH_TOKENS=(); local -a TICK_FOOTPRINT_WAIT_IDS=(); local dispatch_step_at=${EPOCHREALTIME/[.,]/} dispatch_step_last=start
  local -A dispatch_step_cpu=(); local dispatch_step_cpu_at=""; cpu_snapshot && dispatch_step_cpu_at=$CPU_SAMPLE_MS || :
  # Probe at a fresh waiter's age; rows with a priority waiter keep the existing per-unit decision path.
  if [[ -r "${LUNA_PROC_MEMINFO:-/proc/meminfo}" ]] \
    && ! LUNA_CPU_TARGET="${AUTOPI_DISPATCH_CPU_TARGET:-101}" priority_admission_has_room normal 0; then
    TICK_DISPATCH_HOST_CAPACITY_BLOCKED=true
    TICK_DISPATCH_HOST_CAPACITY_WHY="${BOX_ROOM_WHY:-unknown}"
  fi
  # A full tick's first pass: past the walk deadline room_for refuses every start, so the tail still gets its parks and holds.
  local TICK_DISPATCH_PAST_DEADLINE=false
  # A refill: cap the units that reach footprint work (footprint_room); cheap skips do not count.
  local TICK_FOOTPRINT_CAP="" TICK_FOOTPRINT_CAP_SEEN=0 TICK_FOOTPRINT_CAP_ERRORS=0 TICK_FOOTPRINT_CAP_LAST="" TICK_FOOTPRINT_CAP_HIT=false
  dstep revalidate footprint_waiters_revalidate || { say 'dispatch held: footprint wait owners could not be revalidated'; return 1; }
  migrate_direct_main_units_to_pr || { say 'dispatch held unit=all reason=legacy-lane-migration-failed'; return 1; }
  revalidate_secs=$((SECONDS - pending_started))
  local TICK_FOOTPRINT_MAIN # rows are memoised against this main; leaving the pass drops the key, so a later phase never reuses them
  local TICK_FOOTPRINT_LOCAL_ACTIVE_ROWS='' TICK_FOOTPRINT_LOCAL_ACTIVE_ROWS_LOADED=false
  local TICK_FOOTPRINT_HOT_CONFLICT_PATHS='[]' TICK_FOOTPRINT_HOT_CONFLICT_PATHS_LOADED=false
  local -A TICK_FOOTPRINT_SCOPE_MEMO=()
  local -A TICK_SIZE_RECHECK_MEMO=() # size rechecks of one unit at one head share their read within this pass only
  local TICK_SIZE_RECHECK_PASS=true
  if [[ "$local_refill" != true ]]; then tick_prs_changed; fi
  [[ "$local_refill" == true ]] || ready_changes_requested_sweep
  dispatch_why_load
  dispatch_failure_unpark_sweep || say 'dispatch failure unpark sweep did not complete'
  TICK_DISPATCH_LOCAL_REFILL="$local_refill"
  if [[ "$local_refill" != true ]] && declare -F advisor_harvest >/dev/null; then
    step_started=$SECONDS
    advisor_harvest
    step_elapsed=$((SECONDS - step_started))
    (( step_elapsed < 2 )) || say "dispatch detail advisor_harvest secs=${step_elapsed}s"
    dmark advisor_harvest
  fi
  loop_started=$SECONDS
  local dispatch_host_capacity_fast_skipped=false
  local dispatch_host_capacity_pr_rows='[]' dispatch_host_capacity_station_active=false dispatch_host_capacity_station_cursor='' dispatch_host_capacity_cursor_file=''
  if [[ -n "$DISPATCH_PR_CENSUS" ]]; then dispatch_host_capacity_pr_rows="$DISPATCH_PR_CENSUS"
  elif [[ -n "${TICK_PRS:-}" ]]; then dispatch_host_capacity_pr_rows="$TICK_PRS"; fi
  if [[ "${DISPATCH_STATION_ACTIVE+x}" == x && "$DISPATCH_STATION_ACTIVE" == true ]]; then
    dispatch_host_capacity_station_active=true
    if [[ "${DISPATCH_STATION_CURSOR+x}" == x ]]; then dispatch_host_capacity_station_cursor="$DISPATCH_STATION_CURSOR"; fi
    if [[ "${DISPATCH_STATION_CURSOR_FILE+x}" == x ]]; then dispatch_host_capacity_cursor_file="$DISPATCH_STATION_CURSOR_FILE"; fi
  fi
  local dispatch_pass TICK_FOOTPRINT_DEFER=true TICK_FOOTPRINT_FIRST_PASS=true defer_ids dispatch_order_metadata_file dispatch_pr dep_wait_delivery handoff_waiting supervisor_owned advisor_pid dispatch_title dispatch_lane dispatch_fresh_tokens
  TICK_FOOTPRINT_DEFERRED=(); TICK_FOOTPRINT_DEFER_DETAIL=()
  if dispatch_host_capacity_fast_skip \
    "$TICK_DISPATCH_HOST_CAPACITY_BLOCKED" "${PAUSE_FILE:-}" "$TICK_FOOTPRINT_CAP_HIT" "$local_refill" \
    "$UNITS" "$CFG" "$DISPATCH_FIRST_ISSUES" "$DISPATCH_ISSUE_STATES" "$dispatch_host_capacity_pr_rows" \
    "$dispatch_candidate_limit" "$dispatch_selection_limit" "$dispatch_host_capacity_station_active" \
    "$dispatch_host_capacity_station_cursor" "$dispatch_host_capacity_cursor_file"; then
    dispatch_host_capacity_fast_skipped=true
    dispatch_host_capacity_skipped="$DISPATCH_HOST_CAPACITY_FAST_COUNT"
    ordered="$DISPATCH_HOST_CAPACITY_FAST_ORDERED"
    [[ -z "${DISPATCH_STATION_CANDIDATES+x}" ]] || DISPATCH_STATION_CANDIDATES="$DISPATCH_HOST_CAPACITY_FAST_COUNT"
  else
  if [[ "$local_refill" == true ]]; then
    TICK_FOOTPRINT_CAP="$(jqf -r '.issue_intake.refill_max_footprint_candidates // 4' <<<"$CFG")"
    [[ "$TICK_FOOTPRINT_CAP" =~ ^[1-9][0-9]*$ ]] || TICK_FOOTPRINT_CAP=4
  fi
  TICK_FOOTPRINT_MAIN="$(git -C "${ROOT:-.}" rev-parse -q --verify refs/remotes/origin/main 2>/dev/null)" || TICK_FOOTPRINT_MAIN=''
  TICK_FOOTPRINT_MUTEX_ENABLED="$(jqf -r 'if .footprint_mutex.enabled == false then "false" else "true" end' <<<"$CFG")" || TICK_FOOTPRINT_MUTEX_ENABLED=''
  dispatch_live_prime; if [[ "$local_refill" != true ]]; then
    dispatch_capacity_free && tick_prs_prime
  fi
  dmark census
  if dispatch_capacity_free; then
    if declare -F dispatch_pr_snapshot >/dev/null; then dispatch_pr_snapshot dispatch_pending || return 1; fi
    if declare -F dispatch_issue_snapshot >/dev/null; then dispatch_issue_snapshot dispatch_pending || return 1; fi
    [[ "$LIVE_WORKER_CACHE_UNTIL" != 0 ]] || dispatch_live_prime
  fi
  DISPATCH_PR_CENSUS="$(jqf -c 'map({number,author,labels})' <<<"${TICK_PRS:-[]}")"
  if declare -F dispatch_prepare_order >/dev/null; then
    dispatch_prepare_order || true
  else
    ordered="$(dispatch_order true "$dispatch_selection_limit" "${DISPATCH_STATION_CURSOR:-}")" || true
    if [[ "${ordered%%$'\n'*}" == WIP_COUNT=* ]]; then
      TICK_STARTED_WIP_COUNT="${ordered%%$'\n'*}"; TICK_STARTED_WIP_COUNT="${TICK_STARTED_WIP_COUNT#WIP_COUNT=}"
      if [[ "$ordered" == *$'\n'* ]]; then ordered="${ordered#*$'\n'}"; else ordered=''; fi
    fi
  fi
  dmark order
  loop_started=$SECONDS
  for dispatch_pass in 1 2; do
  dispatch_order_metadata_file="$A/.dispatch-order-metadata.$BASHPID"
  : > "$dispatch_order_metadata_file"
  if [[ -n "$ordered" ]]; then dispatch_order_row_stream "$ordered" > "$dispatch_order_metadata_file" || { rm -f -- "$dispatch_order_metadata_file"; return 1; }; fi
  while IFS= read -r -u 3 -d '' id \
    && IFS= read -r -u 3 -d '' stage \
    && IFS= read -r -u 3 -d '' issue \
    && IFS= read -r -u 3 -d '' branch \
    && IFS= read -r -u 3 -d '' dispatch_pr \
    && IFS= read -r -u 3 -d '' dep_wait_delivery \
    && IFS= read -r -u 3 -d '' handoff_waiting \
    && IFS= read -r -u 3 -d '' supervisor_owned \
    && IFS= read -r -u 3 -d '' advisor_pid \
    && IFS= read -r -u 3 -d '' self_fix \
    && IFS= read -r -u 3 -d '' dispatch_title \
    && IFS= read -r -u 3 -d '' dispatch_lane \
    && IFS= read -r -u 3 -d '' dispatch_fresh_tokens \
    && IFS= read -r -u 3 -d '' u; do
    [[ -n "$u" ]] || continue; if declare -F aged_pr_admission_yield_requested >/dev/null 2>&1 && aged_pr_admission_yield_requested; then break; fi
    title="$dispatch_title"; lane="$dispatch_lane"; pr_num="$dispatch_pr"
    TICK_DISPATCH_FRESH_TOKENS["$id"]="$dispatch_fresh_tokens"
    dmark "after_$dispatch_step_last" # the previous row's skip, park or escalate path after its last step
    dmark live_workers
    paused_midrun dispatch && break
    [[ "$TICK_FOOTPRINT_CAP_HIT" != true ]] || break # footprint_room said why
    why_unit="$id"; if [[ "$dispatch_pass" == 1 ]]; then if [[ -n "${TICK_DISPATCH_URGENT[$id]:-}" ]]; then TICK_FOOTPRINT_DEFER=false; else TICK_FOOTPRINT_DEFER=true; fi; fi; if declare -F aged_pr_any_reservation >/dev/null 2>&1 && aged_pr_any_reservation && aged_pr_reserved "$dispatch_pr" "$issue"; then dispatch_skip aged-pr-reserved; continue; fi
    # The kill counts from the refill's start, and one start can take a minute under load. 90 matches the merge pass stop.
    if [[ "${TICK_LOCAL_REFILL:-false}" == true ]]; then
      refill_elapsed=$((SECONDS - dispatch_refill_started))
      if (( refill_elapsed >= ${AUTOPI_REFILL_LIMIT_SECONDS:-300} - 90 )); then
        say "dispatch deadline after ${refill_elapsed}s: units from $id wait for the next refill"
        break
      fi
    fi
    # 812s for 9 units in one pass under load, and the 1800s kill took the tail of the tick with it (2026-11-07).
    if [[ "$local_refill" != true && "$TICK_DISPATCH_PAST_DEADLINE" != true ]] \
      && (( SECONDS - loop_started >= ${AUTOPI_TICK_DISPATCH_SECONDS:-420} )); then
      TICK_DISPATCH_PAST_DEADLINE=true
      say "dispatch deadline after ${SECONDS}s: units from $id get parks and holds only, starts wait for the next refill"
    fi
    # Every start ends at room_for's capacity check. The first pass of a full tick still walks all, for parks and holds.
    if [[ "$local_refill" == true ]] && dispatch_walk_full; then
      if [[ "$stage" == implement-pending ]] && park_if_body_blocked "$u"; then dispatch_skip body-blocked; dispatch_why_reason "$id" body-blocked; continue; fi
      say "dispatch walk stopped at capacity $(live_workers)/$MAX: units from $id wait for a free slot"; break
    fi
    [[ "$local_refill" != true || "$stage" == implement-pending || "$stage" == repair-pending \
      || "$stage" == review-pending || "$stage" == rereview-pending ]] || { dispatch_skip refill-stage; continue; }
    dmark row_head
    # Every path that frees a marked unit ends here, so the marker is enforced once, ahead of anything that can change the stage.
    if [[ "$stage" == *-pending && -n "$dep_wait_delivery" ]]; then
      if marked_dep="$(dep_marker_open "$u")"; then
        if [[ "$local_refill" != true ]]; then
          park_blocked "$id" "$marked_dep" dep-marker
          [[ "$stage" != repair-pending ]] || set_unit "$id" '.blocked_resume_stage="repair-pending"'
        fi
        dispatch_skip dep-marker; continue
      fi
      set_unit "$id" 'del(.dep_wait_delivery, .unpark_condition)' # satisfied: a later cache read must not park on it again
    fi
    dmark dep_marker
    dispatch_candidate_runnable "$u" "$id" handoff "$handoff_waiting" || { dispatch_why "$id" hold-handoff; continue; }
    # A run that ended blocked-on with no commit starts again only once its blocker clears: a hold handoff or requeue that frees it earlier
    # sends it back to blocked-external, where release_dependency_blocks frees it on delivery or routes a dead blocker (dead_blocker_resolve, dep_dead_sweep).
    if [[ "$stage" == implement-pending || "$stage" == repair-pending ]] && blocked_dep="$(unit_blocked_run_dep "$u")" \
      && [[ "$blocked_dep" =~ ^[0-9]+$ ]] && ! dep_cleared "$u" "$blocked_dep"; then
      if [[ "$local_refill" != true ]]; then
        set_unit "$id" "$(hist_blocked blocker-held "$blocked_dep" last-run "#$blocked_dep: its last run ended blocked on it and nothing cleared it") | .blocked_on=$blocked_dep | .note=$(js "waiting for predecessor #$blocked_dep") | .stage=\"blocked-external\""
        [[ "$stage" != repair-pending ]] || set_unit "$id" '.blocked_resume_stage="repair-pending"'
        say "unit $id back to blocked-external: its last run ended blocked on #$blocked_dep and nothing cleared it"
      fi
      dispatch_skip blocked-run; continue
    fi
    # supervisor-owned 热修单元只计数：评审/修复/复审都由热修 supervisor 会话自己派，这里不派任何 worker。
    dispatch_candidate_runnable "$u" "$id" supervisor "$supervisor_owned" || { dispatch_skip supervisor-owned; continue; }
    dispatch_candidate_runnable "$u" "$id" advisor "$advisor_pid" || { dispatch_skip advisor-running; continue; }
    dmark row_gates
    # 慢拍：容量空出（如拍内有 worker 退出）时逐单元补一次 census；满载时不取。
    # refill 不在这里取 census：PR 车道候选先过 room_for（容量、足迹、优先级），
    # 第一个真正通过 room_for 的候选才在 stage handler 里取一次（#5200 的容量门控，上游化）。
    if [[ "$local_refill" != true ]]; then
      dispatch_capacity_free && tick_prs_prime
    fi
    dmark row_census
    # 止损预算（#4363）：第 4 轮（implement 加 repair）或超 4h 墙钟不再派发——
    # 原票经 hold.sh（on-hold 的唯一写入口，带 24h 过期的 durable hold 记录）自动搁置并评论附原因，
    # 单元转 supervisor（#4369 terra 裁决）；裁决后重新给满额度。
    if [[ ( "$stage" == review-pending || "$stage" == rereview-pending ) \
      && "$(jqf -r '.self_check_status // empty' <<<"$u")" == red \
      && "$(jqf -r '.self_check_return_stage // empty' <<<"$u")" =~ ^(review-pending|rereview-pending)$ ]]; then
      [[ "$pr_num" =~ ^[1-9][0-9]*$ ]] || { dispatch_skip review-target; continue; }
      dcapture target review_target unit_review_target "$id" "$pr_num" "$lane" "$branch" || { dispatch_skip review-target; continue; }
      read -r pr_head sha <<<"$target"
      [[ "$sha" =~ $SHA_RE ]] || { dispatch_skip review-target; continue; }
      dcapture wt clone ensure_clone "$id" || { say "self-check-before-review unit=$id: clone unavailable"; continue; }
      dstep checkout checkout_pr_head "$wt" "$pr_num" "$sha" "$pr_head" "$branch" \
        || { recover_local_ahead_head "$id" "$wt" "$pr_head" "$branch" || say "self-check-before-review unit=$id: PR head $sha unavailable"; continue; }
      self_check_route_rc=0
      self_check_before_review "$id" "$sha" "$wt" "$u" || self_check_route_rc=$?
      case "$self_check_route_rc" in
        1|2|3|4) continue ;;
        *) say "dispatch held unit=$id reason=self-check-before-review-route-failed"; continue ;;
      esac
    fi
    if [[ "$stage" == implement-pending || "$stage" == repair-pending || "$self_fix" == true ]]; then
      # Lifetime fresh tokens: parks at the soft line (one arbiter decision, one refill) and for good at the hard line; no ruling lifts the hard line.
      if [[ "$local_refill" == true ]]; then
        dstep token_gate token_spend_gate "$id" "$u" check-only "${TICK_DISPATCH_FRESH_TOKENS[$id]}" || { dispatch_skip token-gate-refill; continue; }
      else
        dstep token_gate token_spend_gate "$id" "$u" '' "${TICK_DISPATCH_FRESH_TOKENS[$id]}" || continue
      fi
      budget_started=$SECONDS
      budget="$(ticket_budget_reason "$u")"
      budget_elapsed=$((SECONDS - budget_started))
      (( budget_elapsed < 2 )) || say "dispatch detail stop_loss_check unit=$id secs=${budget_elapsed}s"
      dmark stop_loss_check
      if [[ -n "$budget" ]]; then
        escalate_started=$SECONDS
        [[ "$local_refill" != true ]] || { dispatch_skip stop-loss-refill; continue; }
        issue="$(jqf -r '.issue // empty' <<<"$u")"
        pr="$(jqf -r '.pr // empty' <<<"$u")"
        if environment_class="$(stop_loss_self_check_environment_class "$u")"; then
          if stop_loss_environment_hold "$id" "$stage" "$u" "$environment_class"; then dmark stop_loss_escalate
          else dispatch_skip self-check-environment-park; fi
          continue
        fi
        # Same failure as an earlier round: the arbiter's requeue delivered 0 of 4 (row 90), so decide here. A check that is red on main belongs to main:
        # wait for main green. Otherwise the cap-default route (recut once, else park "stop-loss same failure: <check>"), both with a requeue exit.
        # No decision made (already given, issue on hold, state unreadable) falls through to the supervisor as before.
        if same_check="$(stop_loss_same_failure "$u")"; then
          if main_red_sha="$(stop_loss_main_red_sha "$same_check")"; then
            stop_loss_same_failure_hold "$id" "$stage" "$same_check" "$main_red_sha" && { dmark stop_loss_escalate; continue; }
          elif supervisor_cap_default "$id" "$u" stop-loss "$budget" && [[ "$(unit_field "$id" '.stage // empty')" != "$stage" ]]; then
            stop_loss_same_failure_hold "$id" "$stage" "$same_check" || :
            dmark stop_loss_escalate
            continue
          fi
        fi
        # A fresh signal (not a repeat) is requeued here, at most twice per ruling and while those requeues deliver; otherwise on to the arbiter as before.
        if stop_loss_fresh_requeue "$id" "$u" "$budget"; then dmark stop_loss_escalate; continue; fi
        if [[ "$issue" =~ ^[0-9]+$ && -z "$pr" ]]; then
          supervisor_budget_recut "$id" "ticket stop-loss budget: $budget"
          (( SECONDS - escalate_started < 2 )) || say "dispatch detail stop_loss_escalate unit=$id secs=$((SECONDS - escalate_started))s"
          dmark stop_loss_escalate
          continue
        fi
        if [[ -n "$issue" ]]; then
          hold_cli="${ZF_ENGINE_DIR:-$ROOT/engine}/hold.sh"
          [[ -r "$hold_cli" ]] || hold_cli="$HERE/../hold.sh"
          bash "$hold_cli" --hold "$issue" --holder scheduler-stop-loss \
            --release 'supervisor rules on the stop-loss escalation; requeue or approve refills the budget' \
            --expires 24h --kind stop-loss >/dev/null 2>&1 || true
          gh issue comment "$issue" --body "止损预算（#4363）：这张票自最近一次裁决起已用 ${budget}，自动搁置（on-hold，24h 后未裁决自动恢复），停止下一轮自动派发。单元 $id 已转 supervisor 裁决；supervisor requeue/approve 后预算重新给满。" >/dev/null 2>&1 || true
        fi
        to_supervisor "$id" "stop-loss: $budget since the last supervisor ruling; the issue is held on-hold" \
          'Held at the per-ticket stop-loss budget; supervisor decides rescope, split, or requeue' \
          'the per-ticket round and wall-clock budget was reached' \
          "budget of $TICKET_ROUND_BUDGET rounds (implement+repair) or $((TICKET_WALL_BUDGET_SECONDS / 60)) minutes exceeded: $budget" \
          '["Dispatch another implement/repair round at the same scope"]'
        (( SECONDS - escalate_started < 2 )) || say "dispatch detail stop_loss_escalate unit=$id secs=$((SECONDS - escalate_started))s"
        dmark stop_loss_escalate
        continue
      fi
    fi
    if [[ "$self_fix" == true ]]; then
      if [[ "$local_refill" == true ]] && ! tick_step_dispatch_pending_skip_count_at_least "${AUTOPI_SELFFIX_REFILL_AFTER_SKIPS:-2}"; then
        dispatch_skip self-fix-refill; continue
      fi
      self_fix_dispatch "$u" || true; dmark self_fix
      continue
    fi
    final_fix=false; final_fix_head=""
    if [[ "$stage" == repair-pending ]]; then final_fix_due "$u" && final_fix=true
    elif [[ "$stage" == rereview-pending ]]; then final_fix_head="$(final_fix_delivered_head "$u")"; [[ -z "$final_fix_head" ]] || final_fix=true; fi
    if [[ "$final_fix" != true ]] && [[ "$stage" == repair-pending || "$stage" == rereview-pending ]]; then
      total="$(jqf -r '[(.history // [])[] | select(.stage=="review-request-changes")] | length' <<<"$u")"
      # 顾问裁决或仲裁评审之后重新数打回：从那次事件起算满 ADVISOR_ROUNDS 次才再问。
      # advisor-retry 是 wedge 重试的待重问状态：打回仍是最近一次实质事件，直接原位重试（每轮一次，见 advisor_harvest）。
      since="$(jqf -r '(.history // []) as $h | ([$h | to_entries[] | select(.value.stage | IN("advisor-ruling","arbiter-review")) | .key] | max // -1) as $i | [$h[($i + 1):][] | select(.stage=="review-request-changes")] | length' <<<"$u")"
      if [[ "$stage" == repair-pending ]] && (( since >= ADVISOR_ROUNDS )) && (( total > $(jqf -r '.advisor_round // 0' <<<"$u") )) \
        && [[ "$(jqf -r 'if .advisor == false then "off" else "on" end' <<<"$CFG")" == on ]] && [[ "$(jqf -r '.history[-1].stage // ""' <<<"$u")" =~ ^(review-request-changes|advisor-retry)$ ]]; then
        if [[ "$local_refill" != true ]]; then
          jqf -e 'any(.units[]; .advisor_pid != null)' "$UNITS" >/dev/null || advisor_dispatch_or_route "$u" "$total"
        fi
        dispatch_skip advisor-route; continue
      fi
      allowed="$(jqf -r --argjson d "$LOOP_TOTAL_ROUNDS" '.loop_total_allowed // $d' <<<"$u")"
      if (( total >= allowed )); then
        # 不收敛不是再修一轮能解决的：交 supervisor 拆票或重定范围；裁决后再给 4 轮额度。
        set_unit "$id" ".loop_total_allowed=$((total + 4))"
        to_supervisor "$id" "non-converging: $total request-changes rounds in total; re-scope or split the issue instead of another repair" \
          'Request supervisor rescope or split' 'the lifetime review-rejection allowance was reached' \
          "$total request-changes rounds; lifetime allowance $allowed" '["Dispatch another repair without rescoping"]'
        continue
      fi
    fi
    dmark advisor_rounds
    rounds="$(loop_rounds "$u")"
    if [[ "${rounds:-0}" =~ ^[0-9]+$ ]] && (( rounds >= LOOP_BREAKER_ROUNDS )) && [[ "$final_fix" != true ]]; then
      [[ "$local_refill" != true ]] || { dispatch_skip loop-breaker-refill; continue; }
      # 先给一次仲裁评审（全新视角、只认阻断级）；仲裁后仍不收敛才转人工。
      if (( $(jqf -r '[(.history // [])[] | select(.stage=="arbiter-review")] | length' <<<"$u") == 0 )); then
        decision="$(decision_entry 'Route to one arbiter review' 'review loop reached breaker threshold' "$rounds failed rounds; no prior arbiter review" '["Dispatch another ordinary repair"]' scheduler)"
        set_unit "$id" "$(hist arbiter-review "loop-breaker: $rounds failed rounds" "$decision") | .arbiter=true | .reviewed_sha=null | .reviewed_pr_head=null | .stage=\"review-pending\""
        say "loop-breaker unit=$id: $rounds rounds -> one arbiter review"
      else
        to_supervisor "$id" "loop-breaker: $rounds failed rounds after an arbiter review" \
          'Stop automated repair and escalate to supervisor' 'loop breaker reached again after one arbiter review' \
          "$rounds failed rounds after an arbiter review" '["Dispatch another repair or arbiter review"]'
      fi
      continue
    fi
    dmark loop_breaker
    if [[ "$stage" == implement-pending ]] && dispatch_close_merged_pending_unit "$id" "$issue"; then dispatch_skip merged-issue; continue; fi
    key="${pr_num:-$id}"; subject="$(subject_of "$pr_num" "$issue")"
    dmark row_fields
    case "$stage" in
      repair-pending)
        [[ -n "$pr_num" ]] || { to_supervisor "$id" "repair-pending without a PR"; continue; }
        if [[ -n "$(jqf -r '.hold_handoff_episode // empty' <<<"$u")" ]] && dstep body_block park_if_body_blocked "$u"; then
          [[ "$(unit_field "$id" .stage)" != blocked-external ]] || set_unit "$id" '.blocked_resume_stage="repair-pending"'
          dispatch_skip body-blocked; continue
        fi
        if draft_ci_proof_pending "$id" "$u"; then dispatch_skip draft-ci-proof; continue; fi
        dstep room_for room_for "$id" repair "$u" false || continue
        route=""; route_head=""; [[ "$(jqf -r '.merge_rebase_pending // false' <<<"$u")" == true ]] || read -r route route_head <<<"$(no_finding_repair_route "$u")" || true
        if [[ "$route" == ready-to-merge ]]; then
          set_unit "$id" "$(hist repair-rerouted "no red check and no open finding; approved head $route_head -> CI admission") | .approved_sha=$(js "$route_head") | .stage=\"ready-to-merge\""
          say "repair-pending unit=$id: no red check and no open finding -> ready-to-merge"; continue
        elif [[ "$route" == review-pending ]]; then
          set_unit "$id" "$(hist repair-rerouted "no red check and no open finding; the current head needs a review") | .reviewed_sha=null | .reviewed_pr_head=null | .stage=\"review-pending\""
          say "repair-pending unit=$id: no red check and no open finding -> review-pending"; continue
        fi
        # refill 首个通过 room_for 的 PR 车道候选才取一次 census；满载时上面的 room_for 已跳过，一次都不取。
        [[ "$local_refill" != true || "$local_refill_prs_primed" == true ]] || { tick_prs_prime; local_refill_prs_primed=true; }; dmark census_prime
        # repair_cap_admission may have just moved this unit onto the hard tier.
        u="$(jqf -c --arg id "$id" '[.units[] | select(.id==$id)][0]' "$UNITS")"; dmark unit_reload
        if [[ "$(jqf -r '.merge_rebase_pending // false' <<<"$u")" == true ]]; then dstep pick pick_configured_model implement "$u" || dstep pick pick implement "$u" || { dispatch_skip pick; continue; }; else dstep pick pick_repair_for_unit "$u" || { dispatch_skip pick; continue; }; fi
        branch="$(jqf -r '.branch // empty' <<<"$u")"
        # Reject local footprint conflicts before tick_pr_branch can fall back to a remote PR lookup.
        dstep footprint_room footprint_room "$id" "$u" true || continue
        if [[ -z "$branch" && -n "$pr_num" ]]; then
          branch="$(tick_pr_branch "$pr_num")"
          [[ -n "$branch" ]] && set_unit "$id" ".branch=$(js "$branch")"
        fi
        dmark branch_lookup
        [[ -n "$branch" ]] || { say "repair-pending unit=$id: PR branch unavailable"; continue; }; pr_head=""; if [[ "$pr_num" =~ ^[1-9][0-9]*$ ]]; then pr_head="$(tick_pr_head "$pr_num")"; [[ "$pr_head" =~ $SHA_RE ]] || { say "repair-pending unit=$id: PR head unavailable"; continue; }; fi; pr_branch_writer_gate_for_branch "$id" "$branch" "$pr_head" || continue
        wt=""
        if [[ "$pr_num" =~ ^[0-9]+$ ]]; then
          dcapture wt size_admission pre_dispatch_pr_admission "$id" "$branch" "$pr_num" "repair-pending before dispatch" || { dispatch_skip size-admission; continue; }
        fi
        prev_report="$(jqf -r '.review_report // empty' <<<"$u")"
        [[ -n "$prev_report" ]] || prev_report="$(cd "$SUP" && ls -t "review-${key}-"*.md 2>/dev/null | grep -v worker | head -1)"
        dmark report_lookup
        [[ -n "$prev_report" || -n "$(jqf -r '.repair_hint // empty' <<<"$u")" ]] || { to_supervisor "$id" "repair-pending without a review report"; continue; }
        handoff_original=""
        if [[ -n "$pr_num" ]] && { [[ -n "$(jqf -r '.handoff_worktree_sha // empty' <<<"$u")" && "$(jqf -r '.handoff_worktree_applied // false' <<<"$u")" != true ]] || [[ -n "$(jqf -r '.handoff_start_ref // empty' <<<"$u")" && "$(jqf -r '.handoff_start_applied // false' <<<"$u")" != true ]]; }; then
          handoff_original="$(tick_pr_head "$pr_num")" || { dispatch_skip pr-head; continue; }
          [[ "$handoff_original" =~ $SHA_RE ]] || { dispatch_skip pr-head; continue; }
        fi
        dmark handoff_head
        if [[ -n "$(jqf -r '.handoff_worktree_sha // empty' <<<"$u")" && "$(jqf -r '.handoff_worktree_applied // false' <<<"$u")" != true ]]; then
          handoff_status=0
          wt="$(handoff_worktree_clone "$id" "$branch" "$(jqf -r '.handoff_worktree // empty' <<<"$u")" "$(jqf -r '.handoff_worktree_sha' <<<"$u")" "$(jqf -r '.handoff_worktree_dirty // false' <<<"$u")" 1 "$(jqf -r '.handoff_start_ref // empty' <<<"$u")" "$(jqf -r '.handoff_start_sha // empty' <<<"$u")" "$(jqf -r 'if .stacked_on_released == true then empty else .stacked_on_branch // empty end' <<<"$u")" "$(jqf -r 'if .stacked_on_released == true then empty else .stacked_on_sha // empty end' <<<"$u")" "$(handoff_ruling_epoch "$u")")" || handoff_status=$?; dmark clone
          if (( handoff_status != 0 )); then
            if (( handoff_status == 73 )); then to_supervisor "$id" "handoff conflicts with the existing branch; inspect the preserved owner worktree and PR"; else say "repair-pending unit=$id: previous worktree unavailable"; fi
            continue
          fi
          dstep handoff_integration record_handoff_integration "$id" "$wt" "$handoff_original" || { dispatch_skip handoff-integration; continue; }
        elif [[ -n "$(jqf -r '.handoff_start_ref // empty' <<<"$u")" && "$(jqf -r '.handoff_start_applied // false' <<<"$u")" != true ]]; then
          handoff_status=0
          wt="$(handoff_worktree_clone "$id" "$branch" "" "$(jqf -r '.handoff_start_sha' <<<"$u")" false 1 "$(jqf -r '.handoff_start_ref' <<<"$u")" "$(jqf -r '.handoff_start_sha' <<<"$u")" "$(jqf -r 'if .stacked_on_released == true then empty else .stacked_on_branch // empty end' <<<"$u")" "$(jqf -r 'if .stacked_on_released == true then empty else .stacked_on_sha // empty end' <<<"$u")" "$(handoff_ruling_epoch "$u")")" || handoff_status=$?; dmark clone
          if (( handoff_status != 0 )); then
            if (( handoff_status == 73 )); then to_supervisor "$id" "rescued handoff conflicts with the existing branch; inspect the preserved rescue and PR"; else say "repair-pending unit=$id: rescued ref unavailable"; fi
            continue
          fi
          dstep handoff_integration record_handoff_integration "$id" "$wt" "$handoff_original" || { dispatch_skip handoff-integration; continue; }
        else
          if [[ -z "$wt" ]]; then
            dcapture wt clone ensure_clone "$id" "$branch" 1 "$(tick_pr_head "$pr_num")" || { say "repair-pending unit=$id: clone/branch $branch unavailable"; continue; }
          fi
        fi
        dstep handoff_integration resume_handoff_integration "$id" "$wt" || { dispatch_skip handoff-integration; continue; }
        rep="impl-${key}-fix-${TAG}.md"
        dcapture failure failure_prompt repair_failure_prompt "$u" "$prev_report" || { to_supervisor "$id" "repair-pending: cannot read the failure evidence ($prev_report)"; continue; }
        # Fail closed (#119): an unreadable review list skips this repair, so no write-start hides the feedback from the next tick.
        human_fb="$(human_feedback_block "$pr_num" "$(last_dispatch_at "$u")")" || { say "repair-pending unit=$id: human PR feedback unreadable, retry next tick"; dispatch_skip human-feedback; continue; }
        hint="$(repair_context_block "$u" "$human_fb")"
        verify_rule="2. 补/改回归测试${VERIFY_LEAD_RULE}${INTEGRATION_RULE}${OPT_PREMISE_RULE}${BLAST_RADIUS_RULE}"
        deliver="只运行静态检查，然后 $(if [[ "$(jqf -r '.merge_rebase_pending // false' <<<"$u")" == true ]]; then printf 'git push --force-with-lease origin HEAD:%s 发布重写后的 PR 分支。' "$branch"; else printf 'git push -u origin %s 发布 PR 分支（不推 main、不 force）。' "$branch"; fi)"
        prompt="你是 the product 流水线的实现 subagent，修复 ${subject} 的评审阻断发现。当前目录是隔离 clone：${wt}（分支 ${branch}，已同步 origin）。
$(matt_method_rule "$wt")
0. 先看 git stash list：若有「autopilot: kept before redispatch」，那是上一轮未推送的修复，先 git stash pop 恢复并在其基础上继续。
0b. 先合入最新 main：git merge --no-edit origin/main（不 rebase、不 force；有冲突按两边意图解决）。Push guard 检查分支 freshness；落后 main 过多时先同步再推。
1. 读评审报告 $SUP/${prev_report}，逐条处理其中的阻断发现（${title}）。不得为凑绿弱化断言。按缺陷类别修，不按单点修：每条发现先归纳成一类问题（例：单位码被显示名覆盖、幂等键缺字段），在本 PR 全部改动里搜出同类位置一并处理，每一类补一条回归测试；只修被点名的那一行，下一轮评审会在同类的另一处再打回。同一函数的兄弟出口也要枚举：评审点名某函数的一个 return、throw、提前 continue 或错误分支时，先列出该函数的全部出口，每个出口修同一缺陷类别并各补一条回归测试，本轮一次做完，不留到下一轮；报告里列出已检查的出口。${hint}
1b. 修复报告必须按 $REVIEW_CONTRACT_MD 中的 author-disposition schema，为上一轮每个 finding ID 记录处置和一行理由；复审会从单元历史读取这些处置。
${verify_rule}
3. ${deliver}
   若本地分支已有上一轮未推送的提交（git log origin/${branch}..HEAD 非空），在其基础上继续，不要重做。
4. 禁止：动主 checkout、合并 PR（gh pr merge）、改 GitHub 状态、部署。0b 的 git merge origin/main 不在此列。
5. REPORT:
$(implement_report_sections)
修复说明写到 $SUP/${rep}，包含改动、验证摘要和交付 SHA；同时就地更新单元实现报告的该节，供复审读取，交付完即结束。
$(decision_scope "$u")$(final_fix_prompt_rule "$u")"
        if [[ "$(jqf -r '.merge_rebase_pending // false' <<<"$u")" == true ]]; then prompt="你是 the product 流水线的 rebase worker。当前目录是隔离 clone：${wt}（分支 ${branch}）。只处理该 PR 与 origin/main 的冲突。$(matt_method_rule "$wt") 先看 git stash list；若有 autopilot: kept before redispatch，先 git stash pop 恢复。运行 git fetch origin main 和 git rebase origin/main，按两边意图解决冲突，不做无关改动或 merge commit；不能安全解决就记录原因并停止。不运行任何测试文件或套件；只运行静态检查，检查 git status 和 diff，然后 ${deliver}。PR CI runs the tests and provides the receipt. 不要改主 checkout、合并 PR、改 GitHub 状态或部署。将结果、验证命令与退出码、交付 SHA 写入 $SUP/${rep} 的 ## decision-log。"; failure="$prompt"; fi
        sha=""
        pr_head=""; if [[ "$pr_num" =~ ^[1-9][0-9]*$ ]]; then pr_head="$(tick_pr_head "$pr_num")"; [[ "$pr_head" =~ $SHA_RE ]] || { dispatch_skip branch-ownership; continue; }; fi; pr_branch_writer_gate_for_branch "$id" "$branch" "$pr_head" || { dispatch_skip branch-ownership; continue; }; dmark prompt
        dispatch_if_room "$id" "repair" "repair" "${rep%.md}.worker.log" "$rep" \
          "$PICK_MODEL" "$PICK_EFFORT" "$prompt$(sweep_rule "$u")$(supervisor_rule "$u")" "$sha" "$wt" "" "$failure" "$u" false "$PICK_PROVIDER" "$PICK_HARD" "$PICK_REASON" "$PICK_ROUTE_PROVIDER" && [[ -n "$pr_num" ]] && repair_demote "$id" "$pr_num" "$branch"
        dmark dispatch; true ;;
      rereview-pending)
        [[ -n "$pr_num" ]] || { to_supervisor "$id" "rereview-pending without a PR"; continue; }
        if [[ "$(jqf -r '.reopen_pr // false' <<<"$u")" == true ]]; then reopen_reverted_pr "$id" "$pr_num"; continue; fi
        dstep room_for room_for "$id" rereview "$u" || continue
        [[ "$local_refill" != true || "$local_refill_prs_primed" == true ]] || { tick_prs_prime; local_refill_prs_primed=true; }; dmark census_prime
        dcapture target review_target unit_review_target "$id" "$pr_num" "$lane" "$(jqf -r '.branch // empty' <<<"$u")" || { dispatch_skip review-target; continue; }
        read -r pr_head sha <<<"$target"
        [[ "$sha" =~ $SHA_RE ]] || { dispatch_skip review-target; continue; }
        # Delivery verification outranks reviewer selection (#178): an undelivered
        # handoff must escalate even while the cross-family reviewer wait holds.
        dstep handoff_delivery verify_handoff_delivery "$id" "$pr_num" "$(jqf -r '.branch // empty' <<<"$u")" "$sha" || { dispatch_skip handoff-delivery; continue; }
        ! dstep pr_conflict review_conflict_to_repair "$id" "$pr_num" "$pr_head" || { dispatch_skip pr-conflict; continue; }
        [[ "$final_fix" == true ]] || dstep reviewer_pick pick_review_for_unit "$u" || { dispatch_skip reviewer-wait; continue; }
        prev_sha="$(jqf -r '.reviewed_sha // empty' <<<"$u")"
        prev_pr_head="$(jqf -r '.reviewed_pr_head // empty' <<<"$u")"
        if [[ "$prev_sha" == "$sha" && "$prev_pr_head" == "$pr_head" ]]; then
          if [[ "$pr_num" =~ ^[0-9]+$ ]] && approved_ci_repair_unchanged "$u" "$sha" "$pr_head"; then
            # Repair returned the exact approved head after a CI red: reuse the existing unit-row retry budget,
            # and mark this head rerun so the merge lane does not spend an uncounted first retry.
            local k n=0 r failed_runs failed_runs_json rerun_failed=0
            local pending_teammate="$(ci_priority_unit_pending_teammate "$id")"; [[ -z "$pending_teammate" ]] || { say "CI-PRIORITY hold teammate_run=$pending_teammate factory_unit=$id"; continue; }
            k="$(unit_field "$id" '.ci_infra_reruns // 0')"; [[ "$k" =~ ^[0-9]+$ ]] || k=0
            if (( k < CI_INFRA_RERUNS )); then
              failed_runs_json="$(gh_run_list_cached --commit "$sha")" && failed_runs="$(jqf -r '.[] | select(.conclusion=="failure" or .conclusion=="cancelled") | .databaseId' <<<"$failed_runs_json")" \
                || { to_supervisor "$id" "could not list failed CI runs for unchanged approved head $sha"; continue; }
              [[ -n "$failed_runs" ]] || { to_supervisor "$id" "no failed CI run found for unchanged approved head $sha"; continue; }; ci_priority_runs_held "$id" "$failed_runs" && continue
              for r in $failed_runs; do
                if gh run rerun "$r" --failed >/dev/null 2>&1; then n=$((n+1)); gh_commit_check_runs_invalidate "$sha"; else rerun_failed=1; fi
              done
              (( n > 0 && rerun_failed == 0 )) || { to_supervisor "$id" "GitHub rejected a failed-run rerun for unchanged approved head $sha"; continue; }
              set_unit "$id" "$(hist ci-repair-rerun "unchanged approved head $sha; rerun $((k+1))/$CI_INFRA_RERUNS") | .ci_infra_reruns=$((k+1)) | .ci_rerun_sha=$(js "$sha") | .approved_sha=$(js "$sha") | .stage=\"ready-to-merge\""
              say "repair-no-push unit=$id: approved head $sha unchanged after CI failure -> reran $n failed run(s), retry $((k+1))/$CI_INFRA_RERUNS"
            else
              to_supervisor "$id" "approved head $sha remained unchanged after $k bounded CI reruns"
            fi
            continue
          fi
          # repair 交付了报告却没推出新 head（多为 GitHub 间歇断连，改动留在 clone/stash）：自动重试 repair 两次再转人工。
          if [[ "$(jqf -r '(.history // [])[-1].stage // ""' <<<"$u")" == repair-delivered ]] \
            && (( $(jqf -r --arg h "head $sha " '[(.history // [])[] | select(.stage=="repair-no-push" and ((.result // "") | startswith($h)))] | length' <<<"$u") < 2 )); then
            set_unit "$id" "$(hist repair-no-push "head $sha unchanged after repair") | .history[-1].head_class=\"unchanged\" | .stage=\"repair-pending\""
            say "repair-no-push unit=$id: head $sha unchanged after repair -> retry repair"
            continue
          fi
          # 修复者两次都没推新提交，多半认为评审发现不成立：先做一次仲裁评审，仍不收敛才转人工。
          # One arbiter review per head: an arbiter that judged an earlier head must not make a later no-push repair escalate.
          if (( $(jqf -r --arg h "head $sha " '[(.history // [])[] | select(.stage=="arbiter-review" and ((.result // "") | startswith($h)))] | length' <<<"$u") == 0 )); then
            decision="$(decision_entry 'Route to one arbiter review' 'repair returned without a new commit' "head $sha unchanged since last review" '["Dispatch another repair without independent review"]' scheduler)"
            set_unit "$id" "$(hist arbiter-review "head $sha unchanged since last review" "$decision") | .arbiter=true | .reviewed_sha=null | .reviewed_pr_head=null"
            say "head unchanged unit=$id -> one arbiter review"
          else
            to_supervisor "$id" "head $sha unchanged since last review after an arbiter review"
          fi
          continue
        fi
        dmark head_compare
        dcapture wt clone ensure_clone "$id" || { say "rereview-pending unit=$id: clone unavailable"; continue; }
        dstep checkout checkout_pr_head "$wt" "$pr_num" "$sha" "$pr_head" "$branch" || { recover_local_ahead_head "$id" "$wt" "$pr_head" "$branch" || say "rereview-pending unit=$id: PR head $sha unavailable"; continue; }
        if [[ "$final_fix" == true ]]; then
          final_fix_accept "$id" "$u" "$wt" "$sha" "$pr_head" && continue
          dstep reviewer_pick pick_review_for_unit "$u" || { dispatch_skip reviewer-wait; continue; }
        fi
        prev_report="$(jqf -r '.review_report // empty' <<<"$u")"
        # 增量复审的前提是上轮 head 是当前 head 的真祖先（prev..sha 即修复增量）。PR head 随每次修复推送而变，
        # 不能用"PR head 未变"当前提：7c38abda0 那样判定后，2026-10-20 起 PR 车道零增量复审，每轮都是重新抽样的全量评审，
        # 每轮挖出新发现、永不收敛（L63）。rebase/force-push（不再是祖先）或候选未变才回落到完整评审。
        if [[ ! "$prev_sha" =~ $SHA_RE || -z "$prev_report" || "$prev_sha" == "$sha" ]] \
          || ! git -C "$wt" merge-base --is-ancestor "$prev_sha" "$sha" 2>/dev/null; then
          # 没有可核销的上一轮基线：做一次完整评审，不允许空 diff 的"增量复审"放行。
          rep="review-${key}-${TAG}.md"
          prompt="$(review_prompt "$subject" "$title" "$sha" "$rep" "$lane" "$wt")$(review_inputs_rule "$u" "$wt" "$sha")$(sweep_rule "$u" "$sha")$(arbiter_rule "$u")$(hotpatch_rule "$u")$(supervisor_rule "$u")"
          prompt+="$(ci_red_evidence_rule "$u" "$sha" "$prev_sha")"
        dmark prompt
        dispatch_if_room "$id" "review" "review" "${rep%.md}.worker.log" "$rep" \
            "$PICK_MODEL" "$PICK_EFFORT" "$prompt" "$sha" "$wt" "$pr_head" "$prompt" "$u" || true; dmark dispatch
          continue
        fi
        rep="review-${key}-r-${TAG}.md"
        prompt="你是 the product 流水线的独立代码评审 subagent，进行增量复审。当前目录是隔离 clone，已检出 PR 当前 head，origin/main 为最新 main。
复审 ${subject}（${title}）当前 head ${sha}，上轮 head ${prev_sha}。按正式契约中的 Targeted re-review 流程，仅检查 ${prev_sha}..${sha} 的 PR 增量及其直接依赖闭包；报告写到 $SUP/${rep}。
读取上轮报告 $SUP/${prev_report} 和单元历史中的作者处置，再按处置逐条核验。$(review_contract_rule)
$(review_fix_prompt_rule "$lane")$(review_dispositions_context "$u")$(review_inputs_rule "$u" "$wt" "$sha")$(risk_class_safety_rule "$wt")$(sweep_rule "$u" "$sha")$(hotpatch_rule "$u")$(supervisor_rule "$u")"
        prompt+="$(ci_red_evidence_rule "$u" "$sha" "$prev_sha")"
        dmark prompt
        dispatch_if_room "$id" "rereview" "rereview" "${rep%.md}.worker.log" "$rep" \
          "$PICK_MODEL" "$PICK_EFFORT" "$prompt" "$sha" "$wt" "$pr_head" "$prompt" "$u" || true; dmark dispatch ;;
      review-pending)
        [[ -n "$pr_num" ]] || { dispatch_skip no-pr; continue; }
        dstep room_for room_for "$id" review "$u" || continue
        [[ "$local_refill" != true || "$local_refill_prs_primed" == true ]] || { tick_prs_prime; local_refill_prs_primed=true; }; dmark census_prime
        dcapture target review_target unit_review_target "$id" "$pr_num" "$lane" "$(jqf -r '.branch // empty' <<<"$u")" || { dispatch_skip review-target; continue; }
        read -r pr_head sha <<<"$target"
        [[ "$sha" =~ $SHA_RE ]] || { dispatch_skip review-target; continue; }
        dstep handoff_delivery verify_handoff_delivery "$id" "$pr_num" "$(jqf -r '.branch // empty' <<<"$u")" "$sha" || { dispatch_skip handoff-delivery; continue; }
        ! dstep pr_conflict review_conflict_to_repair "$id" "$pr_num" "$pr_head" || { dispatch_skip pr-conflict; continue; }
        dcapture wt clone ensure_clone "$id" || { say "review-pending unit=$id: clone unavailable"; continue; }
        dstep checkout checkout_pr_head "$wt" "$pr_num" "$sha" "$pr_head" "$branch" || { recover_local_ahead_head "$id" "$wt" "$pr_head" "$branch" || say "review-pending unit=$id: PR head $sha unavailable"; continue; }
        if [[ "$pr_num" =~ ^[1-9][0-9]*$ ]] && risk_tiered_review_try_skip "$id" "$u" "$wt" "$sha" "$pr_head"; then continue; fi
        dstep reviewer_pick pick_review_for_unit "$u" || { dispatch_skip reviewer-wait; continue; }
        rep="review-${key}-${TAG}.md"
        prompt="$(review_prompt "$subject" "$title" "$sha" "$rep" "$lane" "$wt")$(review_inputs_rule "$u" "$wt" "$sha")$(arbiter_rule "$u")$(hotpatch_rule "$u")$(supervisor_rule "$u")"
        prompt+="$(ci_red_evidence_rule "$u" "$sha" "$(jqf -r '.reviewed_sha // empty' <<<"$u")")"
        # 打回报告缺可解析发现块后的同 head 重问：history 尾事件就是重问标记（重交合规报告后即被新事件取代）。
        [[ "$(jqf -r '(.history // [])[-1].stage // empty' <<<"$u")" == review-findings-missing ]] && prompt+="$(findings_reask_rule "$u")"
        # 结论行不可解析后的同 head 格式重问：评审员读回自己的报告只补独立 VERDICT 行，不整场重评。
        [[ "$(jqf -r '(.history // [])[-1].stage // empty' <<<"$u")" == verdict-missing ]] && prompt+="$(verdict_reask_rule "$u")"
        dmark prompt
        dispatch_if_room "$id" "review" "review" "${rep%.md}.worker.log" "$rep" \
          "$PICK_MODEL" "$PICK_EFFORT" "$prompt" "$sha" "$wt" "$pr_head" "$prompt" "$u" || true; dmark dispatch ;;
      implement-pending)
        task="$(jqf -r '.task // empty' <<<"$u")"; branch="$(jqf -r '.branch // ""' <<<"$u")"
        dmark task_read
        [[ -z "$task" ]] && { say "implement-pending unit=$id has no .task; supervisor required"; dispatch_why_reason "$id" no-task; continue; }
        [[ -z "$branch" ]] && { say "implement-pending unit=$id has no .branch; supervisor required"; continue; }
        if [[ "$TICK_DISPATCH_HOST_CAPACITY_BLOCKED" == true && "$(unit_dispatch_priority "$u")" == normal ]] \
          && ! higher_priority_waiting normal; then
          dispatch_why "$id" host-capacity
          dispatch_host_capacity_skipped=$((dispatch_host_capacity_skipped + 1))
          continue
        fi
        wt=""
        park_if_body_blocked "$u" && { dispatch_skip body-blocked; dispatch_why_reason "$id" body-blocked; continue; }
        if [[ "$local_refill" == true ]]; then
          if [[ -n "$(jqf -r '.handoff_worktree_sha // empty' <<<"$u")" && "$(jqf -r '.handoff_worktree_applied // false' <<<"$u")" != true ]] \
            || [[ -n "$(jqf -r '.handoff_start_ref // empty' <<<"$u")" && "$(jqf -r '.handoff_start_applied // false' <<<"$u")" != true ]]; then
            dispatch_skip handoff-pending; dispatch_why_reason "$id" handoff-pending; continue
          fi
        fi
        dmark body_block
        dstep room_for room_for "$id" implement "$u" false || { dispatch_why_reason "$id" room-for; continue; }
        dstep pick pick implement "$u" || { dispatch_skip pick; dispatch_why_reason "$id" picker-unavailable; continue; }
        dstep footprint_room footprint_room "$id" "$u" true || {
          local footprint_reason=footprint-check-failed
          [[ "$TICK_FOOTPRINT_CAP_HIT" != true ]] || footprint_reason=footprint-cap
          [[ "${DISPATCH_WHY_LAST[$id]:-}" != footprint-wait ]] || footprint_reason=footprint-wait
          dispatch_why_reason "$id" "$footprint_reason"; continue
        }
        if [[ "$local_refill" != true && "$pr_num" =~ ^[0-9]+$ ]]; then
          dcapture wt size_admission pre_dispatch_pr_admission "$id" "$branch" "$pr_num" "implement-pending before dispatch" || { dispatch_skip size-admission; dispatch_why_reason "$id" size-admission; continue; }
        fi
        if declare -F dispatch_new_issue_claim_gate >/dev/null 2>&1; then dispatch_new_issue_claim_gate "$id" "$u" || continue; fi
        stack_branch="$(jqf -r 'if .stacked_on_released == true then empty else .stacked_on_branch // empty end' <<<"$u")"; stack_sha="$(jqf -r 'if .stacked_on_released == true then empty else .stacked_on_sha // empty end' <<<"$u")"
        resume_branch="$(jqf -r '.handoff_start_ref // empty' <<<"$u")"; resume_sha="$(jqf -r '.handoff_start_sha // empty' <<<"$u")"
        dmark stack_fields
        if [[ -n "$(jqf -r '.handoff_worktree_sha // empty' <<<"$u")" && "$(jqf -r '.handoff_worktree_applied // false' <<<"$u")" != true ]]; then
          handoff_status=0
          wt="$(handoff_worktree_clone "$id" "$branch" "$(jqf -r '.handoff_worktree // empty' <<<"$u")" "$(jqf -r '.handoff_worktree_sha' <<<"$u")" "$(jqf -r '.handoff_worktree_dirty // false' <<<"$u")" 0 "$(jqf -r '.handoff_start_ref // empty' <<<"$u")" "$(jqf -r '.handoff_start_sha // empty' <<<"$u")" "$stack_branch" "$stack_sha" "$(handoff_ruling_epoch "$u")")" || handoff_status=$?; dmark clone
          if (( handoff_status != 0 )); then
            if (( handoff_status == 73 )); then to_supervisor "$id" "handoff conflicts with the existing branch; inspect the preserved owner worktree and PR"; dispatch_why_reason "$id" handoff-conflict; else say "implement-pending unit=$id: previous worktree unavailable"; dispatch_why_reason "$id" previous-worktree-unavailable; fi
            continue
          fi
          dstep handoff_integration record_handoff_integration "$id" "$wt" "" || { dispatch_skip handoff-integration; dispatch_why_reason "$id" handoff-integration; continue; }
        elif [[ -n "$resume_branch" && "$resume_sha" =~ $SHA_RE && "$(jqf -r '.handoff_start_applied // false' <<<"$u")" != true ]]; then
          handoff_status=0
          wt="$(handoff_worktree_clone "$id" "$branch" "" "$resume_sha" false 0 "$resume_branch" "$resume_sha" "$stack_branch" "$stack_sha" "$(handoff_ruling_epoch "$u")")" || handoff_status=$?; dmark clone
          if (( handoff_status != 0 )); then
            if (( handoff_status == 73 )); then to_supervisor "$id" "rescued handoff conflicts with the stacked branch; inspect both histories"; dispatch_why_reason "$id" rescued-handoff-conflict; else say "implement-pending unit=$id: rescued checkout unavailable"; dispatch_why_reason "$id" rescued-checkout-unavailable; fi
            continue
          fi
          dstep handoff_integration record_handoff_integration "$id" "$wt" "" || { dispatch_skip handoff-integration; dispatch_why_reason "$id" handoff-integration; continue; }
        elif [[ -n "$stack_branch" && -n "$stack_sha" ]]; then
          if [[ -z "$wt" ]]; then
            if [[ "$local_refill" == true ]]; then
              wt="$(ensure_clone "$id" "$branch" 0 "" "$stack_branch" "$stack_sha" true)" || { say "implement-pending unit=$id: stacked clone unavailable"; dispatch_why_reason "$id" stacked-clone-unavailable; continue; }
            else
              wt="$(ensure_clone "$id" "$branch" 0 "" "$stack_branch" "$stack_sha")" || { say "implement-pending unit=$id: stacked clone unavailable"; dispatch_why_reason "$id" stacked-clone-unavailable; continue; }
            fi
          fi
        else
          if [[ -z "$wt" ]]; then
            if [[ "$local_refill" == true ]]; then
              wt="$(ensure_clone "$id" "$branch" 0 "" "" "" true)" || { say "implement-pending unit=$id: clone unavailable"; dispatch_why_reason "$id" clone-unavailable; continue; }
            else
              wt="$(ensure_clone "$id" "$branch")" || { say "implement-pending unit=$id: clone unavailable"; dispatch_why_reason "$id" clone-unavailable; continue; }
            fi
          fi
        fi
        dstep handoff_integration resume_handoff_integration "$id" "$wt" || { dispatch_skip handoff-integration; dispatch_why_reason "$id" handoff-integration; continue; }
        rep="impl-${id}-${TAG}.md"
        set_unit "$id" ".report=$(js "$rep")"; dmark unit_write
        deliver="ACCEPTANCE：
先确认问题在当前 main 上仍存在：已被修复或不再适用就不改代码，报告第一行写 OBSOLETE: <证据：写明当前 main 上的 file:line、commit 或 run 链接；没有数据不算 OBSOLETE>。否则修根因并补回归测试。${OPT_PREMISE_RULE}${BLAST_RADIUS_RULE}
尺寸准入：${branch} 相对 main 的改动合计（Markdown/文档、生成物、目标 .gitattributes 标记 linguist-generated 的路径、锁文件、测试快照不计入；标记文件的行数单独记录）不超过 ${SIZE_ADMISSION_LINES} 行。push 前可用 git check-attr linguist-generated -- <path> 查看目标路径属性；raw git diff --numstat 不等于准入计数。整张票放不进限额时不要硬塞：只实现第一个可独立交付的完整切片（含必要测试），报告第一行改写 SPLIT: <剩余范围一句话>，剩余工作由流水线另开续作票承接；不要为压行数砍掉切片必需的测试。
VERIFY：
${VERIFY_LEAD_RULE}${INTEGRATION_RULE}git push -u origin ${branch} 后由 PR CI 验证。
FORBIDDEN：
不 push main、不 force、不开 PR——流水线会开 PR 并派评审；禁止 merge PR/部署/改 GitHub 状态。
REPORT：
$(implement_report_sections)
产出说明写到 $SUP/${rep}（根因、改动、验证输出摘要、push SHA；SPLIT 时写清已交付切片的边界和剩余范围）。交付完即结束。"
        feature_issue="$(jqf -r '.issue // empty' <<<"$u")"
        feature_state='{}'
        if [[ -n "$feature_issue" && -n "${STATE_DIR:-}" ]]; then
          feature_state="$(cat "$ZF_ISSUE_STATE_DIR/$feature_issue.json" 2>/dev/null)"
          [[ -n "$feature_state" ]] || feature_state='{}'
        fi
        plan_started=$SECONDS
        feature_plan="$(verification_plan_for_state "$wt" "$feature_state")"
        plan_elapsed=$((SECONDS - plan_started))
        (( plan_elapsed < 2 )) || say "dispatch detail feature_plan unit=$id secs=${plan_elapsed}s"
        dmark feature_plan
        feature_brief="$(verification_plan_brief "$feature_plan")"
        prompt="GOAL：
$task

SCOPE：
issue 写明的前置 issue 尚未交付（仍 open、没有已合并的修复）时不要改代码，报告第一行写 BLOCKED-ON: #<前置 issue 号>，流水线会在前置交付后重派。路线图 epic/主题（roadmap-epic、roadmap-theme、roadmap 标签的伞形 issue）不是前置：不要对它写 BLOCKED-ON，直接实现本 issue 自己的切片。
当前目录是隔离 clone：${wt}（分支 ${branch}，基于最新 main 或该分支已有的进度）。若 git stash list 有「autopilot: kept before redispatch」，是上一轮未提交的进度，先 git stash pop 恢复。
$(matt_method_rule "$wt")
$(decision_scope "$u")
$(feature_verification_prompt "$lane" "$feature_brief")

优先用有界读取：用 rg -l 或 rg -m 20 缩小搜索结果，再用 sed -n '起,止p' 读取指定行区间；大文件不要整份 cat。

$deliver"
        sha=""
        pr_head=""; if [[ "$pr_num" =~ ^[1-9][0-9]*$ ]]; then pr_head="$(tick_pr_head "$pr_num")"; [[ "$pr_head" =~ $SHA_RE ]] || { dispatch_skip branch-ownership; continue; }; fi; pr_branch_writer_gate_for_branch "$id" "$branch" "$pr_head" || { dispatch_skip branch-ownership; continue; }; dmark prompt
        dispatch_rc=0
        dispatch_if_room "$id" "implement" "implement" "${rep%.md}.worker.log" "$rep" \
          "$PICK_MODEL" "$PICK_EFFORT" "$prompt" "$sha" "$wt" "" "$prompt" "$u" false "$PICK_PROVIDER" "$PICK_HARD" "$PICK_REASON" "$PICK_ROUTE_PROVIDER" || dispatch_rc=$?
        dmark dispatch
        if (( dispatch_rc == 0 )); then unset 'TICK_FOOTPRINT_CAP_TRIED[$id]' 'DISPATCH_CAP_TRIED[$id]'; else dispatch_why_reason "$id" dispatch-claim-not-started; fi ;;
    esac
  done 3< "$dispatch_order_metadata_file"
  rm -f -- "$dispatch_order_metadata_file"
  (( dispatch_pass == 1 && ${#TICK_FOOTPRINT_DEFERRED[@]} > 0 )) || break
  defer_ids="$(printf '%s\n' "${!TICK_FOOTPRINT_DEFERRED[@]}" | jqf -R . | jqf -sc .)" || break
  ordered="$(jqf -c --argjson ids "$defer_ids" 'select(.id as $i | $ids | index($i))' <<<"$ordered")" || true
  TICK_FOOTPRINT_DEFER=false; TICK_FOOTPRINT_FIRST_PASS=false; TICK_FOOTPRINT_CAP_HIT=false; dmark pass2_order
  done
  fi
  (( dispatch_host_capacity_skipped == 0 )) \
    || say "dispatch skip-all reason=host-capacity units=$dispatch_host_capacity_skipped why=$TICK_DISPATCH_HOST_CAPACITY_WHY"
  dmark "after_$dispatch_step_last"
  # Per-unit checks under the 2s detail threshold add up: name the waiters' share of this phase.
  { (( SECONDS - pending_started < 10 )) && [[ -z "$TICK_REVIEW_WAITS" ]]; } || say "dispatch detail pending_summary secs=$((SECONDS - pending_started)) revalidate_secs=$revalidate_secs loop_secs=$((SECONDS - loop_started)) units=$(grep -c . <<<"$ordered") footprint_room_ms=$((TICK_FOOTPRINT_ROOM_USEC / 1000)) footprint_room_calls=$TICK_FOOTPRINT_ROOM_CALLS footprint_waits=$TICK_FOOTPRINT_ROOM_WAITS $(review_wait_summary)"
  footprint_convoy_alert || say 'footprint-convoy alert check failed'
  dmark convoy_alert
  [[ "$local_refill" != true || "$dispatch_host_capacity_fast_skipped" == true ]] || dispatch_cap_tried_save
  dispatch_why_save
  dispatch_steps_say
}
dispatch_pending() {
  if [[ -n "${PAUSE_FILE:-}" && -e "$PAUSE_FILE" ]]; then
    say "dispatch pass paused by $PAUSE_FILE: no candidate read"
    return 0
  fi
  if [[ -z "${AGED_PR_ADMISSION_FD:-}" ]] && declare -F aged_pr_admission_run >/dev/null 2>&1; then aged_pr_admission_run dispatch_pending "$@"; return $?; fi
  local TICK_STEP_LOCK_RESULT="" rc=0
  if declare -F tick_step_lock_run >/dev/null 2>&1; then
    tick_step_lock_run dispatch_pending dispatch_pending_pass_without_step_lock "$@" || rc=$?
    # The pass never ran, so no row skip counts it: it goes to the skip summary the refill line prints (dispatch-lock:N).
    [[ "$TICK_STEP_LOCK_RESULT" != skipped ]] || TICK_DISPATCH_SKIPS[dispatch-lock]=$(( ${TICK_DISPATCH_SKIPS[dispatch-lock]:-0} + 1 ))
  else
    dispatch_pending_pass_without_scheduler_lock "$@" || rc=$?
  fi
  LIVE_WORKER_CACHE_UNTIL=0; return "$rc"
}
dispatch_pending_pass_without_scheduler_lock() {
  if dispatch_pending_scheduler_lock_owned; then
    slow_call_yield dispatch_pending dispatch_pending_pass "$@"
  else
    dispatch_pending_pass "$@"
  fi
}
dispatch_pending_scheduler_lock_owned() {
  [[ "${SCHED_LOCK_HELD:-false}" == true && -n "${SCHED_LOCK:-}" && -d "$SCHED_LOCK" ]] || return 1
  [[ "$(cat "$SCHED_LOCK/pid" 2>/dev/null || true)" == "$BASHPID" ]]
}
dispatch_pending_pass_without_step_lock() {
  local TICK_STEP_LOCK_FD="${TICK_STEP_LOCK_FD:-}"
  tick_step_dispatch_pending_release_step_lock || return 1
  dispatch_pending_pass_without_scheduler_lock "$@"
}
