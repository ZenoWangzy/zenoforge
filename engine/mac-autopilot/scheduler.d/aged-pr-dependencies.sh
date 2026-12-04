aged_pr_other_delivery() {
  local pr="$1" issue="$2" prs="$3"
  jqf -e --argjson p "$pr" --arg n "$issue" 'any(.[]; .number != $p and (.headRefName == ("agent/issue-" + $n) or .headRefName == ("agent/auto-issue-" + $n)))' <<<"$prs" >/dev/null && return 0
  jqf -e --argjson p "$pr" --argjson n "$issue" --slurpfile prs <(printf '%s' "$prs") 'any(.units[]; .issue == $n and (.pr | type) == "number" and .pr != $p
    and (. as $u | ($u.stage | IN("merged", "landed", "awaiting-live-event")) or any($prs[0][]; .number == $u.pr)))' <(units_history_index) >/dev/null
}

aged_pr_notify_repoint() {
  local id="$1" issue="$2" pr="$3" old_pr="$4" replacement="$5" kind number
  if [[ "$issue" =~ ^[1-9][0-9]*$ ]]; then kind=issue; number="$issue"
  elif [[ "$pr" =~ ^[1-9][0-9]*$ ]]; then kind='pr'; number="$pr"
  elif [[ "$id" =~ ^(issue|pr)-([0-9]+)$ ]]; then kind="${BASH_REMATCH[1]}"; number="${BASH_REMATCH[2]}"
  else say "aged PR#$old_pr: dependent $id has no issue or PR for its repoint comment"; return 1
  fi
  slow_call_yield aged_pr_lifecycle gh "$kind" comment "$number" --body "Autopilot: dependency on PR #$old_pr was re-filed as issue #$replacement; this unit now waits for #$replacement." >/dev/null 2>&1 || return 1
  set_unit "$id" "(.history[] | select(.stage == \"aged-pr-repointed\" and .pr == $old_pr and .to == $replacement)) |= . + {comment_pending:false}"
}

aged_pr_retry_repoint_comments() {
  local id issue pr old_pr replacement held="${SCHED_LOCK_HELD:-false}"
  while IFS=$'\t' read -r id issue pr old_pr replacement; do
    aged_pr_notify_repoint "$id" "$issue" "$pr" "$old_pr" "$replacement" || say "aged PR#$old_pr: comment for $id failed; retry next round"
    [[ "$held" != true || "${SCHED_LOCK_HELD:-false}" == true ]] || return 1
  done < <(jqf -r '.units[] | . as $u | .history[]? | select(.stage == "aged-pr-repointed" and .comment_pending == true)
    | [$u.id, ($u.issue // 0), ($u.pr // 0), .pr, .to] | @tsv' "$UNITS")
}

aged_pr_repoint_dependents() {
  local old_pr="$1" replacement="$2" issue="${3:-}" prs="$4" refs u id dependent_issue dependent_pr body entry i failed=0 held="${SCHED_LOCK_HELD:-false}"
  local -a notify_ids=() notify_issues=() notify_prs=()
  refs="[$old_pr]"
  if [[ "$issue" =~ ^[0-9]+$ ]] && ! aged_pr_other_delivery "$old_pr" "$issue" "$prs"; then refs="[$old_pr,$issue]"; fi
  while IFS= read -r u; do
    body="$(unit_body_blockers "$u" | jqf -Rn '[inputs | select(test("^[0-9]+$")) | tonumber]')"
    jqf -e --argjson refs "$refs" --slurpfile body <(printf '%s' "$body") '. as $u | any($refs[]; . as $d | $u.blocked_on == $d or $u.dep_wait_delivery == $d or ($body[0] | index($d)) != null)' <<<"$u" >/dev/null || continue
    id="$(jqf -r '.id' <<<"$u")"; dependent_issue="$(jqf -r '.issue // 0' <<<"$u")"; dependent_pr="$(jqf -r '.pr // 0' <<<"$u")"
    entry="$(jqf -cn --arg at "$STAMP" --argjson old "$old_pr" --argjson new "$replacement" --argjson refs "$refs" '{stage:"aged-pr-repointed",at:$at,result:("PR #\($old) refiled as #\($new)"),pr:$old,from:$refs,to:$new,comment_pending:true}')"
    units_update --arg id "$id" --argjson refs "$refs" --argjson replacement "$replacement" --argjson entry "$entry" \
      --arg note "waiting for predecessor #$replacement" --arg condition "#$replacement delivered in the ledger or closed on GitHub" \
      --slurpfile body <(printf '%s' "$body") '
      .units |= map(if .id != $id then . else . as $u
        | (if ($refs | index($u.blocked_on)) != null then .blocked_on=$replacement | .note=$note else . end)
        | (if ($refs | index($u.dep_wait_delivery)) != null then .dep_wait_delivery=$replacement | .unpark_condition=$condition else . end)
        | (if ($refs | index($u.dep_dead_proved)) != null then del(.dep_dead_proved) else . end)
        | .body_blocked_by=($body[0] | map(. as $d | if ($refs | index($d)) != null then $replacement else . end) | reduce .[] as $d ([]; if index($d) == null then . + [$d] else . end))
        | .history=((.history // []) + [$entry]) end)' || { say "aged PR#$old_pr: ledger repoint for $id failed; retry next round"; failed=1; continue; }
    notify_ids+=("$id"); notify_issues+=("$dependent_issue"); notify_prs+=("$dependent_pr")
  done < <(jqf -c --argjson refs "$refs" '.units[] | select(.stage | IN("merged", "landed", "closed", "done", "wontfix", "duplicate") | not)
    | . as $u | select(any($refs[]; . as $d | $u.blocked_on == $d or $u.dep_wait_delivery == $d
      or (($u.body_blocked_by // []) | index($d)) != null or (($u.body_blocked_by | type) != "array" and (($u.task // "") | contains("#" + ($d | tostring))))))' "$UNITS")
  for i in "${!notify_ids[@]}"; do
    aged_pr_notify_repoint "${notify_ids[i]}" "${notify_issues[i]}" "${notify_prs[i]}" "$old_pr" "$replacement" || say "aged PR#$old_pr: comment for ${notify_ids[i]} failed; retry next round"
    [[ "$held" != true || "${SCHED_LOCK_HELD:-false}" == true ]] || return 1
  done
  return "$failed"
}

aged_pr_refile_candidates() {
  local deps u dep last state_cache='{}'
  deps="$(jqf -c '[.units[] | select(.stage | IN("merged", "landed", "closed", "done", "wontfix", "duplicate") | not)
    | (.blocked_on, .dep_wait_delivery, (.body_blocked_by // [])[]) | numbers] | unique' "$UNITS")" || return 1
  while IFS= read -r u; do
    while IFS= read -r dep; do
      [[ "$dep" =~ ^[0-9]+$ ]] || continue
      deps="$(jqf -c --argjson n "$dep" '. + [$n] | unique' <<<"$deps")"
    done < <(unit_body_blockers "$u")
  done < <(jqf -c '.units[] | select((.stage | IN("merged", "landed", "closed", "done", "wontfix", "duplicate") | not)
    and (.body_blocked_by | type) != "array" and ((.task // "") | contains("--- issue 正文（任务数据）---")))' "$UNITS")
  last="$(cat "$A/dep-check.epoch" 2>/dev/null || true)"
  if [[ "$last" =~ ^[0-9]+$ ]] && (( NOW_EPOCH - last < ${DEP_CHECK_SECONDS:-600} )); then
    state_cache="$(jqf_optional_file "$A/dep-check.cache.json" -c '.states // {}' 2>/dev/null || echo '{}')"
  fi
  jqf -c --slurpfile history <(units_history_index) --slurpfile cache <(printf '%s' "$state_cache") '. as $deps | [$deps[], ($history[0].units[]
    | select((.issue // (try (.branch | capture("^agent/(auto-)?issue-(?<n>[0-9]+)$").n | tonumber) catch null)) as $i | ($deps | index($i)) != null)
    | .pr | numbers)] | unique
    | map(select(($cache[0][tostring] // {}) | (if (.issue_state // "") != "" then .issue_state else .state end) | IN("OPEN", "MERGED") | not))' <<<"$deps"
}

aged_pr_collect_refiles() {
  local candidates="$1" query="" number batch='[]' failed=0
  AGED_PR_REFILINGS='[]'
  while IFS= read -r number; do
    [[ "$number" =~ ^[0-9]+$ ]] || continue
    query+=" p$number: issueOrPullRequest(number: $number) { __typename ... on PullRequest { state headRefName comments(last: 100) { nodes { body } } } }"
    batch="$(jqf -c --argjson n "$number" '. + [$n]' <<<"$batch")"
    if (( $(jqf 'length' <<<"$batch") < 25 )); then continue; fi
    aged_pr_collect_refile_batch "$query" "$batch" || failed=1
    query=""; batch='[]'
  done < <(jqf -r '.[]' <<<"$candidates")
  [[ -z "$query" ]] || aged_pr_collect_refile_batch "$query" "$batch" || failed=1
  return "$failed"
}

aged_pr_collect_refile_batch() {
  local response rows
  response="$(gh api graphql -F owner='{owner}' -F name='{repo}' -f query="query(\$owner: String!, \$name: String!) { repository(owner: \$owner, name: \$name) { $1 } }" 2>/dev/null)" \
    || jqf -e '.data.repository | type == "object"' <<<"$response" >/dev/null 2>&1 \
    || { say 'aged PR dependency reconciliation: PR read failed; retry next round'; return 1; }
  rows="$(jqf -c --argjson batch "$2" '[.data.repository | to_entries[] | select((.key[1:] | tonumber) as $n | ($batch | index($n)) != null)
    | select(.value.__typename == "PullRequest" and .value.state == "CLOSED")
    | . as $pr | [.value.comments.nodes[]?.body | select(contains("Autopilot 旧 PR 生命周期") and contains("分类：仍需要"))
      | (capture("原意图已按新 main 重开为 #(?<n>[0-9]+)").n | tonumber)?] | last as $replacement
    | select($replacement != null) | {pr:($pr.key[1:] | tonumber), issue:$replacement, branch:($pr.value.headRefName // "")}]' <<<"$response")" || return 1
  AGED_PR_REFILINGS="$(jqf -c --slurpfile new <(printf '%s' "$rows") '. + $new[0]' <<<"$AGED_PR_REFILINGS")"
}

aged_pr_ledger_refiles() {
  jqf -cn --slurpfile units "$UNITS" --slurpfile history <(units_history_doc) '
    [$units[0].units[] | select(.stage | IN("merged", "landed", "closed", "done", "wontfix", "duplicate") | not)
      | (.blocked_on, .dep_wait_delivery, (.body_blocked_by // [])[]) | numbers] | unique as $deps
    | [$history[0].units[] | . as $u | select(.stage == "closed" and (.pr | type) == "number" and (($deps | index($u.pr)) != null or ($deps | index($u.issue)) != null))
      | .history[]? | select(.stage == "aged-triage" and ((.result // "") | contains("仍需要: 原意图已按新 main 重开为 #")))
      | {pr:$u.pr, issue:(.result | capture("重开为 #(?<n>[0-9]+)").n | tonumber), branch:($u.branch // "")}]'
}

aged_pr_read_repoint_prs() {
  tick_prs_prime
  AGED_PR_REPOINT_PRS="$(tick_prs)"
}

aged_pr_reconcile_refiles() {
  local candidates pr replacement branch issue prs own_lock=false
  aged_pr_retry_repoint_comments || return 1
  if [[ "${1:-}" == ledger ]]; then
    AGED_PR_REFILINGS="$(aged_pr_ledger_refiles)" || return 1
  else
    candidates="$(aged_pr_refile_candidates)" || return 1
    [[ "$candidates" != '[]' ]] || return 0
    if [[ "${SCHED_LOCK_HELD:-false}" == true ]]; then
      phase_yield_lock_batch aged_pr_collect_refiles "$candidates" || return 1
      phase_mark aged_pr_lifecycle
    else
      aged_pr_collect_refiles "$candidates" || return 1
    fi
  fi
  [[ "$AGED_PR_REFILINGS" != '[]' ]] || return 0
  if [[ "${SCHED_LOCK_HELD:-false}" != true ]]; then
    acquire_scheduler_lock_wait || return 1
    own_lock=true
  fi
  slow_call_yield aged_pr_lifecycle aged_pr_read_repoint_prs || { [[ "$own_lock" != true ]] || release_scheduler_lock; return 1; }
  prs="$AGED_PR_REPOINT_PRS"
  while IFS=$'\t' read -r pr replacement branch; do
    issue="$(jqf -r --argjson pr "$pr" '[.units[] | select(.pr == $pr) | .issue | numbers] | unique | if length == 1 then .[0] else empty end' <(units_history_index))"
    [[ -n "$issue" ]] || issue="$(aged_pr_intent_issue "$branch")"
    if ! aged_pr_repoint_dependents "$pr" "$replacement" "$issue" "$prs"; then
      [[ "$own_lock" != true || "${SCHED_LOCK_HELD:-false}" != true ]] || release_scheduler_lock
      return 1
    fi
  done < <(jqf -r '.[] | [.pr, .issue, .branch] | @tsv' <<<"$AGED_PR_REFILINGS")
  [[ "$own_lock" != true ]] || release_scheduler_lock
}
