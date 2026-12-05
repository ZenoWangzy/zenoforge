supervisor_arbiter_input() {
  local u="$1" cap_triage="${2:-false}" report_name report_body report_at truncated=false
  report_name="$(jqf -r '.review_report // empty' <<<"$u")"
  report_body=""
  if [[ -n "$report_name" && -s "$SUP/$report_name" ]]; then
    report_body="$(head -c 8000 "$SUP/$report_name")"
    (( $(wc -c < "$SUP/$report_name") > 8000 )) && truncated=true
  fi
  report_at="$(jqf -r '[(.history // [])[] | select(((.stage // .event // .ev // "") | test("^review"))) | .at] | last // empty' <<<"$u")"
  jqf -c --arg asof "$STAMP" --arg report "$report_name" --arg report_at "$report_at" --arg body "$report_body" \
    --argjson truncated "$truncated" --argjson cap_triage "$([[ "$cap_triage" == true ]] && echo true || echo false)" '
    {
      asOf: $asof,
      unitId: .id,
      capTriage: $cap_triage,
      unitContext: {issue: .issue, pr: .pr, branch: .branch, title: .title, task: .task, note: .note, rulings: '"$(cto_rulings_norm)"'},
      escalationReason: (
        ([(.history // [])[] | select(.stage == "supervisor-escalated" or .stage == "supervisor-review")] | last) as $e
        | {inputRef: {stage: ($e.stage // "supervisor-escalated"), id: ($e.id // null), at: ($e.at // null)},
           at: ($e.at // null), stage: ($e.stage // "supervisor-escalated"),
           reason: (([$e.result, .note] | map(select(type == "string" and test("\\S"))) | .[0]) // "MISSING: escalation reason"),
           isExplicitEscalation: true}
      ),
      unitHistory: [(.history // [])[] | {stage: (.stage // .event // .ev // ""), at, result: (.result // .note // "")}],
      reviewFindings: (if ($body | length) > 0
        then {available: true, reportAt: $report_at, reportFile: $report, report: $body, truncated: $truncated}
        else {available: false, reportFile: $report, report: "", truncated: false} end),
      ciEvidence: [(.history // [])[] | select(((.stage // .event // .ev // "") | test("^ci-")) or (.stage // .event // .ev // "") == "merge-reverted") | {stage: (.stage // .event // .ev // ""), at, result: (.result // .note // "")}],
      handoff: {worktree: .handoff_worktree, worktreeSha: .handoff_worktree_sha, rescuedRef: .handoff_start_ref, rescuedSha: .handoff_start_sha}
    }' <<<"$u"
}

supervisor_arbiter_record_verdict() {
  local id="$1" started="$2" verdict="$3" started_json verdict_json
  [[ -n "$started" ]] || return 0
  started_json="$(js "$started")"; verdict_json="$(js "$verdict")"
  set_unit "$id" "((.history // []) | to_entries) as \$events | ([\$events[] | select(.value.stage==\"supervisor-arbiter\" and .value.at==$started_json) | .key] | last // -1) as \$run | if \$run < 0 then . else .history=[\$events[] | if .key == \$run then .value + {verdict:$verdict_json} else .value end] end"
}
