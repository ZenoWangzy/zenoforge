# Stop-loss closes the unit and sends the issue to recut. When recut refuses the split, admission returns the issue to
# ready-for-agent, but the unit stays closed and intake skips it forever. Reopen that one unit, refill its stop-loss
# budget once (a supervisor-requeue history entry resets the round count), and mark it so a second stop-loss stays closed.
intake_reopen_refused_recut() { # issue state-file → 0 when the issue's single closed unit was reopened
  local n="$1" state_file="$2" refused u id
  refused="$(jqf_optional_file "$state_file" -r 'select(.state == "ready-for-agent" and .hold == null) | .recut_refused_at // empty' 2>/dev/null)" || return 1
  [[ -n "$refused" ]] || return 1
  u="$(jqf -c --argjson n "$n" --arg refused "$refused" '
    [.units[] | select(.issue == $n or .branch == ("agent/issue-" + ($n | tostring)))] as $us
    | select(($us | length) == 1) | $us[0]
    | select(.stage == "closed" and ((.history // []) | map(select(.stage != "supervisor-cap-default")) | last | (.stage | IN("supervisor-budget-recut", "supervisor-cap-triage-recut")) and .at < $refused))' <(units_history_doc))" || return 1
  [[ -n "$u" ]] || return 1
  id="$(jqf -r '.id' <<<"$u")"
  restore_archived_unit "$id" || return 1 # a retired closed unit lives in the archive; bring it back to the hot ledger before set_unit
  if jqf -e '.recut_reopened_at' <<<"$u" >/dev/null; then
    jqf -e '.recut_reopen_refused' <<<"$u" >/dev/null && return 1
    set_unit "$id" '.recut_reopen_refused = true' && say "intake recut-reopen unit=$id issue=#$n: stop-loss budget already refilled once; stays closed"
    return 1
  fi
  set_unit "$id" "$(hist supervisor-requeue "recut refused at $refused; reopened with a refilled stop-loss budget") | .stage = \"implement-pending\" | .recut_reopened_at = \"$STAMP\" | .note = null | del(.blocked_on, .self_fix_pending, .recut_routed)" \
    && say "intake recut-reopen unit=$id issue=#$n: recut refused at $refused; stop-loss budget refilled" \
    && added=$((${added:-0}+1)) && INTAKE_ADDED=$((${INTAKE_ADDED:-0}+1)) # a reopen is admitted work: it consumes want (added is register_new_issues local)
}
# intake.sh's existing-only walk checks this before its no-episode skip. Let that path run the same one-time restore;
# otherwise an archived recut unit is skipped before the full candidate walk can see or note it.
intake_recut_refused() { # unit id → true only when this unit's refused recut restore is spent
  local id="$1" i issue issue_state_path
  if intake_index_load; then
    [[ -n "${ix_ref[$id]:-}" ]] && return 0
    for i in "${!ix_id[@]}"; do
      [[ "${ix_id[i]}" == "$id" ]] || continue
      [[ "${ix_stage[i]}" == closed ]] || return 1
      break
    done
  else
    jqf -e --arg id "$id" 'any(.units[]; .id == $id and .stage == "closed")' "$(intake_units_view)" >/dev/null 2>&1 || return 1
  fi
  [[ "$id" =~ ^issue-([1-9][0-9]*)$ ]] || return 1
  issue="${BASH_REMATCH[1]}"
  issue_state_path="$ZF_ISSUE_STATE_DIR/$issue.json"
  intake_reopen_refused_recut "$issue" "$issue_state_path" && return 1
  if intake_index_load; then [[ -n "${ix_ref[$id]:-}" ]]; return; fi
  jqf -e --arg id "$id" 'any(.units[]; .id == $id and .stage == "closed" and .recut_reopen_refused == true)' "$(intake_units_view)" >/dev/null
}
intake_recut_refusal_age() {
  local refused="$1" refused_epoch now
  refused_epoch="$(source "$SCHEDULER_AGENT_LIB" >/dev/null 2>&1 && agent_epoch -u "$refused" 2>/dev/null || true)"
  now="${NOW_EPOCH:-$(date +%s)}"
  [[ "$now" =~ ^[0-9]+$ ]] || now="$(date +%s)"
  if [[ "$refused_epoch" =~ ^[0-9]+$ ]] && (( now >= refused_epoch )); then
    printf '%ss\n' "$((now - refused_epoch))"
  else
    printf 'unknown\n'
  fi
}
intake_recut_refused_decision() {
  local id="$1" n="$2" state_path u refused age
  u="$(jqf -c --arg id "$id" '[.units[] | select(.id == $id)][0] // empty' <(units_history_doc))" || return 1
  [[ -n "$u" ]] || return 1
  jqf -e '.stage == "closed" and .recut_reopen_refused == true' <<<"$u" >/dev/null || return 1
  state_path="$ZF_ISSUE_STATE_DIR/$n.json"
  refused="$(jqf_optional_file "$state_path" -r '.recut_refused_at // empty' 2>/dev/null)" || return 1
  [[ -n "$refused" ]] || return 1
  jqf -e --arg refused "$refused" '.recut_refused_decision_at == $refused' <<<"$u" >/dev/null && return 0
  restore_archived_unit "$id" || return 1
  age="$(intake_recut_refusal_age "$refused")"
  to_supervisor "$id" \
    "spent recut refusal for issue #$n (refusal_age=$age): choose recut, close the dependents' edge, or record a park reason with an owner" \
    'Bounded spent recut refusal decision' \
    'the one-time recut reopen is spent while the issue remains ready-for-agent' \
    "recut_refused_at=$refused refusal_age=$age" \
    '["Retry the spent recut refusal without a new supervisor decision"]' || return 1
  set_unit "$id" ".recut_refused_decision_at=$(js "$refused")" || return 1
  say "intake recut-refused decision unit=$id issue=#$n refusal=$refused age=$age: supervisor decision requested once"
}
intake_skip_refused_recut() {
  local n="$1" id="$2" state_path refused age note f now
  state_path="$ZF_ISSUE_STATE_DIR/$n.json"
  refused="$(jqf_optional_file "$state_path" -r '.recut_refused_at // empty' 2>/dev/null || true)"
  age="$(intake_recut_refusal_age "$refused")"
  note="unit=$id stays closed, recut refused and its reopen is spent"
  f="$A/intake-skip-noted.tsv"; now="$(date +%s)"
  if ! awk -F'\t' -v k="$n $note" -v now="$now" '$1==k && now-$2<21600{f=1} END{exit !f}' "$f" 2>/dev/null; then
    say "intake skip issue #$n: $note; refusal_age=$age"
    intake_skip_stamp "$n" "$note" "$now"
  fi
  declare -p intake_skip_counts >/dev/null 2>&1 && intake_skip recut_refused
  intake_recut_refused_decision "$id" "$n" || say "intake recut-refused decision unit=$id issue=#$n: request not recorded; retry next tick"
}
intake_unruled_spent_recut_refusal() {
  local id="$1" issue="$2" u
  u="$(jqf -c --arg id "$id" '[.units[] | select(.id == $id)][0] // empty' <(units_history_doc))" || return 1
  [[ -n "$u" ]] || return 1
  jqf -e --arg issue "$issue" '
    def ruled:
      ((.stage | IN("supervisor-park", "supervisor-close", "supervisor-recut", "supervisor-needs-info"))
        and ((.result // "") | startswith("supervisor ruling")))
      or ((.stage | IN("supervisor-requeue", "supervisor-reroute", "supervisor-approve", "supervisor-park", "supervisor-close", "supervisor-recut", "supervisor-needs-info", "supervisor-cap-rule", "supervisor-cap-rule-held", "supervisor-cap-close", "supervisor-cap-founder", "supervisor-cap-triage-recut", "supervisor-jev-recut"))
        and (.decision.owner | IN("supervisor", "typesafe")));
    (.history // []) as $h
    | ([$h | to_entries[] | select(.value.stage == "supervisor-escalated") | .key] | last // -1) as $e
    | $e >= 0
      and (($h[$e].result // "") | startswith("spent recut refusal for issue #" + $issue + " "))
      and all($h[($e + 1):][]; ruled | not)' <<<"$u" >/dev/null 2>&1
}
# A reopen is new work, but the terminal skip reads only the ledger, so a reopened issue sat ready-for-agent with no worker
# and no log line. An unconsumed episode sends it through the hold handoff, which restores the closed unit next tick.
# An issue that stayed open has no reopen event: its unit closed on purpose and stays closed. The reopen time is fixed, so
# a unit that closes again is newer than it and this cannot loop.
intake_reopen_episode() { # issue reopened-at [ruling]
  local n="$1" at="$2" kind="${3:-reopen}" word=reopened units
  [[ "$kind" == reopen ]] || word=ruling
  [[ -n "$(jqf_optional_file "$ZF_ISSUE_STATE_DIR/$n.json" -r 'select(.state == "ready-for-agent") | .state' 2>/dev/null)" ]] || return 0
  # A ruling after the delivery says more remains, so merged/landed units do not block it; a reopen event alone still does.
# A unit still carrying awaiting_release_pending blocks too: retry_awaiting_release would conclude the issue on the old PR.
  units="$(jqf -c --arg kind "$kind" --argjson n "$n" '[.units[] | select(.issue == $n or .branch == ("agent/issue-" + ($n | tostring)))]
    | {at: (map((.history // [])[-1].at // "") | max), other: (map(select((.stage != "closed" and ($kind == "reopen" or (.stage | IN("merged", "landed") | not))) or .awaiting_release_pending != null) | .stage) | unique | join(",")),
       sized: any(.[]; ((.hold_handoff_episode // "") | startswith("ruling-")) and ((.history // []) as $h
         | ([$h | to_entries[] | select(.value.stage == "hold-handoff") | .key] | max // -1) as $i
         | any($h[($i + 1):][]; .stage == "size-recut" or ((.result // "") | tostring | contains("size admission")))))}' <(units_history_doc))" || return 0
  [[ "$at" > "$(jqf -r '.at // ""' <<<"$units")" ]] || return 0
  if [[ -n "$(jqf -r '.other' <<<"$units")" ]]; then
    say "intake $word issue #$n at $at: skipped, its units ended $(jqf -r '.other' <<<"$units")"; return 0
  fi
  if [[ "$kind" == ruling ]] && jqf -e '.sized' <<<"$units" >/dev/null; then
    say "intake ruling issue #$n at $at: not restored, its last ruling restore failed size admission"; return 0
  fi
  if (source "$SCHEDULER_AGENT_LIB"; state_merge "$n" ".scheduler_handoff.episode = $(js "$kind-$at")"); then
    say "intake $word issue #$n at $at: new episode; the hold handoff restores its closed unit"
  else
    say "intake $word issue #$n at $at: could not record the episode; retry next tick"
  fi
}
# An advisor ruling sends an open issue back to ready-for-agent with no reopen event, and terminal skip kept it from any
# worker. The state change is fixed, so a unit that closes again is newer than it: one restore per ruling. A later ruling
# after a size failure would loop advisor, restore, size failure, so it stays closed and closed_units_open_issues names it.
# Work outside this repository has no worker: external_deliverable routes it to the supervisor.
# A held issue (.hold) and an issue at CONCLUDE_RUN_ATTEMPT_CAP are not restored: the hold mechanism is the exclusion, there is no list.
intake_attempt_cap() { # → CONCLUDE_RUN_ATTEMPT_CAP read from lib.sh; empty when unreadable, so callers leave the row alone
  ( REPO_DIR="$ROOT"; source "$SCHEDULER_AGENT_LIB" >/dev/null 2>&1 && printf '%s' "${CONCLUDE_RUN_ATTEMPT_CAP:-}" )
}
intake_ruling_episodes() { # issue...
  local n at cap
  cap="$(intake_attempt_cap)"; [[ "$cap" =~ ^[0-9]+$ ]] || return 0
  for n; do
    at="$(jqf_optional_file "$ZF_ISSUE_STATE_DIR/$n.json" -r --argjson cap "$cap" 'select(.state == "ready-for-agent" and (.state_changed_from | IN("needs-advisor", "needs-info", "needs-triage", "tracker"))
      and .hold == null and (.attempts // 0) < $cap and .external_deliverable.required != true) | .state_changed_at // empty' 2>/dev/null)" || continue
    [[ -z "$at" ]] || intake_reopen_episode "$n" "$at" ruling
  done
}
# An open issue whose units all ended and were closed by a stop-loss recut, with no ruling after them, is a stopped ticket:
# restore it once per unit; a unit that closes again stays closed and counted. A unit closed on purpose (obsolete, pr-closed)
# is not restored.
# The no-path note for a delivered or handled unit set is written once per state episode: closed_units_noted_at holds the
# state_changed_at it was written under, so a state change makes the row live again and no reset code is needed.
intake_closed_unit_noted() { # issue → 0 while the note covers the issue's current state episode
  [[ "$(jqf_optional_file "$ZF_ISSUE_STATE_DIR/$1.json" -r 'if (.closed_units_noted_at != null and .closed_units_noted_at == (.state_changed_at // "")) then "yes" else "no" end' 2>/dev/null)" == yes ]]
}
intake_closed_units_note() { # issue state_changed_at stages: the marker first, so a failed write is retried and a written one never repeats the supervisor note
  local n="$1" at="$2" stages="$3" cap="$4" issue_state lock_fd status=0
  if (
    scheduler_scope_lib issue-state || exit 1
    STATE_DIR="${AGENT_HOME:-${HOME:-}/.zenoforge}/state"
    DRY_RUN="${DRY_RUN:-0}"
    state_lock_take "$n" lock_fd || exit 1
    issue_state="$(state_read "$n")" || exit 1
    jqf -e --arg at "$at" --argjson cap "$cap" '
      .state == "ready-for-agent" and .hold == null and (.attempts // 0) < $cap
      and .external_deliverable.required != true and (.state_changed_at // "") == $at
    ' <<<"$issue_state" >/dev/null || exit 11
    state_merge "$n" ".closed_units_noted_at = $(js "$at")" __issue_transition_lock_held || exit 1
    source "$SCHEDULER_AGENT_LIB" && supervisor_inbox_append closed-units "intake closed-units issue=#$n needs a ruling: all units $stages" || exit 12
  ); then
    :
  else
    status=$?
    case "$status" in
      11) say "intake closed-units issue #$n: issue state changed before note; note skipped" ;;
      12) say "intake closed-units issue=#$n: supervisor note not written; the marker is set, so it is not retried" ;;
      *) say "intake closed-units issue #$n: could not record the note; retry next tick" ;;
    esac
  fi
}
intake_merged_refs_pr_for_issue() {
  local n="$1" repo="${REPO:-${ZF_REPO:-}}" query search candidates pr pr_json merged_at
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || return 1
  [[ -n "$repo" ]] || return 2
  query="repo:$repo is:pr is:merged \"Refs #$n\" in:body"
  search="$(intake_gh_read api search/issues -X GET -f "q=$query" -f per_page=100 2>/dev/null)" || return 2
  candidates="$(jqf -c --arg n "$n" '
    if (.items | type) != "array" then error("search response has no items") else
      [.items[] | select((.body // "") | test("(?im)^[[:space:]]*[-*]?[[:space:]]*refs[[:space:]:]+#" + $n + "([^0-9A-Za-z_]|$)"))
        | .number | select(type == "number")] | sort | reverse
    end' <<<"$search")" || return 2
  [[ "$candidates" != "[]" ]] || return 1
  while IFS= read -r pr; do
    [[ "$pr" =~ ^[1-9][0-9]*$ ]] || continue
    pr_json="$(intake_gh_read api "repos/$repo/pulls/$pr" 2>/dev/null)" || return 2
    jqf -e 'type == "object"' <<<"$pr_json" >/dev/null 2>&1 || return 2
    jqf -e --arg n "$n" '
      .merged == true and .base.ref == "main" and (.merge_commit_sha // "") != ""
      and ((.merged_at // "") | type == "string" and length > 0)
      and ((.body // "") | test("(?im)^[[:space:]]*[-*]?[[:space:]]*refs[[:space:]:]+#" + $n + "([^0-9A-Za-z_]|$)"))' \
      <<<"$pr_json" >/dev/null 2>&1 || continue
    merged_at="$(jqf -r '.merged_at' <<<"$pr_json")" || return 2
    printf '%s\t%s\n' "$pr" "$merged_at"
    return 0
  done < <(jqf -r '.[]' <<<"$candidates")
  return 1
}
intake_issue_ruling_after_merge() {
  local n="$1" merged_at="$2" state_file="$ZF_ISSUE_STATE_DIR/$1.json" state
  state="$(jqf_optional_file "$state_file" -c 'select(type == "object")' 2>/dev/null)" || return 2
  [[ -n "$state" ]] || return 2
  jqf -e '.state == "ready-for-agent" and .hold == null' <<<"$state" >/dev/null 2>&1 || return 2
  jqf -e --arg merged_at "$merged_at" '
    ((.state_changed_from // "") | IN("needs-advisor", "needs-info", "needs-triage", "tracker"))
    and (.state_changed_at // "") > $merged_at' <<<"$state" >/dev/null 2>&1
}
intake_close_merged_refs_pending_units() {
  local n="$1" pr="$2" ids id
  ids="$(jqf -r --argjson n "$n" '[.units[] | select((.issue == $n or .branch == ("agent/issue-" + ($n | tostring))) and .stage == "implement-pending") | .id] | .[]' "$UNITS")" || return 1
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    set_unit "$id" "if .stage == \"implement-pending\" then $(hist merged-refs-delivered "merged Refs PR #$pr superseded this implementation") | .stage=\"closed\" | .note=$(js "superseded by merged Refs PR #$pr") else . end" || return 1
  done <<<"$ids"
}
intake_skip_merged_refs_issue() {
  local n="$1" refs_pr refs_status=0 pr_number merged_at ruling_status=0
  refs_pr="$(intake_merged_refs_pr_for_issue "$n")" || refs_status=$?
  if (( refs_status == 2 )); then
    intake_skip merged_refs_pr_unknown
  elif (( refs_status == 0 )); then
    IFS=$'\t' read -r pr_number merged_at <<<"$refs_pr"
    intake_issue_ruling_after_merge "$n" "$merged_at" || ruling_status=$?
    if (( ruling_status == 1 )); then
      if scheduler_conclude_merged_pr "$n" "$pr_number"; then
        say "intake issue #$n: merged Refs PR #$pr_number; awaiting release"
      else
        say "intake issue #$n: could not conclude merged Refs PR #$pr_number; retry next tick"
      fi
      intake_close_merged_refs_pending_units "$n" "$pr_number" \
        || say "intake issue #$n: pending implement unit could not be closed after merged Refs PR #$pr_number"
      intake_skip merged_refs_pr
    elif (( ruling_status != 0 )); then
      intake_skip merged_refs_state
    else
      return 1
    fi
  else
    return 1
  fi
  return 0
}
intake_closed_unit_rows() { # issue...
  local n row units cap id refs_pr refs_status pr_number merged_at ruling_status
  cap="$(intake_attempt_cap)"; [[ "$cap" =~ ^[0-9]+$ ]] || return 0
  for n; do
    row="$(jqf_optional_file "$ZF_ISSUE_STATE_DIR/$n.json" -c --argjson cap "$cap" 'select(.state == "ready-for-agent" and .hold == null
      and (.attempts // 0) < $cap and .external_deliverable.required != true)
      | {at: (.state_changed_at // ""), from: (.state_changed_from // ""), episode: (.scheduler_handoff.episode // ""),
         noted: (.closed_units_noted_at != null and .closed_units_noted_at == (.state_changed_at // ""))}' 2>/dev/null)" || continue
    [[ -n "$row" ]] || continue
    units="$(jqf -c --argjson n "$n" --argjson row "$row" '[.units[] | select(.issue == $n or .branch == ("agent/issue-" + ($n | tostring)))] as $us
      | (($us | map((.history // [])[-1].at // "") | max) // "") as $at
      | {ids: [$us[].id], stages: ($us | map(.stage) | unique | join(",")),
         terminal: (($us | length) > 0 and all($us[]; (.stage | IN("merged", "landed", "closed", "done", "wontfix", "duplicate")))),
         closed_by_recut: (($us | length) == 1 and $us[0].stage == "closed" and (($us[0].history // []) as $h
           | ([$h | to_entries[] | select(.value.stage | IN("supervisor-budget-recut", "supervisor-cap-triage-recut", "supervisor-recut")) | .key] | max // -1) as $recut
           | $recut >= 0 and all($h[($recut + 1):][]; .stage | IN("supervisor-requeue", "pr-closed", "supervisor-cap-default")))),
         restored: any($us[]; .closed_units_restored_at != null),
         spent: (($us | length) > 0 and all($us[]; .closed_units_restored_at != null
           and ((.history // [])[-1].at // "") <= .closed_units_restored_at)),
         merged: any($us[]; .stage == "merged" or any((.history // [])[]; .stage == "merged")),
         skip: (($row.episode != "" and any($us[]; (.hold_handoff_episode // "") != $row.episode))
           or (($row.from | IN("needs-advisor", "needs-info", "needs-triage")) and $row.at > $at))}' <(units_history_doc))" || continue
    jqf -e '.terminal' <<<"$units" >/dev/null || continue
    refs_status=0
    refs_pr="$(intake_merged_refs_pr_for_issue "$n")" || refs_status=$?
    if (( refs_status == 2 )); then
      say "intake closed-units issue #$n: merged Refs PR lookup failed; retry next tick"
      continue
    elif (( refs_status == 0 )); then
      IFS=$'\t' read -r pr_number merged_at <<<"$refs_pr"
      ruling_status=0
      intake_issue_ruling_after_merge "$n" "$merged_at" || ruling_status=$?
      if (( ruling_status == 1 )); then
        if scheduler_conclude_merged_pr "$n" "$pr_number"; then
          say "intake closed-units issue #$n: merged Refs PR #$pr_number; awaiting release"
        else
          say "intake closed-units issue #$n: could not conclude merged Refs PR #$pr_number; retry next tick"
        fi
      elif (( ruling_status != 0 )); then
        say "intake closed-units issue #$n: merged Refs PR state unavailable; retry next tick"
      fi
      continue
    fi
    jqf -e '.skip | not' <<<"$units" >/dev/null || continue # a newer ruling or a pending episode already owns this row
    if jqf -e '.closed_by_recut' <<<"$units" >/dev/null; then
      id="$(jqf -r '.ids[0]' <<<"$units")"
      restore_archived_unit "$id" || continue
      if jqf -e '.restored' <<<"$units" >/dev/null; then
        [[ "$(unit_field "$id" '.closed_units_restore_refused // empty')" == true ]] \
          || { set_unit "$id" '.closed_units_restore_refused = true' && say "intake closed-units unit=$id issue=#$n: already restored once; stays closed"; }
        continue
      fi
      intake_reopen_episode "$n" "$STAMP" ruling
      [[ "$(jqf_optional_file "$ZF_ISSUE_STATE_DIR/$n.json" -r '.scheduler_handoff.episode // empty')" == "ruling-$STAMP" ]] \
        && set_unit "$id" ".closed_units_restored_at = $(js "$STAMP")"
    else
      # A delivered unit is not routed (triage would conclude on a partial PR); a handled unit set also stays closed. Route
      # every other terminal set back to automated triage, and mark it so a later ready-for-agent state cannot loop.
      if jqf -e '.merged or .spent' <<<"$units" >/dev/null; then
        jqf -e '.noted' <<<"$row" >/dev/null && continue # noted for this state episode: silent until state_changed_at moves
        intake_skip_note "$n" "all units terminal ($(jqf -r ".stages" <<<"$units")) and no restore path applies; no worker starts, a ruling is needed (a unit closed by a recut: hold.sh --rule $(jqf -r '.ids[0] // empty' <<<"$units") requeue)"
        intake_closed_units_note "$n" "$(jqf -r '.at' <<<"$row")" "$(jqf -r '.stages' <<<"$units")" "$cap"
      elif scheduler_issue_transition "$n" needs-triage closed-units-no-path >/dev/null 2>&1; then
        while IFS= read -r id; do
          [[ -n "$id" ]] || continue
          if ! restore_archived_unit "$id" || ! set_unit "$id" ".closed_units_restored_at = $(js "$STAMP")"; then
            say "intake closed-units unit=$id issue=#$n: needs-triage route succeeded but the routing marker could not be written"
          fi
        done < <(jqf -r '.ids[]' <<<"$units")
      else
        say "intake closed-units issue #$n: needs-triage transition refused (closed-units-no-path); retry next tick"
      fi
    fi
  done
  return 0
}
intake_reopen_episodes() { # issue... → one read per 20 issues: about 8 rows reach this each tick against a cap of 24 reads
  local -a issues=("$@")
  local start n at q response
  for ((start=0; start<${#issues[@]}; start+=20)); do
    q=""
    for n in "${issues[@]:start:20}"; do
      q+=" i$n: issue(number: $n) { number timelineItems(itemTypes: [REOPENED_EVENT], last: 1) { nodes { ... on ReopenedEvent { createdAt } } } }"
    done
    response="$(gh_graphql_cached_with intake_gh_read api graphql -F owner='{owner}' -F name='{repo}' -f query="query(\$owner: String!, \$name: String!) { repository(owner: \$owner, name: \$name) {$q} }" 2>/dev/null)" || continue
    while IFS=$'\t' read -r n at; do
      intake_reopen_episode "$n" "$at"
    done < <(jqf -r '.data.repository | to_entries[] | .value | select(.timelineItems.nodes[0].createdAt != null) | "\(.number)\t\(.timelineItems.nodes[0].createdAt)"' <<<"$response")
  done
}

# A guarded recut refusal hands the issue back (run-recut.sh) so the scheduler resumes it from its PR or rescued work. A unit that a
# stop-loss recut closed has spent its rounds, so each handoff resumed it into an immediate recut: 8 passes in 4 hours for issue-1171
# on 2026-11-07. Count the round trip on the unit. The first one resumes with a refilled budget (the work the refusal promised); past
# GUARDED_RECUT_RESUME_MAX the unit goes to the arbiter instead of the next recut. Returns 0 when it ended the cycle (the caller skips the resume).
GUARDED_RECUT_RESUME_MAX="${GUARDED_RECUT_RESUME_MAX:-1}"
intake_guarded_recut_roundtrip() { # unit issue state-file episode
  local id="$1" n="$2" state_file="$3" episode="$4" count
  jqf_optional_file "$state_file" -e '.guarded == true and (.recut_refused_at // "") != ""' >/dev/null 2>&1 || return 1
  jqf -e --arg id "$id" 'any(.units[]; .id == $id and .stage == "closed"
    and ((.history // []) | map(select(.stage != "supervisor-cap-default")) | last | .stage) == "supervisor-budget-recut")' <(units_history_doc) >/dev/null || return 1
  count=$(( $(unit_field "$id" '.guarded_recut_roundtrips // 0') + 1 ))
  if (( count <= GUARDED_RECUT_RESUME_MAX )); then
    set_unit "$id" "$(hist supervisor-requeue "guarded recut refused; resumed with a refilled budget (round trip $count of $GUARDED_RECUT_RESUME_MAX)") | .guarded_recut_roundtrips = $count" || return 1
    say "guarded-recut-roundtrip unit=$id issue=#$n count=$count max=$GUARDED_RECUT_RESUME_MAX: resumed with a refilled budget"
    return 1
  fi
  set_unit "$id" ".guarded_recut_roundtrips = $count | .hold_handoff_episode = $(js "$episode")
    | .hold_handoff_wait_issues = ((.hold_handoff_wait_issues // []) | map(select(. != $n)))
    | if (.hold_handoff_wait_issues | length) == 0 and .hold_handoff_lookup_pending != true then del(.hold_handoff_wait_issues, .hold_handoff_waiting) else . end" || return 1
  to_supervisor "$id" "guarded recut loop: issue #$n was refused by recut and handed back $count times since its stop-loss recut; the scope needs an arbiter ruling, not another resume" \
    'Arbiter rescopes or splits the ticket' 'the guarded recut round-trip bound was reached' \
    "round trip $count of $GUARDED_RECUT_RESUME_MAX allowed; each resume ended in the same stop-loss recut" '["Resume the unit again at the same scope"]'
  say "guarded-recut-loop unit=$id issue=#$n count=$count max=$GUARDED_RECUT_RESUME_MAX: cycle ended, unit sent to the arbiter"
}
