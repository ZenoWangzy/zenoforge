#!/usr/bin/env bash
# Sourced by bell.sh. Uses its paths, timestamp and incident-event queue.
live_evidence_scan() {
  [[ "${BELL_LIVE_EVIDENCE_DISABLE:-0}" != 1 ]] || return 0
  local checker="$HERE/live-evidence.py" report row number pattern pin_at pin_sha raw class summary evidence
  local issue_number pr_number merge_sha age_s reason issue_open_count
  local missing_count watching_count matched_count checked_count scan_line
  local -a args=(scan --state "$A/live-evidence-state.json" --repo "$ENGINE_INCIDENT_REPO"
    --repo-dir "$ROOT" --runtime-dir "$A" --agent-home "$AGENT_HOME" --now "$now")
  [[ "$CHECK_ONLY" != 1 ]] || args+=(--check-only)
  if ! report="$(python3 "$checker" "${args[@]}" 2>&1)"; then
    if [[ "$CHECK_ONLY" == 1 ]]; then printf '%s\n' "$report" >&2
    elif declare -F scheduler_log_append >/dev/null; then scheduler_log_append "$LOG" "[$stamp] live-evidence scan failed: $report"
    else printf '[%s] live-evidence scan failed: %s\n' "$stamp" "$report" >> "$LOG"; fi
    return 0
  fi
  jq -e 'type == "object" and (.missing | type == "array") and (.open_issues | type == "array")' <<<"$report" >/dev/null 2>&1 || return 0
  missing_count="$(jq '.missing_count' <<<"$report")"
  watching_count="$(jq '.watching' <<<"$report")"
  matched_count="$(jq '.matched' <<<"$report")"
  checked_count="$(jq '.checked' <<<"$report")"
  issue_open_count="$(jq '.open_issues | length' <<<"$report")"
  scan_line="live-evidence: scan-complete checked=$checked_count matched=$matched_count missing=$missing_count watching=$watching_count issue-open=$issue_open_count"
  if [[ "$CHECK_ONLY" == 1 ]]; then
    add_event info "$scan_line" "$scan_line" "$scan_line"
  else
    if declare -F scheduler_log_append >/dev/null; then scheduler_log_append "$LOG" "[$stamp] $scan_line"
    else printf '[%s] %s\n' "$stamp" "$scan_line" >> "$LOG"; fi
  fi
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    number="$(jq -r '.number // empty' <<<"$row")"
    pattern="$(jq -r '.pattern // empty' <<<"$row")"
    pin_at="$(jq -r '.pin_at // empty' <<<"$row")"
    pin_sha="$(jq -r '.pin_sha // empty' <<<"$row")"
    [[ "$number" =~ ^[1-9][0-9]*$ && -n "$pattern" && "$pin_sha" =~ ^[0-9a-f]{12,40}$ ]] || continue
    raw="live-evidence-pr-$number"
    class="$(incident_class "$(incident_fingerprint "$raw")")"
    jq -e --arg class "$class" '(.incident_stats // {}) | has($class)' <<<"$STATE_JSON" >/dev/null 2>&1 && continue
    summary="Live evidence was missing for engine PR #$number after pin ${pin_sha:0:12}"
    evidence="engine PR #$number expected log substring: $pattern; absent from the user journal and engine logs, including scheduler.log, for 24 hours after pin at $pin_at (engine commit $pin_sha)"
    add_event high "$raw" "$summary" "$evidence"
  done < <(jq -c '.missing[]' <<<"$report")
  while IFS= read -r row; do
    [[ -n "$row" ]] || continue
    issue_number="$(jq -r '.number // empty' <<<"$row")"
    pr_number="$(jq -r '.pr // empty' <<<"$row")"
    merge_sha="$(jq -r '.merge_sha // empty' <<<"$row")"
    pin_at="$(jq -r '.pin_at // empty' <<<"$row")"
    pin_sha="$(jq -r '.pin_sha // empty' <<<"$row")"
    age_s="$(jq -r '.age_s // empty' <<<"$row")"
    reason="$(jq -r '.reason // empty' <<<"$row")"
    [[ "$issue_number" =~ ^[1-9][0-9]* && "$pr_number" =~ ^[1-9][0-9]* \
      && "$merge_sha" =~ ^[0-9a-f]{40,64}$ && "$pin_sha" =~ ^[0-9a-f]{12,40}$ \
      && "$age_s" =~ ^[0-9]+$ && -n "$reason" ]] || continue
    raw="live-issue-$issue_number-$merge_sha"
    class="$(incident_class "$(incident_fingerprint "$raw")")"
    jq -e --arg class "$class" '(.incident_stats // {}) | has($class)' <<<"$STATE_JSON" >/dev/null 2>&1 && continue
    summary="Issue #$issue_number stayed open 30 minutes after PR #$pr_number merge SHA entered live pin ${pin_sha:0:12}"
    evidence="issue #$issue_number remains OPEN; PR #$pr_number merged as $merge_sha; live pin $pin_sha at $pin_at, age=${age_s}s; close skip/fail reason: $reason"
    add_event high "$raw" "$summary" "$evidence"
  done < <(jq -c '.open_issues[]' <<<"$report")
}
