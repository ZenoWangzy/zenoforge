
migrate_legacy_delivery_lanes() {
  migrate_direct_main_units_to_pr || { say 'legacy delivery lane migration failed'; return 1; }
}
# A closed unit under an open ready-for-agent issue is skipped by intake for good, so the unit closes only after the
# issue does. A failed close parks the unit, and obsolete_close_retry tries again on each GitHub pass.
# A worker's OBSOLETE line closes the issue, so it must name something on current main: a file:line, a commit or a run.
# "No data" means unanswered, not obsolete. Three issues closed on lines that named nothing, and one was a false claim.
obsolete_evidence_gate() { # first-report-line -> 0 when the claim can be checked
  local first="$1" token
  ! grep -Eiq '(没有|无|缺).{0,24}(复测|数据|样本|测量)|no (comparable |usable )?(data|measurement|re-?measure|sample)' <<<"$first" || return 1
  ! grep -Eq 'actions/runs/[0-9]+' <<<"$first" || return 0
  while IFS= read -r token; do
    ! git -C "$ROOT" cat-file -e "refs/remotes/origin/main:${token%%:*}" 2>/dev/null || return 0
  done < <(grep -oE '[[:alnum:]_./-]+\.[[:alnum:]]+:[0-9]+' <<<"$first")
  while IFS= read -r token; do
    ! git -C "$ROOT" merge-base --is-ancestor "$token" refs/remotes/origin/main 2>/dev/null || return 0
  done < <(grep -oE '[0-9a-f]{7,40}' <<<"$first")
  return 1
}
# The report says no change was needed, so a branch holding changes when that same run ended contradicts it.
obsolete_run_changes() { # unit -> paths at this run's write-end; empty when the run recorded none
  jqf -r --arg id "$1" '.units[] | select(.id == $id) | [(.history // [])[] | select(.stage == "write-start" or .stage == "write-end")] | last
    | select(.stage == "write-end") | (.result | fromjson? // []) | join(" ")' "$UNITS"
}
obsolete_issue_close() { # issue first-report-line
  gh issue close "$1" --comment "Autopilot: no change needed on current main. $2" >/dev/null 2>&1 || return $?
  (scheduler_scope_lib gh-key-cache && gh_issue_state_invalidate "${REPO:-${ZF_REPO:-}}" "$1") || :
}
obsolete_unit_close() { # unit issue first-report-line
  local changed; changed="$(obsolete_run_changes "$1")"
  if [[ -n "$changed" ]]; then
    to_supervisor "$1" "OBSOLETE report, but this run's branch holds changes (${changed:0:200}): $3"
    say "unit $1 obsolete: refused, this run's branch holds changes, sent to review"
    return 0
  fi
  if ! obsolete_evidence_gate "$3"; then
    to_supervisor "$1" "OBSOLETE report names nothing checkable on current main: $3"
    say "unit $1 obsolete: refused by obsolete_evidence_gate, sent to review"
    return 0
  fi
  if [[ -n "$2" ]] && ! obsolete_issue_close "$2" "$3"; then
    set_unit "$1" "$(hist obsolete-close-failed "$3") | .stage=\"parked\" | .parked_reason=\"obsolete-close-failed\" | .unpark_condition=\"the issue close succeeds\""
    say "unit $1 obsolete: closing issue #$2 failed; parked for retry"
    return 0
  fi
  set_unit "$1" "$(hist obsolete "$3") | .stage=\"closed\""
  say "unit $1 obsolete: $3"
}
obsolete_close_retry() {
  local id issue first
  while IFS=$'\t' read -r id issue; do
    first="$(jqf -r --arg id "$id" '.units[] | select(.id == $id) | [(.history // [])[] | select(.stage == "obsolete-close-failed") | .result] | last // ""' "$UNITS")"
    obsolete_issue_close "$issue" "$first" || continue
    set_unit "$id" "$(hist obsolete "$first") | .stage=\"closed\" | del(.parked_reason, .unpark_condition)"
    say "unit $id obsolete: closed issue #$issue on retry"
  done < <(jqf -r '.units[] | select(.stage == "parked" and .parked_reason == "obsolete-close-failed") | [.id, .issue] | @tsv' "$UNITS")
}
# A PR-lane worker whose diff the push preflight refuses as direct-main has no other route. A worker's word moves the
# lane once; land-direct-main still refuses product paths, and an opened PR or a second report goes to the supervisor.
needs_pr_route() {
  if [[ -n "$(unit_field "$1" '.pr // empty')" || "$(unit_retries "$1" needs-direct)" != 0 ]]; then
    to_supervisor "$1" "$2"; return 0
  fi
  set_unit "$1" "$(hist needs-direct "$2") | .lane=\"pr\" | .task += ($(js "

上一轮报告改动无法直接推送（$2）：继续使用当前分支，通过 PR 车道交付。")) | .stage=\"implement-pending\""
  say "unit $1 needs direct-main -> PR lane"
}
# NEEDS-PR（直落车道判断要改产品/工作流路径）：同一单元转 PR 车道重做，不转人工。harvest 落地被拒与直落实现报告两处共用。
unit_to_pr_lane() { # unit reason-line
  local issue; issue="$(unit_field "$1" .issue)"
  set_unit "$1" "$(hist needs-pr "$2") | .lane=\"pr\" | .branch=\"agent/${issue:+issue-}${issue:-$1}\" | .task += ($(js "

上一轮在直落车道判断：$2。本轮走 PR 车道，可以改产品/工作流路径。")) | .stage=\"implement-pending\""
  say "unit $1 needs a PR -> PR lane"
}

harvest_prless_implement() { # unit report-path [local-only]
  local first issue
  first="$(grep -m1 -v '^[[:space:]]*$' "$2" 2>/dev/null)"
  issue="$(unit_field "$1" .issue)"
  local dep; dep="$(blocked_on_of "$2")"
  [[ -n "$dep" ]] && { park_blocked "$1" "$dep"; return 0; }
  case "$first" in
    OBSOLETE:*)
      [[ "${3:-false}" != true ]] || return 1
      obsolete_unit_close "$1" "$issue" "$first"; return 0 ;;
    NEEDS-PR:*)
      unit_to_pr_lane "$1" "$first"; return 0 ;;
  esac
  set_unit "$1" "$(hist delivery-lane-migrated 'direct-main retired; publish this implementation as a PR') | .lane=\"pr\""
  harvest_pr_implement "$1" "$2"
}
