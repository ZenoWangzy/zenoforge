#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/mac-autopilot/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$script_dir/mac-autopilot/review-contract.sh"
source "$script_dir/mac-autopilot/scheduler.d/reports.sh"
source "$script_dir/night/owner-report-render.sh"
tmp="$(mktemp -d)"
trap 'rm -rf -- "$tmp" "$test_env_root"' EXIT

fail() { printf 'not ok - %s\n' "$1" >&2; exit 1; }
ok() { printf 'ok - %s\n' "$1"; }
write_flag() {
  jq -cn --arg at "$1" --arg entry "$2" --arg reason "$3" \
    '{at:$at,unit:"fixture",report:"fixture.md",entry:$entry,reason:$reason}'
}
write_report() {
  local entry="$2" reason="$3"
  {
    printf '%s\n' '```review-findings'
    jq -cn --arg entry "$entry" --arg reason "$reason" \
      '{findings:[],dispositions:[],decision_log_flags:[{entry:$entry,reason:$reason}]}'
    printf '%s\n' '```'
  } >"$1"
}
capture_owner_report() {
  local rendered
  rendered="$(maintainer_health_mail_build_html '{}' 'plain report' "$AGENT_HOME" "$now")"
  owner_report_html="$(jq -r '.html' <<<"$rendered")"
  owner_report_attachment="$(jq -r '.attachments[0].content' <<<"$rendered")"
}

AGENT_HOME="$tmp/agent"
SUP="$AGENT_HOME/checkout/.scratch-supervisor"
STAMP=2026-12-03T00:00:00Z
now=2026-12-03T00:00:00Z
ledger="$SUP/decision-log-flags.jsonl"
mkdir -p "$SUP"
write_flag 2025-12-02T23:59:59Z 'Expired flag' 'expired evidence' >"$ledger"
write_flag 2025-12-03T00:00:00Z 'Cutoff flag' 'cutoff evidence' >>"$ledger"
write_flag 2026-12-02T23:59:59Z 'Recent flag' 'recent evidence' >>"$ledger"

capture_owner_report
[[ "$owner_report_html" == *'决策日志复核（2 条）'* ]] || fail 'the report did not render only the two retained decision flags'
[[ "$owner_report_html" == *'Cutoff flag'* && "$owner_report_html" == *'Recent flag'* ]] || fail 'the cutoff or recent flag was absent from the report'
[[ "$owner_report_html" != *'Expired flag'* && "$owner_report_attachment" != *'Expired flag'* ]] || fail 'the expired flag appeared in the report or attachment'
[[ "$owner_report_attachment" == $'第1条\n记录：Cutoff flag\n原因：cutoff evidence\n\n第2条\n记录：Recent flag\n原因：recent evidence' ]] \
  || fail 'the attachment did not preserve the cutoff and recent flags in order'
ok 'the renderer excludes expired flags and keeps the exact cutoff in the attachment'

write_report "$tmp/review.md" 'New flag' 'new evidence'
review_decision_log_flags_append "$tmp/review.md" issue-2412 "$now" || fail 'the decision flag append did not prune and write'
[[ "$(jq -sr '[.[].entry] | join("|")' "$ledger")" == 'Cutoff flag|Recent flag|New flag' ]] \
  || fail 'pruning did not remove only the expired row or preserve the retained order'
jq -e -s 'all(.[]; (keys|sort)==["at","entry","reason","report","unit"] and all(.[]; type=="string"))' "$ledger" >/dev/null \
  || fail 'the retained rows changed the decision-log flag schema'
capture_owner_report
[[ "$owner_report_html" == *'决策日志复核（3 条）'* && "$owner_report_html" != *'Expired flag'* ]] \
  || fail 'the post-prune report did not show exactly the retained flags'
[[ "$owner_report_attachment" == *'Cutoff flag'* && "$owner_report_attachment" == *'Recent flag'* && "$owner_report_attachment" == *'New flag'* ]] \
  || fail 'the post-prune attachment omitted a retained flag'
ok 'pruning preserves the JSONL schema and retains the exact cutoff row'

write_flag 2025-12-02T23:59:59Z 'Expired during concurrency' 'expired evidence' >>"$ledger"
pids=()
for n in {1..8}; do
  write_report "$tmp/concurrent-$n.md" "Concurrent flag $n" "concurrent evidence $n"
  bash -c '
    source "$1"
    source "$2"
    SUP="$3"
    STAMP="$4"
    review_decision_log_flags_append "$5" "$6" "$7"
  ' bash "$script_dir/mac-autopilot/scheduler.d/reports.sh" "$script_dir/mac-autopilot/review-contract.sh" \
    "$SUP" "$now" "$tmp/concurrent-$n.md" "unit-$n" "$now" &
  pids+=("$!")
done
for pid in "${pids[@]}"; do wait "$pid" || fail 'a concurrent decision flag append failed'; done
[[ "$(jq -sr '[.[].entry | select(startswith("Concurrent flag "))] | length' "$ledger")" == 8 ]] \
  || fail 'a concurrent decision flag append was lost while pruning'
[[ "$(jq -sr '[.[].entry] | .[0:3] | join("|")' "$ledger")" == 'Cutoff flag|Recent flag|New flag' ]] \
  || fail 'concurrent pruning reordered pre-existing retained rows'
[[ "$(jq -sr '[.[].entry] | any(contains("Expired during concurrency"))' "$ledger")" == false ]] \
  || fail 'the concurrent prune retained an expired flag'
for n in {1..8}; do
  jq -s -e --arg entry "Concurrent flag $n" 'any(.[]; .entry==$entry)' "$ledger" >/dev/null \
    || fail "the concurrent append for flag $n was lost"
done
ok 'concurrent appends survive pruning without reordering retained rows'
