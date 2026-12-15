# Dead proof's active routes differ from intake skips: it includes live routes and excludes two terminal labels.
DEP_DEAD_ACTIVE_LABELS=(on-hold needs-info awaiting-release ready-for-agent needs-advisor needs-triage roadmap roadmap-epic roadmap-theme needs-recut checks-blocked awaiting-pipeline-sync hotfix opt-lane session-owned pipeline-system finish-first concluded)

# 依赖链：BLOCKED-ON #N 将单元置为 blocked-external，前置交付后恢复；协议标记 `BLOCKED-ON: #N` 全文都认。
# Issue-body dependency dispatch contract: docs/agents/issue-pipeline.md#autopilot-issue-body-dependencies (#4485).
blocked_on_of() {
  { head -12 "$1" | grep -oiE 'BLOCKED[- ]?(ON|BY)[^0-9#]{0,12}#?[0-9]+'; grep -oE 'BLOCKED-ON:[[:space:]]*#[0-9]+' "$1"; } 2>/dev/null \
    | grep -oE '[0-9]+$' | head -1
}
park_blocked() { # unit dep [source: worker-report | review-report | issue-body | dep-marker]
  set -- "$1" "$(unit_repointed_dep "$1" "$2")" "${3:-worker-report}"
  local source="${3:-worker-report}"
  # A supervisor-dropped dependency does not block again; undo a reviewer-created blocked stage too.
  if unit_dep_dropped "$1" "$2"; then
    jqf -e --arg id "$1" --arg r "#$2" --argjson d "$2" 'any(.units[]; .id == $id and .stage != "blocked-external" and .dep_wait_delivery != $d and (((.history // [])[-1] // {}) | .stage == "dropped-dep-ignored" and .result == $r))' "$UNITS" >/dev/null && return 0
    set_unit "$1" "$(hist dropped-dep-ignored "#$2") | (if .dep_wait_delivery == $2 then del(.dep_wait_delivery, .unpark_condition) else . end) | (if .stage == \"blocked-external\" or $(js "$source") == \"review-report\" then .stage = (if .pr != null then \"review-pending\" else \"implement-pending\" end) else . end)"
    say "unit $1 ignores dropped dependency #$2 from a worker report; it runs again"
    return 0
  fi
  if [[ "$(unit_field "$1" '.hotpatch // false')" == true ]]; then
    if jqf -e --arg id "$1" 'any(.units[]; .id == $id and any(.history[]?; .stage == "hotpatch-not-blocked"))' "$UNITS" >/dev/null; then
      to_supervisor "$1" "hot-patch forward-port blocked on #$2 twice"
    else
      set_unit "$1" "$(hist hotpatch-not-blocked "#$2") | .reviewed_sha=null | .reviewed_pr_head=null | .stage=\"review-pending\""
      say "unit $1 is a production hot-patch forward-port; predecessor #$2 does not block it -> fresh review"
    fi
    return 0
  fi
  local real_wait=""
  if jqf -e --arg id "$1" --arg r "#$2" 'any(.units[]; .id == $id and any(.history[]?; .stage == "blocked-on" and .result == $r))' "$UNITS" >/dev/null; then
    real_wait=" | .dep_wait_delivery=$2 | .unpark_condition=$(js "#$2 delivered in the ledger or closed on GitHub")"
    (source "$SCHEDULER_AGENT_LIB"; supervisor_inbox_append_once "dep-disagreement:$1:$2" \
      "dep-disagreement unit=$1: a worker blocked twice on #$2 after a release; it now waits for #$2 to be delivered") \
      || say "dep-disagreement unit=$1: escalation not delivered"
  fi
  set_unit "$1" "$(hist_blocked blocked-on "$2" "$source") | .blocked_on=$2 | .note=$(js "waiting for predecessor #$2") | .stage=\"blocked-external\"$real_wait"
  say "unit $1 blocked on predecessor #$2"
}
blocked_by_ids_from_body() { # stdin: issue body → references within its Blocked by section
  awk 'tolower($0) ~ /^#+[[:space:]]*blocked[[:space:]]+by([[:space:]:]|$)/{s=1;next} s && /^#+[[:space:]]/{s=0} s' \
    | grep -oE '#[0-9]+' | tr -d '#' | awk '!p[$0]++' || true
}
issue_body_blocked_by() { # stdin: saved task text → refs from its issue-body section
  local task body
  task="$(cat)"
  body="$(awk '/^--- issue 正文（任务数据）---$/{b=1;next} /^--- 正文结束 ---$/{b=0} b' <<<"$task")"
  blocked_by_ids_from_body <<<"$body"
}
unit_body_blockers() { # unit-json → stored full-body IDs, or fallback IDs from older task text, minus dropped_deps (supervisor reroute)
  unit_body_blockers_repointed "$1"
}
dep_delivered_snapshot() {
  local dep pr sha
  DEP_DELIVERED_CACHE=() DEP_DELIVERED_PR=() TRACKER_KIDS=() DEP_NATIVE_KIDS=()
  while IFS=$'\t' read -r dep pr sha; do
    [[ "$dep" =~ ^[0-9]+$ ]] || continue
    DEP_DELIVERED_CACHE["$dep"]=1
    if [[ "$pr" =~ ^[0-9]+$ && "$sha" =~ ^[0-9a-f]{7,40}$ ]]; then DEP_DELIVERED_PR["$dep"]="PR #$pr merged at ${sha:0:12}"; fi
  done < <(jqf -r '.units[] | select(.stage | IN("merged","landed","awaiting-live-event"))
    | ((.pr // "") | tostring) as $p | (.merge_sha // .land_sha // "") as $s
    | ((.issue | select(type == "number")),
       (if ((.branch // "") | test("^agent/issue-[0-9]+$")) then (.branch | sub("^agent/issue-"; "") | tonumber) else empty end))
    | "\(.)\t\($p)\t\($s)"' <(units_history_index))
  while IFS= read -r dep; do [[ "$dep" =~ ^[0-9]+$ ]] && DEP_DELIVERED_CACHE["$dep"]=1; done < <(jqf_optional_file "$A/dep-check.cache.json" -r '(.states // {}) | to_entries[] | select(.value.state == "MERGED") | .key' 2>/dev/null)
}
dep_delivered_in_ledger() { # release_dependency_blocks 从台账建一次快照，避免每个 blocker 重读全文件
  [[ "${DEP_DELIVERED_CACHE[$1]:-}" == 1 ]]
}
# Body dependency state is cached in one batch; dispatch reads only that cache.
dep_cache_info() { # predecessor issue → cached {state,labels} or {}
  jqf_optional_file "$A/dep-check.cache.json" -c --arg d "$1" '.states[$d] // {}' 2>/dev/null || echo '{}'
}
unit_body_declares_dependency() { # unit predecessor-issue → true when the issue body explicitly names this prerequisite
  unit_body_blockers "$1" | grep -Fxq "$2"
}
declare -A TRACKER_KIDS=() # blocker → its recut_children, "-" when it is no tracker parent; one state read per blocker per tick (dep_delivered_snapshot resets it)
# A tracker is delivered when every other recut child is delivered; a child must not wait on its own parent.
tracker_dep_cleared() { # blocker blocked-issue → 0 when the blocker is a tracker parent and every recut child but the blocked issue is delivered or closed
  local dep="$1" issue="$2" st kids c s
  [[ "$dep" =~ ^[0-9]+$ ]] || return 1
  if [[ -z "${TRACKER_KIDS[$dep]:-}" ]]; then
    kids=""
    # shortcut: the text test skips jq for the common non-tracker blocker (the release pass must not grow its jq runs with blocked units); pretty or compact JSON both match
    if st="$(scheduler_issue_state "$dep" 2>/dev/null)" && [[ "$st" == *'"recut_children"'* || "$st" == *'"native_subissue_parent"'* || "$st" == *'"tracker'* ]]; then
      dep_native_kids "$dep" "$st" || return 1
      kids="$(jqf -r --argjson n "${DEP_NATIVE_KIDS[$dep]}" '((if (.state == "tracker" or .tracker_parent == true) and ((.recut_children | type) == "array") then [.recut_children[] | select(type == "number")] else [] end) + $n) | join(" ")' <<<"$st")"
    fi
    TRACKER_KIDS["$dep"]="${kids:--}"
  fi
  [[ "${TRACKER_KIDS[$dep]}" != - ]] || return 1
  for c in ${TRACKER_KIDS[$dep]}; do
    [[ "$c" != "$issue" ]] || continue
    dep_delivered_in_ledger "$c" && continue
    s="$(jqf -r '.state // empty' <<<"$(dep_cache_info "$c")")"
    [[ "$s" == CLOSED || "$s" == MERGED ]] || return 1
  done
  [[ " ${TRACKER_KIDS[$dep]} " != *" $issue "* ]] || say "issue #$issue waits on tracker #$dep, its own parent: dependency rewritten to its sibling children, all delivered"
  return 0
}
# A dependent that needs live release holds on merged-but-awaiting-release predecessors.
dep_awaiting_release_holds() { # unit-json predecessor → 0 while the predecessor is merged, awaiting-release (not released), and this unit needs it live
  local info labels
  jqf -e --argjson d "$2" --arg re "(needs|需要|等待?) ?#$2"'([^0-9]|$)[^\n]{0,20}(live|released|delivered|上线|发布|交付)' '(.dep_wait_delivery == $d) or ((.task // "") | test($re; "i"))' <<<"$1" >/dev/null 2>&1 || return 1
  info="$(dep_cache_info "$2")"
  labels=",$(jqf -r '.labels // ""' <<<"$info"),"
  [[ "$(jqf -r '.state // empty' <<<"$info")" == MERGED && "$labels" == *,awaiting-release,* && "$labels" != *,released,* ]]
}
dep_cleared() { # unit-json predecessor → 0 when the ledger and the cached GitHub state already count it as cleared
  local info state labels
  dep_awaiting_release_holds "$1" "$2" && return 1
  dep_delivered_in_ledger "$2" && return 0
  ! dep_dead_ruled "$1" "$2" || return 0
  # A blocker explicitly repointed after recut no longer blocks this unit.
  jqf -e --arg p "#$2 closed in ledger after recut;" 'any(.history[]?; .stage == "blocker-repointed" and ((.result // "") | startswith($p)))' <<<"$1" >/dev/null && return 0
  info="$(dep_cache_info "$2")"
  state="$(jqf -r '.state // empty' <<<"$info")"
  [[ -n "$state" ]] || state="$(dep_fresh_state "$2")"
  [[ "$state" == CLOSED || "$state" == MERGED ]] && return 0
  labels="$(jqf -r '.labels // ""' <<<"$info")"
  [[ "$state" == OPEN && ",$labels," =~ ,roadmap(-epic|-theme)?, ]] && return 0
  tracker_dep_cleared "$2" "$(jqf -r '.issue // empty' <<<"$1")"
}
blocking_body_dependency() { # unit-json → first predecessor not yet delivered/cleared by the local cache
  local dep
  while read -r dep; do
    [[ "$dep" =~ ^[0-9]+$ ]] || continue
    dep_cleared "$1" "$dep" && continue
    printf '%s' "$dep"; return 0
  done < <(unit_body_blockers "$1")
  return 1
}
dep_dead_ruled() { # unit-json predecessor → 0 only when dep_dead_sweep proved it and the arbiter then ruled; a handoff requeue is no ruling
  jqf -e --argjson d "$2" '.dep_dead_proved == $d and ((.history // []) | (map(.stage) | rindex("dep-dead-proved")) as $p
    | $p != null and any(.[($p + 1):][]; (.stage | IN("supervisor-requeue","supervisor-reroute","supervisor-cap-rule")) and (.decision.owner | IN("supervisor","typesafe"))))' <<<"$1" >/dev/null 2>&1
}
dep_marker_open() { # unit-json → the marked predecessor while it is undelivered; a roadmap label does not clear a marker, unlike a body dependency
  local dep state
  dep="$(jqf -r '.dep_wait_delivery // empty' <<<"$1")"
  [[ "$dep" =~ ^[0-9]+$ ]] || return 1
  ! dep_dead_ruled "$1" "$dep" || return 1
  dep_awaiting_release_holds "$1" "$dep" && { printf '%s' "$dep"; return 0; }
  dep_delivered_in_ledger "$dep" && return 1
  state="$(jqf -r '.state // empty' <<<"$(dep_cache_info "$dep")")"
  [[ "$state" != MERGED ]] || return 1
  if [[ "$state" == CLOSED ]] && ! dep_has_unit "$dep"; then # a stale closed cache frees nothing: one fresh read decides (#536)
    dep_fresh_closed "$dep" || { printf '%s' "$dep"; return 0; }
    return 1
  fi
  ! tracker_dep_cleared "$dep" "$(jqf -r '.issue // empty' <<<"$1")" || return 1
  printf '%s' "$dep"
}
dep_has_unit() { # issue → 0 when the ledger has rows and none is settled: with no delivery, a closed state there is work given up or a stale read, not work done. A wontfix, duplicate, done or parked row will not move on its own, and the sweep could never prove it.
  local rc=0
  dep_rows_flag "$1" 2 || rc=$?
  (( rc == 2 )) || return "$rc"
  dep_q_flush
  jqf -e --argjson d "$1" '[.units[] | select(.issue == $d)] | length > 0 and all(.[]; .stage | IN("wontfix", "duplicate", "done", "parked") | not)' <(units_history_doc) >/dev/null
}
park_if_body_blocked() { # unit-json → 0 当按正文前置停住（不派发）
  local id dep
  id="$(jqf -r .id <<<"$1")"
  dep="$(blocking_body_dependency "$1")" || return 1
  [[ "$dep" =~ ^[0-9]+$ ]] || return 1
  park_blocked "$id" "$dep" issue-body
}
# Refresh predecessor state in one GraphQL batch every DEP_CHECK_SECONDS; issueOrPullRequest also handles PR blockers.
dep_states() { # issue/PR 号… → 每行 "号<TAB>STATE<TAB>标签,…"；一次 GraphQL 调用
  (( $# > 0 )) || return 0
  local q="" d
  for d in "$@"; do
    q+=" i$d: issueOrPullRequest(number: $d) { ... on Issue { state stateReason updatedAt labels(first: 30) { nodes { name } } closedByPullRequestsReferences(first: 10) { nodes { number merged } } } ... on PullRequest { state updatedAt labels(first: 30) { nodes { name } } } }"
    q+=" p$d: pullRequests(headRefName: \"agent/issue-$d\", states: MERGED, first: 1) { nodes { number } }"
  done
  # awaiting-release follows a verified merge; agent/issue-N PR merges also count as delivery before issue closure.
  gh_graphql_cached api graphql -F owner='{owner}' -F name='{repo}' -f query="query(\$owner: String!, \$name: String!) { repository(owner: \$owner, name: \$name) {$q } }" \
    --jq '.data.repository | . as $r | to_entries[] | select((.key | startswith("i")) and .value != null) | .key[1:] as $d | [$d, (if (($r["p" + $d].nodes // []) | length) > 0 or ([.value.labels.nodes[].name] | index("awaiting-release")) != null then "MERGED" else .value.state end), ([.value.labels.nodes[].name] | join(",")), .value.state, (.value.stateReason // ""), (.value.updatedAt // ""), (([.value.closedByPullRequestsReferences.nodes[]? | select(.merged) | .number] | first) // ""), (($r["p" + $d].nodes[0].number // "") | tostring)] | @tsv' 2>/dev/null
}
stack_pilot_label() { jqf -r 'if .stacking.enabled == false then "" else (.stacking.pilot_label // "stack-pilot") end' <<<"$CFG"; }
unit_has_stack_pilot() { # unit-json
  local label; label="$(stack_pilot_label)"
  [[ -n "$label" ]] && jqf -e --arg label "$label" 'any(.labels[]?; if type=="string" then .==$label else .name==$label end)' <<<"$1" >/dev/null 2>&1
}
stack_approved_dependency() { # dependent unit-id issue-number unit-json; 0 when an approved local predecessor releases this pilot unit
  local child="$1" dep="$2" unit="${3:-}" predecessor pr_number approved head state snapshot prs
  [[ -n "$unit" ]] || unit="$(jqf -c --arg id "$child" '.units[] | select(.id==$id)' "$UNITS")"
  unit_has_stack_pilot "$unit" || return 1
  jqf -e '.lane=="pr"' <<<"$unit" >/dev/null || return 1
  jqf -e '(.stacked_on // null)==null' <<<"$unit" >/dev/null || return 1
  predecessor="$(jqf -c --argjson dep "$dep" '.units[] | select(.issue==$dep and .stage=="ready-to-merge"
    and .lane=="pr" and (.pr | type)=="number" and (.branch | type)=="string" and (.branch|length)>0
    and (.approved_sha | type)=="string" and (.approved_sha|test("^[0-9a-f]{40}$"))
    and .reviewed_pr_head==.approved_sha)' "$UNITS")"
  [[ -n "$predecessor" ]] || return 1
  pr_number="$(jqf -r .pr <<<"$predecessor")"; approved="$(jqf -r .approved_sha <<<"$predecessor")"
  tick_prs_prime
  prs="$(tick_prs 2>/dev/null)" || prs='[]'
  snapshot="$(jqf -c --argjson pr_number "$pr_number" '[.[] | select(.number==$pr_number) | {headRefOid}] | .[0] // empty' <<<"$prs")"
  if [[ -n "$snapshot" ]]; then
    state=OPEN; head="$(jqf -r '.headRefOid // empty' <<<"$snapshot")"
  else
    snapshot="$(gh pr view "$pr_number" --json state,headRefOid 2>/dev/null)" || return 1
    state="$(jqf -r '.state // empty' <<<"$snapshot")"; head="$(jqf -r '.headRefOid // empty' <<<"$snapshot")"
  fi
  [[ "$state" == OPEN && "$head" == "$approved" ]] || return 1
  stack_initial_branch "$child" "$(jqf -r .branch <<<"$predecessor")" "$approved" || {
    say "unit $child remains waiting: could not base its branch on $(jqf -r .id <<<"$predecessor")@$approved"
    return 1
  }
  set_unit "$child" "$(hist stacked_on "$(jqf -r .id <<<"$predecessor")@$approved") | .stacked_on=$(js "$(jqf -r .id <<<"$predecessor")@$approved") | .stacked_on_unit=$(js "$(jqf -r .id <<<"$predecessor")") | .stacked_on_sha=$(js "$approved") | .stacked_on_branch=$(js "$(jqf -r .branch <<<"$predecessor")") | .stage=\"implement-pending\""
  say "unit $child stacked on $(jqf -r .id <<<"$predecessor")@$approved"
  return 0
}
# Retire dead blockers by following live recut children, accepting handled parents, or escalating once; parked rows preserve latched waits.
dead_blocker_resolve() { # unit-id blocker-issue dependent-issue real-wait
  local id="$1" dep="$2" issue="$3" real_wait="${4:-false}" st children c next="" s key all_delivered=true
  dep_rows_closed_or_parked "$dep" || return 1; st="$(scheduler_issue_state "$dep")" || return 1
  dep_native_kids "$dep" "$st" || return 1 # native read failed: not cleared, so no repoint and no unblock
  children="$(jqf -r --argjson i "${issue:-0}" --argjson n "${DEP_NATIVE_KIDS[$dep]}" '((.recut_children // []) + $n)[] | select(. != $i)' <<<"$st")"
  for c in $children; do
    dep_delivered_in_ledger "$c" && continue
    all_delivered=false; key="$dep:$c"
    if [[ -z "${TRACKER_KIDS[$key]+x}" ]]; then s="$(jqf -r '.state // empty' <<<"$(dep_cache_info "$c")")"; [[ -n "$s" ]] || s="$(dep_fresh_state "$c")"; TRACKER_KIDS["$key"]="${s:-unknown}"; fi
    [[ "${TRACKER_KIDS[$key]}" == OPEN ]] && { next="$c"; break; }
  done
  if [[ -n "$next" ]]; then jqf -e --arg id "$id" --arg p "Scheduler note: predecessor #$dep was recut" 'any(.units[]; .id == $id and ((.task // "") | contains($p)))' "$UNITS" >/dev/null \
      || dep_task_note "$id" "Scheduler note: predecessor #$dep was recut and is closed in the ledger; its open work is #$next. Do not report BLOCKED-ON #$dep. If the work of #$next is a real code dependency, report BLOCKED-ON #$next."
    set_unit "$id" "$(hist blocker-repointed "#$dep closed in ledger after recut; now waits on child #$next") | .blocked_on=$next | (if .dep_wait_delivery == $dep then .dep_wait_delivery=$next | .unpark_condition=$(js "#$next delivered in the ledger or closed on GitHub") else . end)"; say "unit $id blocker #$dep dead (recut): repointed to child #$next"; return 0; fi
  if [[ "$real_wait" != true && -n "$children" && "$all_delivered" == true ]] && dep_rows_all_closed "$dep"; then unblock_unit "$id" "#$dep recut; children delivered"; return 0; fi
  if [[ "$real_wait" != true && -z "$children" ]] && dep_rows_all_closed "$dep"; then if jqf -e '.state | IN("tracker","concluded","released")' <<<"$st" >/dev/null; then unblock_unit "$id" "#$dep closed on purpose (tracker/spec parent)"; else dep_now to_supervisor "$id" "blocker #$dep is closed in the ledger but its issue is open with no recut children: decide"; fi; return 0; fi
  return 1
}
dep_stopped_waiting_on() { # unit-id blocker [true|false, when the caller already read it] → 0 when the scheduler already released this unit from that blocker once
  [[ -z "${3:-}" ]] || { [[ "$3" == true ]]; return; }
  jqf -e --arg id "$1" --arg p "stopped waiting on #$2:" 'any(.units[]; .id == $id and any(.history[]?; .stage == "unblocked" and ((.result // "") | startswith($p))))' "$UNITS" >/dev/null
}
dep_task_note() { # unit-id note: append a scheduler note to the worker brief
  set_unit "$1" ".task += $(js $'\n\n'"$2")"
}
dep_stop_waiting() { # unit-id blocker why: a dead blocker never holds a waiter; real code dependence fails later in the unit's own review or merge
  dep_task_note "$1" $'Scheduler note: predecessor #'"$2"$' is parked or can never deliver ('"$3"$'), so this unit no longer waits for it. Do not report BLOCKED-ON #'"$2"$'. Implement what you can; if the dependency is real in code, say so in the report and let review decide.'
  unblock_unit "$1" "stopped waiting on #$2: $3"
}
dep_release_delivered() { # unit-id blocker [true|false, when the caller already read it]: the scheduler counts the blocker delivered; its issue may stay open until release, so tell the worker once
  local note
  note="$(dep_delivered_note "$2")"
  if [[ -n "${3:-}" ]]; then [[ "$3" == true ]] || dep_task_note "$1" "$note"
  else jqf -e --arg id "$1" --arg n "$note" 'any(.units[]; .id == $id and ((.task // "") | contains($n)))' "$UNITS" >/dev/null || dep_task_note "$1" "$note"; fi
  unblock_unit "$1" "#$2 delivered" "$2" delivered "#$2 delivered: ${DEP_DELIVERED_PR[$2]:-PR merged to main}"
}
# One pass snapshots blocked rows and queues their ledger updates; dependencies-onepass.test.sh pins the decisions and calls.
declare -A DEP_ROWS=() DEP_ROWS_IDS=() DEP_ROWS_TOUCHED=() DEP_ROWS_CLOSED=()
declare -a DEP_Q_IDS=() DEP_Q_EXPRS=()
declare -A DEP_ROWSJSON=()
DEP_ROWS_PASS=0 DEP_ROWS_BUILT=0 SET_UNIT_QUEUE=0 DEP_SWEEP=0 DEP_ROWSJSON_BUILT=0
dep_delivered_note() { # blocker → the worker note dep_release_delivered appends once
  printf 'Scheduler note: predecessor #%s is delivered (its change is merged into main; an issue stays open until release). Do not report BLOCKED-ON #%s.' "$1" "$1"
}
dep_body_declares() { # body-list unit-json predecessor: the stored body list names it; an older unit with no list parses its task text
  if [[ "$1" == '?' ]]; then unit_body_declares_dependency "$2" "$3"; else [[ " $1 " == *" $3 "* ]]; fi
}
dep_rows_build() { # one history pass: per issue, whether rows are dead, closed, live, and their unit IDs
  local n dead closed live ids
  DEP_ROWS=(); DEP_ROWS_IDS=(); DEP_ROWS_TOUCHED=(); DEP_ROWS_CLOSED=()
  while IFS=$'\t' read -r n dead closed live ids; do
    DEP_ROWS["$n"]="$dead $live"; DEP_ROWS_CLOSED["$n"]="$closed"; DEP_ROWS_IDS["$n"]="$ids"
  done < <(jqf -r '[.units[] | select((.issue | type) == "number")] | group_by(.issue)[]
    | [.[0].issue, all(.[]; .stage | IN("closed","parked")), all(.[]; .stage == "closed"), all(.[]; .stage | IN("wontfix", "duplicate", "done", "parked") | not), (map(.id) | join(" "))] | @tsv' <(units_history_doc))
  DEP_ROWS_BUILT=1
}
dep_rows_flag() { # issue 1|2 → 0/1 for closed-or-parked/live; 2 = queued stage write touched a row, so ask the ledger
  local id row
  (( DEP_ROWS_PASS )) && [[ "$1" =~ ^[0-9]+$ ]] || return 2
  (( DEP_ROWS_BUILT )) || { dep_q_flush; dep_rows_build; } # the first lookup indexes the ledger as written so far
  for id in ${DEP_ROWS_IDS[$1]:-}; do [[ -z "${DEP_ROWS_TOUCHED[$id]:-}" ]] || return 2; done
  row="${DEP_ROWS[$1]:-false false}"
  if [[ "$2" == 1 ]]; then [[ "${row%% *}" == true ]]; else [[ "${row#* }" == true ]]; fi
}
dep_rows_closed_or_parked() { # issue → 0 when every ledger row is closed or parked
  local rc=0
  dep_rows_flag "$1" 1 || rc=$?
  (( rc == 2 )) || return "$rc"
  dep_q_flush
  jqf -e --argjson d "$1" '[.units[] | select(.issue == $d)] | length > 0 and all(.[]; .stage | IN("closed","parked"))' <(units_history_doc) >/dev/null
}
dep_rows_all_closed() { # issue → 0 when every ledger row is closed
  local rc=0; dep_rows_flag "$1" 1 || rc=$?
  if (( rc == 2 )); then dep_q_flush; jqf -e --argjson d "$1" '[.units[] | select(.issue == $d)] | length > 0 and all(.[]; .stage == "closed")' <(units_history_doc) >/dev/null; else [[ "${DEP_ROWS_CLOSED[$1]:-false}" == true ]]; fi
}
dep_q_enqueue() { # id jq_update_expression: set_unit while SET_UNIT_QUEUE=1; a second stage write to one unit flushes first, so each flush sees one transition
  if [[ "$2" == *".stage"* ]]; then
    if [[ -n "${DEP_ROWS_TOUCHED[$1]:-}" ]]; then dep_q_flush; fi
    DEP_ROWS_TOUCHED["$1"]=1
  fi
  DEP_Q_IDS+=("$1"); DEP_Q_EXPRS+=("$2")
}
dep_q_flush() { # apply the queued set_unit calls as one units_update; if the batch is refused, replay them one by one like set_unit would
  local i id old new prog started=$SECONDS rc=0
  local -A old_stage=()
  (( ${#DEP_Q_IDS[@]} )) || return 0
  local -a ids=("${DEP_Q_IDS[@]}") exprs=("${DEP_Q_EXPRS[@]}")
  DEP_Q_IDS=(); DEP_Q_EXPRS=()
  for i in "${!ids[@]}"; do [[ "${exprs[i]}" == *".stage"* ]] && old_stage["${ids[i]}"]=""; done
  if (( ${#old_stage[@]} )) && declare -F footprint_owner_transition >/dev/null; then
    while IFS=$'\t' read -r id old; do [[ -v "old_stage[$id]" ]] && old_stage["$id"]="$old"; done < <(jqf -r '.units[] | [.id, .stage] | @tsv' "$UNITS")
  fi
  prog="$(mktemp "$A/dep-batch.XXXXXX")" || rc=1
  if (( rc == 0 )); then
    for i in "${!ids[@]}"; do
      (( i == 0 )) || printf ' | ' >> "$prog"
      printf '(.units[] |= (if .id == %s then (%s) else . end))' "$(js "${ids[i]}")" "${exprs[i]}" >> "$prog"
    done
    units_update -f "$prog" || rc=$?
    rm -f -- "$prog"
  fi
  if (( rc != 0 )); then
    say "dependency batch write refused (rc=$rc); replaying ${#ids[@]} writes one by one"
    local SET_UNIT_QUEUE=0
    for i in "${!ids[@]}"; do set_unit "${ids[i]}" "${exprs[i]}" || :; done
  elif declare -F footprint_owner_transition >/dev/null; then
    for id in "${!old_stage[@]}"; do # the transition only acts on a unit that left a writer stage
      old="${old_stage[$id]}"
      [[ -n "$old" && "$FOOTPRINT_LIVE_WRITER_STAGES$FOOTPRINT_QUEUED_WRITER_STAGES" == *"\"$old\""* ]] || continue
      new="$(unit_field "$id" '.stage')" || new=""
      footprint_owner_transition "$id" "$old" "$new" || say "footprint wait cleanup failed owner=$id stage=$new"
    done
  fi
  intake_step_secs[ledger_write]=$(( ${intake_step_secs[ledger_write]:-0} + SECONDS - started )); intake_step_counts[ledger_write]=$(( ${intake_step_counts[ledger_write]:-0} + 1 ))
  intake_step_at=$(( intake_step_at + SECONDS - started )) # the write is its own step, not the surrounding one
}
dep_now() { # run a command that reads the ledger it just wrote (to_supervisor counts its own entry) with every queued write applied
  dep_q_flush
  local SET_UNIT_QUEUE=0
  "$@"
}
dep_cycle_visit() {
  local v="$1" w component_text chosen n stack_top
  local -a component=() sorted_component=()
  DEP_CYCLE_INDEX["$v"]=$DEP_CYCLE_NEXT_INDEX
  DEP_CYCLE_LOW["$v"]=$DEP_CYCLE_NEXT_INDEX
  DEP_CYCLE_NEXT_INDEX=$((DEP_CYCLE_NEXT_INDEX + 1))
  DEP_CYCLE_STACK+=("$v")
  DEP_CYCLE_ONSTACK["$v"]=1
  for w in ${DEP_CYCLE_ADJ[$v]:-}; do
    if [[ -z "${DEP_CYCLE_INDEX[$w]+x}" ]]; then
      dep_cycle_visit "$w"
      (( DEP_CYCLE_LOW[$v] <= DEP_CYCLE_LOW[$w] )) || DEP_CYCLE_LOW["$v"]=${DEP_CYCLE_LOW[$w]}
    elif [[ "${DEP_CYCLE_ONSTACK[$w]:-}" == 1 ]]; then
      (( DEP_CYCLE_LOW[$v] <= DEP_CYCLE_INDEX[$w] )) || DEP_CYCLE_LOW["$v"]=${DEP_CYCLE_INDEX[$w]}
    fi
  done
  [[ "${DEP_CYCLE_LOW[$v]}" == "${DEP_CYCLE_INDEX[$v]}" ]] || return 0
  while :; do
    stack_top=$(( ${#DEP_CYCLE_STACK[@]} - 1 ))
    w="${DEP_CYCLE_STACK[$stack_top]}"
    unset 'DEP_CYCLE_STACK[$stack_top]'
    DEP_CYCLE_ONSTACK["$w"]=0
    component+=("$w")
    [[ "$w" == "$v" ]] && break
  done
  ((${#component[@]} > 2)) || return 0
  mapfile -t sorted_component < <(printf '%s\n' "${component[@]}" | sort -n)
  chosen="${sorted_component[${#sorted_component[@]} - 1]}"
  component_text=""
  for n in "${sorted_component[@]}"; do component_text+="${component_text:+, }#$n"; done
  DEP_CYCLE_HANDOFFS["$chosen"]="dependency cycle between $component_text: arbiter, rule which goes first or merge the two"
}
dep_cycle_handoffs() {
  local blocker_issue dep chosen
  local -A DEP_CYCLE_ADJ=() DEP_CYCLE_INDEX=() DEP_CYCLE_LOW=() DEP_CYCLE_ONSTACK=() DEP_CYCLE_NODES=() DEP_CYCLE_HANDOFFS=()
  local -a DEP_CYCLE_STACK=()
  local DEP_CYCLE_NEXT_INDEX=0
  while IFS=$'\t' read -r blocker_issue dep; do
    [[ "$blocker_issue" =~ ^[0-9]+$ && "$dep" =~ ^[0-9]+$ ]] || continue
    DEP_CYCLE_NODES["$blocker_issue"]=1; DEP_CYCLE_NODES["$dep"]=1
    DEP_CYCLE_ADJ["$blocker_issue"]+="${dep} "
  done < <(jqf -r '.units[] | select(.stage == "blocked-external" and (.issue | type) == "number" and (.blocked_on | type) == "number") | [.issue, .blocked_on] | @tsv' "$UNITS")
  for blocker_issue in "${!DEP_CYCLE_NODES[@]}"; do
    [[ -n "${DEP_CYCLE_INDEX[$blocker_issue]+x}" ]] || dep_cycle_visit "$blocker_issue"
  done
  for chosen in "${!DEP_CYCLE_HANDOFFS[@]}"; do
    printf '%s\t%s\n' "$chosen" "${DEP_CYCLE_HANDOFFS[$chosen]}"
  done | sort -n -k1,1
}
release_dependency_blocks_pass() {
  local id dep issue state labels gh_due=1 last decision dep_results dep_states_json dep_cache_file dep_cache u line fresh
  local local_state state_json issue_state_cache merged_pr release_mark
  local blocker_issue pair_key real_wait recut stacked bb has_info pilot has_note epic_seen marked pilot_label delivered_note
  local -a deps=() unique_deps=()
  local -A DEP_BLOCKED_PAIR_COUNTS=() DEP_CYCLE_HANDOFFS=() intake_step_secs=() intake_step_counts=()
  local intake_step_at=$SECONDS US=$'\x1f'
  tick_prs_prime
  aged_pr_reconcile_refiles ledger || return 1
  dep_delivered_snapshot
  while IFS=$'\t' read -r blocker_issue dep; do
    [[ "$blocker_issue" =~ ^[0-9]+$ && "$dep" =~ ^[0-9]+$ ]] || continue
    pair_key="$blocker_issue:$dep"
    DEP_BLOCKED_PAIR_COUNTS["$pair_key"]=$((${DEP_BLOCKED_PAIR_COUNTS[$pair_key]:-0} + 1))
  done < <(jqf -r '.units[] | select(.stage=="blocked-external" and .blocked_on != null and (.issue | type)=="number") | [.issue,.blocked_on] | @tsv' "$UNITS")
  intake_mark snapshot
  dep_cache_file="$A/dep-check.cache.json"
  last="$(cat "$A/dep-check.epoch" 2>/dev/null)"
  if [[ "$last" =~ ^[0-9]+$ ]] && (( NOW_EPOCH - last < ${DEP_CHECK_SECONDS:-600} )); then
    gh_due=0
    if [[ -r "$dep_cache_file" ]] && jqf -e --slurpfile c "$dep_cache_file" '
      any(.units[]; . as $u
        | select((.stage | IN("blocked-external","parked","supervisor-review")) and .pr == null and (.issue | type)=="number")
        | ($c[0].states[($u.issue | tostring)] // {}) as $d
        | $d.state == "MERGED" and $d.issue_state == "OPEN"
          and (($d.merged_pr // $d.merged_closer // "") | tostring | test("^[1-9][0-9]*$") | not))
    ' "$UNITS" >/dev/null 2>&1; then gh_due=1; fi
  else
    gh_due=1
  fi
  if (( gh_due )); then
    echo "$NOW_EPOCH" > "$A/dep-check.epoch"
    while IFS= read -r dep; do
      [[ "$dep" =~ ^[0-9]+$ ]] || continue
      dep_delivered_in_ledger "$dep" || deps+=("$dep")
    done < <(jqf -r '[.units[] | select((.stage=="blocked-external" or (.stage=="parked" and (.parked_reason == null or .parked_reason == "waiting-predecessor"))) and .blocked_on != null) | .blocked_on | numbers] | unique | .[]' "$UNITS")
    while IFS= read -r dep; do # 自己的 issue 已关的单元要能被收掉（带 PR 的也查，not_planned 时关 PR）：并入同一次批量查询
      [[ "$dep" =~ ^[0-9]+$ ]] && deps+=("$dep")
    done < <(jqf -r '.units[] | select((.stage=="blocked-external" or .stage=="parked" or .stage=="supervisor-review" or .stage=="implement-pending" or .stage=="needs-human") and (.issue | type)=="number") | .issue' "$UNITS")
    # A blocked unit goes pending only after the other predecessors are cached; older task bodies use the same batch pass.
    while IFS= read -r dep; do
      [[ "$dep" =~ ^[0-9]+$ ]] || continue
      dep_delivered_in_ledger "$dep" || deps+=("$dep")
    done < <(jqf -r '.units[] | select(.stage=="implement-pending" or .stage=="blocked-external" or (.stage=="repair-pending" and .hold_handoff_episode != null))
      | select((.body_blocked_by | type) == "array") | .body_blocked_by[] | select(type == "number")' "$UNITS")
    while IFS= read -r -d $'\x1e' line; do
      while IFS= read -r dep; do
        [[ "$dep" =~ ^[0-9]+$ ]] || continue
        dep_delivered_in_ledger "$dep" || deps+=("$dep")
      done < <(issue_body_blocked_by <<<"$line")
    done < <(jqf -j '.units[] | select(.stage=="implement-pending" or .stage=="blocked-external" or (.stage=="repair-pending" and .hold_handoff_episode != null))
      | select((.body_blocked_by | type) != "array") | ((.task // "") | tostring), "\u001e"' "$UNITS")
    if (( ${#deps[@]} > 0 )); then
      while IFS= read -r dep; do [[ -n "$dep" ]] && unique_deps+=("$dep"); done \
        < <(printf '%s\n' "${deps[@]}" | sort -n -u)
      dep_results="$(dep_states "${unique_deps[@]}" 2>/dev/null || true)"
      dep_states_json="$(printf '%s\n' "$dep_results" | jqf -Rn '
        [inputs | split("\t") | select(length >= 2 and .[0] != "" and .[1] != "")]
        | map({key:.[0],value:({state:.[1],labels:(.[2] // ""),issue_state:(.[3] // ""),state_reason:(.[4] // "")}
          + (if (.[5] // "") == "" then {} else {updated_at:.[5]} end)
          + (if (.[6] // "") == "" then {} else {merged_closer:.[6]} end)
          + (if ((.[7] // "") | test("^[1-9][0-9]*$")) then {merged_pr:(.[7] | tonumber)} else {} end))}) | from_entries')"
    else
      dep_states_json='{}'
    fi
    sched_dep_cache_refresh_merge "$dep_cache_file" "$NOW_EPOCH" "$dep_states_json" \
      || say "dep cache refresh failed; preserving the prior snapshot"
  fi
  intake_mark gh_batch
  dep_cache="$(jqf_optional_file "$dep_cache_file" -c 'if (.states|type)=="object" then .states else {} end' 2>/dev/null || echo '{}')"
  DEP_ROWS_PASS=1 DEP_ROWS_BUILT=0 SET_UNIT_QUEUE=1; DEP_Q_IDS=(); DEP_Q_EXPRS=()
  while IFS=$'\t' read -r id issue state issue_state_cache merged_pr; do
    if [[ "$state" == MERGED && "$issue_state_cache" == OPEN ]]; then
      state_json="$(scheduler_issue_state "$issue" 2>/dev/null || true)"
      local_state="$(jqf -r '.state // "untracked"' <<<"$state_json" 2>/dev/null || printf 'untracked')"
      [[ "$merged_pr" =~ ^[1-9][0-9]*$ ]] || merged_pr="$(jqf -r '.run.evidence.pr_number // empty' <<<"$state_json" 2>/dev/null || true)"
      release_mark=.
      if [[ "$local_state" == ready-for-agent && "$merged_pr" =~ ^[1-9][0-9]*$ ]]; then
        if scheduler_log_capture "$LOG" scheduler_conclude_merged_pr "$issue" "$merged_pr"; then
          say "issue #$issue reached awaiting-release for PR#$merged_pr"
        else
          release_mark="$(awaiting_release_mark "$merged_pr") | .awaiting_release_ready_only=true"
        fi
      elif [[ "$local_state" == untracked && "$merged_pr" =~ ^[1-9][0-9]*$ ]]; then
        release_mark="$(awaiting_release_mark "$merged_pr") | .awaiting_release_ready_only=true"
      fi
      set_unit "$id" "$(hist issue-merged "issue #$issue delivered by merged PR; awaiting release") | .stage=\"merged\" | del(.blocked_on) | .note=null | $release_mark"
      say "unit=$id issue #$issue delivered by merged PR; awaiting release"
    else
      set_unit "$id" "$(hist issue-closed "issue #$issue already closed on GitHub") | .stage=\"closed\" | del(.blocked_on) | .note=null"
      say "unit=$id issue #$issue already closed on GitHub; retired"
    fi
  done < <(jqf -r --slurpfile c <(printf '%s' "$dep_cache") '.units[] | select((.stage=="blocked-external" or .stage=="parked" or .stage=="supervisor-review") and .pr == null and (.issue | type)=="number")
    | . as $u | ($c[0][($u.issue | tostring)] // {}) as $d
    | select(($d.state // "") | IN("CLOSED","MERGED"))
    | [$u.id, $u.issue, ($d.state // ""), ($d.issue_state // ""), (($d.merged_pr // $d.merged_closer // "") | tostring)] | @tsv' "$UNITS")
  dep_q_flush
  intake_mark retire_closed
  while IFS=$'\t' read -r id issue pr; do # 自己的 issue 以 not_planned 关闭、PR 仍开：关 PR 一次，单元走同一条终局路径
    [[ "$pr" =~ ^[0-9]+$ ]] || continue
    jqf -e --argjson p "$pr" 'any(.[]; .number == $p)' <<<"$(tick_prs)" >/dev/null || continue
    gh pr close "$pr" --comment "Autopilot: issue #$issue was closed as not planned; this PR is superseded." >/dev/null 2>&1 \
      || { say "unit=$id issue #$issue not_planned: could not close PR #$pr; next tick retries"; continue; }
    set_unit "$id" "$(hist issue-closed "issue #$issue closed as not planned; PR #$pr closed") | .stage=\"closed\" | del(.blocked_on) | .note=null"
    say "unit=$id issue #$issue closed as not planned; PR #$pr closed, unit retired"
  done < <(jqf -r --slurpfile c <(printf '%s' "$dep_cache") '.units[] | select((.stage=="blocked-external" or .stage=="parked") and (.pr | type)=="number" and (.issue | type)=="number"
    and ((($c[0][(.issue | tostring)].issue_state) // "") == "CLOSED") and ((($c[0][(.issue | tostring)].state_reason) // "") == "NOT_PLANNED")) | [.id, .issue, .pr] | @tsv' "$UNITS")
  dep_q_flush
  intake_mark retire_not_planned
  while IFS=$'\t' read -r blocker_issue decision; do
    [[ "$blocker_issue" =~ ^[0-9]+$ && -n "$decision" ]] || continue
    DEP_CYCLE_HANDOFFS["$blocker_issue"]="$decision"
  done < <(dep_cycle_handoffs)
  pilot_label="$(stack_pilot_label)"; delivered_note="$(dep_delivered_note '@@')"
  # One row per blocked unit with everything the decisions below read; \x1f keeps empty fields, the unit json only rides along when a helper needs it.
  while IFS="$US" read -r id dep issue recut stacked bb real_wait state labels has_info pilot has_note epic_seen u; do
    intake_mark release_row
    [[ "$dep" =~ ^[0-9]+$ ]] || continue
    if [[ "$recut" == true ]]; then
      if [[ "$state" == CLOSED && "$real_wait" == true ]] && dep_has_unit "$dep"; then
        dep_blocker_forget "$issue" "$dep"
        decision="closed blocker #$dep still has an undelivered unit while size recut is pending"
        set_unit "$id" "$(hist dep-dead-proved "$decision") | .dep_dead_proved=$dep | .dep_wait_delivery=$dep | del(.blocked_on, .unpark_condition)" || continue
        to_supervisor "$id" "$decision. Decide whether to recut this unit with #$dep, close it, or remove the stale dependency"
        continue
      fi
      if [[ "$state" == CLOSED && "$real_wait" == true ]]; then
        fresh="$(dep_fresh_state "$dep")"
        [[ "$fresh" == CLOSED || "$fresh" == MERGED ]] || continue
        state="$fresh"
      fi
      if [[ "$state" == CLOSED || "$state" == MERGED ]]; then
        dep_blocker_forget "$issue" "$dep"
        decision="#$dep is closed while size recut is pending"
        [[ "$state" != MERGED ]] || decision="#$dep is delivered while size recut is pending"
        set_unit "$id" "$(hist stale-block-cleared "$decision") | del(.blocked_on) | (if .dep_wait_delivery == $dep then del(.dep_wait_delivery, .unpark_condition) else . end)" || continue
      fi
      continue
    fi
    if [[ "$stacked" == true ]] && ! dep_body_declares "$bb" "$u" "$dep"; then continue; fi
    if [[ "$labels" == *awaiting-release* ]] && dep_awaiting_release_holds "$(jqf -c --arg id "$id" '.units[] | select(.id==$id)' "$UNITS")" "$dep"; then continue; fi
    if dep_delivered_in_ledger "$dep"; then
      dep_blocker_forget "$issue" "$dep"
      dep_release_delivered "$id" "$dep" "$has_note"; continue
    fi
    decision="${DEP_CYCLE_HANDOFFS[$issue]:-}"
    if [[ -n "$decision" ]]; then
      unset 'DEP_CYCLE_HANDOFFS[$issue]'
      dep_now to_supervisor "$id" "$decision"
      continue
    fi
    # Break an unlatched mutual wait once; a latched cycle goes to the arbiter once.
    pair_key="$dep:$issue"
    if [[ "$issue" =~ ^[0-9]+$ && "${DEP_BLOCKED_PAIR_COUNTS[$pair_key]:-0}" =~ ^[1-9][0-9]*$ ]]; then
      if [[ "$real_wait" == true ]]; then
        (( issue <= dep )) || dep_now to_supervisor "$id" "dependency cycle between #$issue and #$dep: arbiter, rule which goes first or merge the two"
        continue
      fi
      dep_blocker_forget "$issue" "$dep"
      unblock_unit "$id" "#$dep waits on #$issue: dependency cycle broken here"; continue
    fi
    [[ "$has_info" == true ]] || continue
    if (( gh_due )) && [[ "$state" == OPEN && "$real_wait" != true && "$pilot" == true ]] && ! dep_body_declares "$bb" "$u" "$dep" \
        && dep_now stack_approved_dependency "$id" "$dep" "$u"; then continue; fi
    # A closed issue that delivered nothing goes through dep_dead_sweep; stale closed cache state cannot release it.
    if [[ "$real_wait" == true && "$state" == CLOSED ]]; then # a stale closed cache with no unit row needs one fresh read; a fresh MERGED releases as delivered (#536)
      if dep_has_unit "$dep"; then continue; fi; fresh="$(dep_fresh_state "$dep")"
      [[ "$fresh" == CLOSED || "$fresh" == MERGED ]] || continue; [[ "$fresh" != MERGED ]] || state=MERGED
    fi
    if [[ "$state" == CLOSED || "$state" == MERGED ]]; then
      dep_blocker_forget "$issue" "$dep"
      if [[ "$state" == MERGED ]]; then dep_release_delivered "$id" "$dep" "$has_note"; else unblock_unit "$id" "#$dep delivered"; fi
      continue
    fi
    # Other delivered children clear a tracker wait, including a latched wait.
    if [[ "$state" == OPEN ]] && tracker_dep_cleared "$dep" "$issue"; then
      dep_blocker_forget "$issue" "$dep"
      unblock_unit "$id" "#$dep tracker: every other child delivered"; continue
    fi
    if [[ "$state" == OPEN ]] && dead_blocker_resolve "$id" "$dep" "$issue" "$real_wait"; then
      dep_blocker_forget "$issue" "$dep"; continue
    fi
    # A roadmap epic is not delivered; release one wait and escalate a repeat.
    if [[ "$real_wait" != true && ",$labels," =~ ,roadmap(-epic|-theme)?, ]]; then
      if [[ "$epic_seen" == true ]]; then
        dep_blocker_forget "$issue" "$dep"
        decision="$(decision_entry 'Hand off repeated roadmap block to supervisor' 'the same roadmap epic blocked this unit twice' "history contains repeated epic-not-predecessor events for #$dep" '["Keep waiting for the roadmap epic to close"]' scheduler)"
        set_unit "$id" "$(hist supervisor-escalated "parked twice on roadmap epic #$dep" "$decision") | del(.blocked_on) | .note=$(js "parked twice on roadmap epic #$dep: decide scope") | .stage=\"supervisor-review\""
        say "unit $id escalated: parked twice on roadmap epic #$dep"
      else
        dep_blocker_forget "$issue" "$dep"
        set_unit "$id" "$(hist epic-not-predecessor "#$dep") | del(.blocked_on) | .note=$(js "#$dep is a roadmap epic, not a predecessor: implement this slice") | .stage=(if .blocked_resume_stage == \"repair-pending\" then \"repair-pending\" elif .pr != null then \"review-pending\" else \"implement-pending\" end) | del(.blocked_resume_stage)"
        say "unit $id released: #$dep is a roadmap epic, not a predecessor"
      fi
    fi
  done < <(jqf -r --arg label "$pilot_label" --arg note "$delivered_note" --slurpfile c <(printf '%s' "$dep_cache") '
    .units[] | select(.stage=="blocked-external" and .blocked_on != null)
    | (.blocked_on | tostring) as $d | ($c[0][$d]) as $x
    | (if (.body_blocked_by | type) == "array" then ([.body_blocked_by[] | select(type == "number") | tostring] | join(" ")) else "?" end) as $bb
    | (($label != "") and (try any(.labels[]?; if type == "string" then . == $label else .name == $label end) catch false)) as $pilot
    | [.id, $d, ((.issue // "") | tostring), (.size_recut_pending == true), (.stacked_on != null and .stacked_on_released != true), $bb,
       (((.dep_wait_delivery // "") | tostring) == $d),
       (if ($x | type) == "object" then ($x.state // "") else "" end), (if ($x | type) == "object" then (($x.labels // "") | tostring) else "" end),
       ($x != null and $x != false), $pilot,
       (try (((.task // "") | contains($note | gsub("@@"; $d)))) catch false),
       (try any(.history[]?; .stage == "epic-not-predecessor" and .result == ("#" + $d)) catch false),
       (if $bb == "?" or $pilot then tojson else "" end)]
    | map(tostring) | join("\u001f")' "$UNITS")
  dep_q_flush
  intake_mark release_row
  # Release only parked units waiting on a predecessor; preserve unrelated supervisor parks.
  while IFS="$US" read -r id dep marked state; do
    if [[ "$marked" == "$dep" ]] && ! dep_delivered_in_ledger "$dep" && { dep_has_unit "$dep" || { [[ "$state" == CLOSED ]] && ! dep_fresh_closed "$dep"; }; } && [[ "$state" != MERGED ]]; then continue; fi
    if dep_delivered_in_ledger "$dep" || [[ "$state" =~ ^(CLOSED|MERGED)$ ]]; then
      unblock_unit "$id" "parked on #$dep, which is delivered"
    fi
  done < <(jqf -r --slurpfile c <(printf '%s' "$dep_cache") '.units[] | select(.stage=="parked" and (.parked_reason == null or .parked_reason == "waiting-predecessor") and .size_recut_pending != true and (.blocked_on | type)=="number")
    | [.id, (.blocked_on | tostring), ((.dep_wait_delivery // "") | tostring), (try ($c[0][(.blocked_on | tostring)].state // "") catch "")] | join("\u001f")' "$UNITS")
  dep_q_flush
  DEP_ROWS_PASS=0 SET_UNIT_QUEUE=0
  intake_mark parked_release
  # A ready issue with no predecessor has no release event; keep non-ready issues on the supervisor route.
  while IFS="$US" read -r id ready; do
    if [[ "$ready" == true ]]; then
      unblock_unit "$id" "no predecessor recorded; issue remains ready-for-agent"
    else
      to_supervisor "$id" "blocked-external without a predecessor: nothing can release it"
    fi
  done < <(jqf -r --slurpfile c <(printf '%s' "$dep_cache") '.units[]
    | select(.stage=="blocked-external" and .blocked_on == null and .size_recut_pending != true)
    | [ .id, (((($c[0][(.issue | tostring)].labels // "") | split(",")) | index("ready-for-agent")) != null) ]
    | map(tostring) | join("\u001f")' "$UNITS")
  intake_mark no_blocker_escalate
  dep_hold_parked; intake_mark hold_parked
  if (( gh_due )); then
    reconcile_stacked_units; intake_mark reconcile_stacked
    DEP_SWEEP=1 DEP_ROWS_PASS=1 DEP_ROWS_BUILT=0; dep_rows_build; dep_rows_prime
    dep_dead_sweep || :; intake_mark dep_dead_sweep
    dep_dead_unpark || :; intake_mark dep_dead_unpark
    DEP_SWEEP=0 DEP_ROWSJSON_BUILT=0 DEP_ROWS_PASS=0 DEP_ROWS_BUILT=0
    obsolete_close_retry || :; intake_mark obsolete_close_retry
    park_label_sweep || :; intake_mark park_label_sweep
  fi
  intake_steps_say "dep detail steps"
}
release_dependency_blocks() {
  local TICK_STEP_LOCK_RESULT=""
  tick_step_lock_run release_dependency_blocks release_dependency_blocks_pass "$@"
}
dep_rows_prime() { # one history pass for every waiter's predecessor; the sweeps call it in the main shell, dep_rows_json reads it from a subshell
  local n rows need
  DEP_ROWSJSON=(); DEP_ROWSJSON_BUILT=0
  need="$(jqf -c '[.units[] | (.dep_wait_delivery | numbers), (if .stage=="blocked-external" and .dep_wait_delivery == null then .blocked_on else empty end), (if .stage=="parked" and .parked_reason=="waiting-predecessor" then .blocked_on else empty end)] | map(select(type=="number")) | unique' "$UNITS")" || return 0
  while IFS=$'\x1f' read -r n rows; do DEP_ROWSJSON["$n"]="$rows"; done < <(jqf -r --argjson need "$need" \
    '. as $doc | $need[] | . as $d | "\($d)\u001f\([$doc.units[] | select(.issue == $d)] | tojson)"' <(units_history_doc))
  DEP_ROWSJSON_BUILT=1
}
dep_rows_json() { # issue → its ledger rows as a json array
  if (( DEP_ROWSJSON_BUILT )) && [[ -v "DEP_ROWSJSON[$1]" ]]; then printf '%s' "${DEP_ROWSJSON[$1]}"; return; fi
  jqf -c --argjson d "$1" '[.units[] | select(.issue == $d)]' <(units_history_doc)
}
dep_dead_to_triage() {
  local id="$1" dep="$2" evidence="$3" issue
  issue="$(unit_field "$id" '.issue // empty')"; [[ "$issue" =~ ^[1-9][0-9]*$ ]] || return 1
  if [[ "$(unit_field "$id" '.dep_dead_triaged // empty')" == "$dep" ]]; then
    set_unit "$id" ".dep_wait_delivery=$dep | del(.blocked_on, .parked_reason, .unpark_condition)" || return 1
    to_supervisor "$id" "$evidence. needs-triage already replanned this ticket and it blocked on #$dep again. Decide: recut this unit with the prerequisite included, close it, or rule that it starts without #$dep"
    return 0
  fi
  scheduler_issue_transition "$issue" needs-triage dep-dead-repeat >/dev/null 2>&1 || { say "dep-dead unit=$id issue=#$issue: needs-triage transition refused; retry next sweep"; return 1; }
  dispatch_issue_path_comment "$issue" "${REPO:-${ZF_REPO:-}}" "The scheduler proved that predecessor #$dep can never deliver, and this ticket's unit blocked on it again after arbitration, so it was returned to needs-triage (reason: dep-dead-repeat). Triage should drop or replace the dependency on #$dep. Evidence: $evidence" >/dev/null 2>&1 \
    || { say "dep-dead unit=$id issue=#$issue: triage comment failed; retry next sweep"; return 1; }
  set_unit "$id" ".blocked_on=$dep | del(.parked_reason, .unpark_condition) | .dep_dead_triaged=$dep" && unblock_unit "$id" "ticket #$issue returned to needs-triage: predecessor #$dep can never deliver" || return 1
  echo "[$STAMP] dep-dead unit=$id predecessor=#$dep action=triaged reason=repeat" >> "$A/alerts/events.md"
}
dep_dead_sweep() { # at most one unit per sweep reaches the arbiter; no state, so nothing can wedge it
  local u id dep evidence
  while IFS= read -r u; do
    id="$(jqf -r .id <<<"$u")"; dep="$(jqf -r '.dep_wait_delivery // .blocked_on' <<<"$u")"
    evidence="$(dep_predecessor_dead "$u" "$dep")" || continue
    if [[ "$(jqf -r '.dep_dead_proved // empty' <<<"$u")" == "$dep" ]] && ! dep_stopped_waiting_on "$id" "$dep"; then
      dep_stop_waiting "$id" "$dep" "dead predecessor blocked it again after arbitration"
      echo "[$STAMP] dep-dead unit=$id predecessor=#$dep action=released reason=repeat" >> "$A/alerts/events.md"
    elif [[ "$(jqf -r '.dep_dead_proved // empty' <<<"$u")" == "$dep" ]]; then
      if ! dep_dead_to_triage "$id" "$dep" "$evidence"; then
        set_unit "$id" "$(hist supervisor-park "blocked on dead predecessor #$dep again after arbitration") | .dep_wait_delivery=$dep | del(.blocked_on) | .stage=\"parked\" | .parked_reason=\"dep-dead-repeat\" | .note=$(js "$evidence") | .unpark_condition=$(js "#$dep delivered in the ledger or configured park expiry closes this issue as not planned")"
        echo "[$STAMP] dep-dead unit=$id predecessor=#$dep action=parked reason=repeat" >> "$A/alerts/events.md"
      fi
    else
      set_unit "$id" "$(hist dep-dead-proved "#$dep") | .dep_dead_proved=$dep | .dep_wait_delivery=$dep | del(.blocked_on, .unpark_condition)"
      to_supervisor "$id" "$evidence. Decide: recut this unit with the prerequisite included, close it, or rule that it starts without #$dep"
    fi
    return 0
  done < <(jqf -c '.units as $units | [$units[] | select(.size_recut_pending != true and ((.stage=="blocked-external" and (.blocked_on | type)=="number" and (.dep_wait_delivery == null or .dep_wait_delivery == .blocked_on)) or (.stage=="parked" and .parked_reason=="waiting-predecessor" and (.blocked_on | type)=="number"))) | . as $w | ($units | map(select(.issue == $w.blocked_on))) as $rows | select(($rows | length)==0 or all($rows[]; .stage | IN("closed","parked")))] | sort_by(-.issue) | .[]' "$UNITS")
}
dep_dead_unpark() { # delivery clears every repeat park; a dead undelivered blocker gets one pre-repeat release, then its ticket goes to needs-triage once (#3483)
  local u id dep evidence
  while IFS= read -r u; do
    id="$(jqf -r .id <<<"$u")"; dep="$(jqf -r .dep_wait_delivery <<<"$u")"
    if dep_delivered_in_ledger "$dep"; then
      set_unit "$id" ".blocked_on=$dep | del(.parked_reason, .unpark_condition)"
      dep_release_delivered "$id" "$dep" true
      (( ! DEP_SWEEP )) || dep_rows_prime # a released waiter can be another waiter's predecessor row
      echo "[$STAMP] dep-dead unit=$id predecessor=#$dep action=released reason=delivered" >> "$A/alerts/events.md"
      continue
    fi
    if dep_stopped_waiting_on "$id" "$dep"; then
      evidence="$(dep_predecessor_dead "$u" "$dep")" && dep_dead_to_triage "$id" "$dep" "$evidence"
      continue
    fi
    dep_predecessor_dead "$u" "$dep" >/dev/null || continue # fail closed: closed on GitHub is not delivered, and not proven dead stays parked
    set_unit "$id" ".blocked_on=$dep | del(.parked_reason, .unpark_condition)"
    dep_stop_waiting "$id" "$dep" "it was closed without delivering, its work is not in main"
    (( ! DEP_SWEEP )) || dep_rows_prime # a released waiter can be another waiter's predecessor row
    echo "[$STAMP] dep-dead unit=$id predecessor=#$dep action=released reason=parked-before-release" >> "$A/alerts/events.md"
  done < <(jqf -c '.units[] | select(.stage=="parked" and .parked_reason=="dep-dead-repeat" and (.dep_wait_delivery | type)=="number")' "$UNITS")
}
# Re-block dependents of parked blockers and escalate supervisor parks with waiters; both ledger-only passes are idempotent.
dep_hold_parked() {
  local id n note
  while IFS=$'\t' read -r id n; do
    dep_delivered_in_ledger "$n" && continue
    set_unit "$id" "$(hist_blocked blocker-held "$n" parked-blocker "released while #$n is parked or open and nothing was built; waiting again") | .blocked_on=$n | .note=$(js "waiting for predecessor #$n") | .stage=\"blocked-external\" | .task |= (. // \"\" | sub(\"\\n\\nScheduler note: predecessor #$n is parked or can never deliver \\\\([^)]*\\\\)[^\\n]*\"; \"\"))"
    say "unit $id blocked again on #$n: the scheduler had stopped waiting on a blocker that is parked or open"
  done < <(jqf -r '. as $r | .units[] | select(.stage == "implement-pending" and .pr == null and .blocked_on == null and .size_recut_pending != true)
    | ((.history // []) | map(select(.stage == "unblocked")) | last // {}) as $e
    | select(($e.result // "") | test("^stopped waiting on #[0-9]+:"))
    | ($e.result | capture("^stopped waiting on #(?<n>[0-9]+):").n | tonumber) as $n
    | select([$r.units[] | select(.issue == $n)] | length > 0 and all(.[]; .stage | IN("closed", "wontfix", "duplicate", "done") | not))
    | select(.history | (map(.stage) | rindex("unblocked")) as $at | all(.[$at + 1:][]; (.stage | IN("supervisor-requeue", "supervisor-reroute", "supervisor-cap-rule")) | not))
    | [.id, $n] | @tsv' "$UNITS")
  while IFS=$'\t' read -r id n note; do
    set_unit "$id" "$(if [[ "$n" == 0 ]]; then printf 'del(.held_dependents)'; else printf '.held_dependents=%s' "$n"; fi)"
    [[ -z "$note" ]] || to_supervisor "$id" "parked blocker holds $n dependents: deliver it, recut it, close it or rule it obsolete"
  done < <(jqf -r '. as $r | def reaches($u; $n; $seen): ($u.blocked_on) as $b
      | if ($b | type) != "number" then false elif $b == $n then true elif ($seen | index($b)) != null then false
        else any($r.units[]; .stage == "blocked-external" and .issue == $b and reaches(.; $n; $seen + [$b])) end;
    .units[] | select((.stage == "parked" or .stage == "supervisor-review") and (.issue | type) == "number") | . as $p
    | ([$r.units[] | select(.stage == "blocked-external" and .size_recut_pending != true and reaches(.; $p.issue; []))] | length) as $n
    | select($n != (.held_dependents // 0))
    | [.id, $n, (if $p.stage == "parked" and $p.parked_reason == "supervisor-park" and $p.held_dependents == null and $n > 0 then "escalate" else "" end)] | @tsv' "$UNITS")
}
dep_blocker_forget() { # dynamic local map: keep mutual-cycle checks current as units leave blocked-external
  local key="$1:$2" count
  count="${DEP_BLOCKED_PAIR_COUNTS[$key]:-0}"
  if (( count > 1 )); then
    DEP_BLOCKED_PAIR_COUNTS["$key"]=$((count - 1))
  else
    unset 'DEP_BLOCKED_PAIR_COUNTS[$key]'
  fi
}
unblock_unit() { # unit reason [released-issue kind why]: the triple lands in .released_deps so the review prompt can say the scheduler released it (review-rules.sh)
  local rel=""
  [[ "${3:-}" =~ ^[0-9]+$ ]] && rel=" | .released_deps = (((.released_deps // []) | map(select(.issue != $3))) + [{issue: $3, kind: $(js "$4"), reason: $(js "$5")}])"
  set_unit "$1" "$(hist unblocked "$2")$rel | (if .dep_wait_delivery != null and .dep_wait_delivery == .blocked_on then del(.dep_wait_delivery, .unpark_condition) else . end) | del(.blocked_on) | .note=null | .stage=(if .blocked_resume_stage == \"repair-pending\" then \"repair-pending\" elif .pr != null then \"review-pending\" else \"implement-pending\" end) | del(.blocked_resume_stage)"
  say "unit $1 unblocked: $2"
}

stack_initial_branch() { # unit base-branch base-sha; rebase existing implementation work onto a newly approved predecessor
  local id="$1" branch base_sha="$3" remote_head wt base_ref child_head fork_sha child_count pr
  branch="$(unit_field "$id" .branch)"
  [[ -n "$branch" && "$base_sha" =~ $SHA_RE ]] || return 1
  remote_head="$(git -C "$ROOT" ls-remote origin "refs/heads/$branch" 2>/dev/null | awk 'NR==1 {print $1}')"; pr="$(unit_field "$id" '.pr // empty')"; if [[ "$pr" =~ ^[1-9][0-9]*$ && ! "$remote_head" =~ $SHA_RE ]]; then return 1; fi; pr_branch_writer_gate_for_branch "$id" "$branch" "$remote_head" || return 1
  if [[ "$remote_head" =~ $SHA_RE ]]; then
    wt="$(ensure_clone "$id" "$branch" 1 "$remote_head" "$2" "$base_sha")" || return 1
  else
    wt="$(ensure_clone "$id" "$branch" 0 "" "$2" "$base_sha")" || return 1
  fi
  base_ref="refs/remotes/origin/$2"
  child_head="$(git -C "$wt" rev-parse -q --verify "refs/heads/$branch^{commit}" 2>/dev/null)" || return 1
  if ! git -C "$wt" merge-base --is-ancestor "$base_sha" "$child_head" 2>/dev/null; then
    fork_sha="$(git -C "$wt" merge-base "$child_head" "$base_ref" 2>/dev/null)" || return 1
    child_count="$(git -C "$wt" rev-list --count "$fork_sha..$branch" 2>/dev/null)" || return 1
    if [[ "$child_count" == 0 ]]; then
      git -C "$wt" checkout -q "$branch" && git -C "$wt" reset --hard "$base_ref" >/dev/null || return 1
    else
      git -C "$wt" rebase --onto "$base_ref" "$fork_sha" "$branch" >/dev/null 2>&1 || {
        git -C "$wt" rebase --abort >/dev/null 2>&1 || :
        return 1
      }
    fi
  fi
  child_head="$(git -C "$wt" rev-parse "refs/heads/$branch^{commit}")" || return 1
  if [[ "$remote_head" =~ $SHA_RE ]]; then
    if [[ "$child_head" != "$remote_head" ]]; then
      tick_prs_changed
      git -C "$wt" push -q --force-with-lease="refs/heads/$branch:$remote_head" origin "$branch" || return 1
    fi
  elif [[ "$child_head" != "$base_sha" ]]; then
    tick_prs_changed
    git -C "$wt" push -q -u origin "$branch" || return 1
  fi
  if [[ "$pr" =~ ^[0-9]+$ ]]; then tick_prs_changed; gh pr edit "$pr" --base "$2" >/dev/null 2>&1 || return 1; fi
}

restack_branch() { # unit base-branch base-sha; rebase only this unit's commits and publish against the observed child head
  local id="$1" branch="$2" base_sha="$3" old_base old_base_branch pr remote_head wt base_ref child_head child_count
  branch="$(unit_field "$id" .branch)"; old_base="$(unit_field "$id" '.stacked_on_sha // empty')"
  old_base_branch="$(unit_field "$id" '.stacked_on_branch // empty')"; pr="$(unit_field "$id" '.pr // empty')"
  [[ "$branch" ]] && [[ "$base_sha" =~ $SHA_RE ]] && [[ "$old_base" =~ $SHA_RE ]] || return 1
  remote_head="$(git -C "$ROOT" ls-remote origin "refs/heads/$branch" 2>/dev/null | awk 'NR==1 {print $1}')"; if [[ "$pr" =~ ^[1-9][0-9]*$ && ! "$remote_head" =~ $SHA_RE ]]; then return 1; fi; pr_branch_writer_gate_for_branch "$id" "$branch" "$remote_head" || return 1
  if [[ "$remote_head" =~ $SHA_RE ]]; then
    wt="$(ensure_clone "$id" "$branch" 1 "$remote_head" "$2" "$base_sha")" || return 1
  else
    wt="$(ensure_clone "$id" "$branch" 0 "" "$2" "$base_sha")" || return 1
  fi
  base_ref="refs/remotes/origin/$2"
  child_head="$(git -C "$wt" rev-parse -q --verify "refs/heads/$branch^{commit}" 2>/dev/null)" || return 1
  if git -C "$wt" merge-base --is-ancestor "$old_base" "$child_head" 2>/dev/null; then
    child_count="$(git -C "$wt" rev-list --count "$old_base..$branch" 2>/dev/null)" || return 1
    if [[ "$child_count" == 0 ]]; then
      git -C "$wt" checkout -q "$branch" && git -C "$wt" reset --hard "$base_ref" >/dev/null || return 1
    else
      git -C "$wt" rebase --onto "$base_ref" "$old_base" "$branch" >/dev/null 2>&1 || {
        git -C "$wt" rebase --abort >/dev/null 2>&1 || :
        return 1
      }
    fi
  elif ! git -C "$wt" merge-base --is-ancestor "$base_ref" "$child_head" 2>/dev/null; then
    return 1
  fi
  tick_prs_changed
  if [[ "$remote_head" =~ $SHA_RE ]]; then
    git -C "$wt" push -q --force-with-lease="refs/heads/$branch:$remote_head" origin "$branch" || return 1
  else
    git -C "$wt" push -q -u origin "$branch" || return 1
  fi
  if [[ -n "$pr" && "$old_base_branch" != "$2" ]]; then gh pr edit "$pr" --base "$2" >/dev/null 2>&1 || return 1; fi
}

reconcile_stacked_units() {
  local child id dep parent parent_id parent_pr parent_branch parent_stage parent_approved parent_reviewed parent_state parent_head parent_snapshot dep_info prs
  local child_stage old_stack issue_state
  tick_prs_prime
  prs="$(tick_prs 2>/dev/null)" || prs='[]'
  while IFS= read -r child; do
    if [[ -z "$TICK_PRS" ]]; then tick_prs_prime; prs="${TICK_PRS:-[]}"; fi
    id="$(jqf -r .id <<<"$child")"; dep="$(jqf -r '.blocked_on // empty' <<<"$child")"
    parent_id="$(jqf -r '.stacked_on_unit // empty' <<<"$child")"
    parent="$(jqf -c --arg id "$parent_id" '.units[] | select(.id==$id)' <(units_history_doc))"
    [[ -n "$dep" && -n "$parent" ]] || continue
    parent_pr="$(jqf -r '.pr // empty' <<<"$parent")"; parent_branch="$(jqf -r '.branch // empty' <<<"$parent")"
    parent_stage="$(jqf -r .stage <<<"$parent")"; parent_approved="$(jqf -r '.approved_sha // empty' <<<"$parent")"
    parent_reviewed="$(jqf -r '.reviewed_pr_head // empty' <<<"$parent")"
    child_stage="$(jqf -r .stage <<<"$child")"; old_stack="$(jqf -r '.stacked_on_sha // empty' <<<"$child")"
    [[ "$(jqf -r '.size_recut_pending // false' <<<"$child")" == true ]] && continue
    # Once a worker exits, a size escalation owns the unit; restacking must not send it back to review.
    case "$child_stage" in implement|review|repair|rereview|supervisor-review|parked) continue ;; esac
    [[ "$parent_pr" =~ ^[0-9]+$ && -n "$parent_branch" ]] || continue
    parent_snapshot="$(jqf -c --argjson pr "$parent_pr" '[.[] | select(.number==$pr) | {headRefOid}] | .[0] // empty' <<<"$prs")"
    if [[ -n "$parent_snapshot" ]]; then
      parent_state=OPEN
      parent_head="$(jqf -r '.headRefOid // empty' <<<"$parent_snapshot")"
    else
      parent_state="$(pr_view "$parent_pr" state)"
      parent_head=""
    fi
    case "$parent_state" in
      CLOSED)
        set_unit "$id" "$(hist_blocked stack-waiting "$dep" stacked-pr predecessor-PR-$parent_pr-closed) | .stage=\"blocked-external\""
        say "unit $id waits: stacked predecessor PR #$parent_pr closed"
        continue ;;
      MERGED)
        dep_info="$(dep_cache_info "$dep")"
        issue_state="$(jqf -r '.issue_state // empty' <<<"$dep_info")"
        [[ -n "$issue_state" ]] || issue_state="$(gh issue view "$dep" --json state --jq .state 2>/dev/null)"
        [[ "$issue_state" == CLOSED && "$MAIN_HEAD" =~ $SHA_RE ]] || {
          [[ "$child_stage" == blocked-external ]] || set_unit "$id" "$(hist_blocked stack-waiting "$dep" stacked-pr predecessor-PR-$parent_pr-merged-waiting-for-release) | .stage=\"blocked-external\""
          continue
        }
        if ! restack_branch "$id" main "$MAIN_HEAD"; then
          say "unit $id remains stacked: could not restack on main $MAIN_HEAD"
          continue
        fi
        set_unit "$id" "$(hist stack-released main@$MAIN_HEAD-after-predecessor-release) | .stacked_on_released=true | .stacked_on_branch=\"main\" | .stacked_on_sha=$(js "$MAIN_HEAD") | del(.blocked_on) | .approved_sha=null | .reviewed_sha=null | .reviewed_pr_head=null | .stage=(if .pr != null then \"review-pending\" else \"implement-pending\" end)"
        say "unit $id restacked on main@$MAIN_HEAD after predecessor release"
        continue ;;
      OPEN) ;;
      *)
        [[ "$child_stage" == blocked-external ]] || set_unit "$id" "$(hist_blocked stack-waiting "$dep" stacked-pr predecessor-PR-$parent_pr-state-$parent_state) | .stage=\"blocked-external\""
        continue ;;
    esac
    # A worker refused this release twice: an open parent frees nothing here, and the MERGED branch above is the delivery.
    jqf -e '.stage == "blocked-external" and .dep_wait_delivery != null and .dep_wait_delivery == .blocked_on' <<<"$child" >/dev/null && continue
    [[ "$parent_head" =~ $SHA_RE ]] || parent_head="$(pr_view "$parent_pr" headRefOid)"
    [[ "$parent_head" =~ $SHA_RE ]] || continue
    if [[ "$parent_head" != "$old_stack" ]]; then
      if ! restack_branch "$id" "$parent_branch" "$parent_head"; then
        say "unit $id remains stacked: could not restack on $parent_id@$parent_head"
        continue
      fi
      set_unit "$id" "$(hist_blocked stacked_on "$dep" stacked-pr "$parent_id@$parent_head") | .stacked_on=$(js "$parent_id@$parent_head") | .stacked_on_sha=$(js "$parent_head") | .stacked_on_branch=$(js "$parent_branch") | .approved_sha=null | .reviewed_sha=null | .reviewed_pr_head=null | .stage=\"blocked-external\""
      child_stage=blocked-external
      say "unit $id restacked on $parent_id@$parent_head"
    fi
    parent="$(jqf -c --arg id "$parent_id" '.units[] | select(.id==$id)' <(units_history_doc))"
    parent_stage="$(jqf -r .stage <<<"$parent")"; parent_approved="$(jqf -r '.approved_sha // empty' <<<"$parent")"
    parent_reviewed="$(jqf -r '.reviewed_pr_head // empty' <<<"$parent")"
    if [[ "$parent_stage" == ready-to-merge && "$parent_approved" == "$parent_head" && "$parent_reviewed" == "$parent_head" ]]; then
      if [[ "$child_stage" == blocked-external ]]; then
        set_unit "$id" "$(hist stack-resumed $parent_id@$parent_head-approved) | .stage=(if .pr != null then \"review-pending\" else \"implement-pending\" end)"
        say "unit $id resumed on approved predecessor $parent_id@$parent_head"
      fi
    elif [[ "$child_stage" != blocked-external ]]; then
      set_unit "$id" "$(hist_blocked stack-waiting "$dep" stacked-pr predecessor-$parent_id-not-approved-at-$parent_head) | .stage=\"blocked-external\""
      say "unit $id waits: predecessor $parent_id is not approved at $parent_head"
    fi
  done < <(jqf -c '.units[] | select(.stacked_on != null and .stacked_on_released != true)' "$UNITS")
}
