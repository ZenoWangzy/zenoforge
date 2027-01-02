#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
p=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
t="$TMPDIR/hf-live-age"
mkdir -p "$t/bin" "$t/state" "$t/agent"

cat > "$t/bin/gh" <<'SH'
#!/usr/bin/env bash
[[ -z ${GH_TOKEN+x} ]]
if [[ $1 == pr && $2 == list ]]; then
  printf '%s\n' "${HF_OPEN_PR_JSON:-[]}"
  exit 0
fi
[[ $1 == pr && $2 == view ]]
printf '%s\n' "$3" >> "$GH_CALL_LOG"
IFS=, read -r -a failed_prs <<< "${HF_FAIL_PRS:-}"
for failed_pr in "${failed_prs[@]}"; do
  [[ $failed_pr == "$3" ]] && exit 1
done
case "$3" in
  900) printf '%s\n' '{"state":"CLOSED","mergedAt":"2026-01-01T01:00:00Z"}' ;;
  901) printf '%s\n' '{"state":"CLOSED","mergedAt":"2026-01-01T02:00:00Z"}' ;;
  902) printf '%s\n' '{"state":"CLOSED","mergedAt":"2026-01-01T03:00:00Z"}' ;;
  3001) printf '%s\n' '{"state":"CLOSED","mergedAt":"2026-01-01T00:30:00Z"}' ;;
  101|202) printf '%s\n' '{"state":"OPEN","mergedAt":null}' ;;
  303) printf '%s\n' '{"state":"CLOSED","mergedAt":null}' ;;
  4100) printf '%s\n' '{"state":"CLOSED","mergedAt":null}' ;;
  4040) printf '%s\n' '{"state":"CLOSED","mergedAt":null}' ;;
  100[1-9]|101[0-9]|102[0-5]|20[0-2][0-9]|3001|3102|3301|3302|8000) printf '%s\n' '{"state":"OPEN","mergedAt":null}' ;;
  *) exit 1 ;;
esac
SH
chmod +x "$t/bin/gh"

FAILED=0
assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ $expected == "$actual" ]]; then
    printf 'ok - %s\n' "$desc"
  else
    printf 'not ok - %s (expected [%s], got [%s])\n' "$desc" "$expected" "$actual"
    FAILED=1
  fi
}
assert_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if [[ $haystack == *"$needle"* ]]; then
    printf 'ok - %s\n' "$desc"
  else
    printf 'not ok - %s (expected to find [%s])\n' "$desc" "$needle"
    FAILED=1
  fi
}
assert_not_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if [[ $haystack != *"$needle"* ]]; then
    printf 'ok - %s\n' "$desc"
  else
    printf 'not ok - %s (unexpectedly found [%s])\n' "$desc" "$needle"
    FAILED=1
  fi
}

ledger="$t/state/ledger.tsv"
row() { printf '%s\t%s\tengine\tfile.py\tbase\tfix\n' "$1" "$2" >> "$ledger"; }
events="$t/agent/hotfix-live.jsonl"
event() { jq -cn --argjson pr "$1" --arg at "$2" '{kind:"hotfix-live",pr:$pr,at:$at}' >> "$events"; }
event 900 2026-01-01T00:00:00Z
event 901 2026-01-01T00:00:00Z
event 902 2026-01-01T00:00:00Z
event 101 2026-01-01T06:30:00Z
row 2026-01-01T02:00:00Z pr202
row 2026-01-01T02:10:00Z pr202-on-main
row 2026-01-01T02:20:00Z pr202-stage
row 2026-01-01T01:00:00Z pr303
row 2026-01-01T01:10:00Z pr303-on-main
row 2026-01-01T00:30:00Z pr4040
printf '303\tOPEN\t-\t-\n900\tOPEN\t-\t-\n901\tOPEN\t-\t-\n902\tOPEN\t-\t-\n' > "$t/state/pr-cache.tsv"

queue="$t/queue.tsv"
printf 'existing\n' > "$queue"
gh_calls="$t/gh.calls"
: > "$gh_calls"
rc=0
output=$(PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$gh_calls" HF_OPEN_PR_JSON='[{"number":101},{"number":202}]' AGENT_HOME="$t/agent" ZF_HOTFIX_STATE="$t/state" HF_NOW=1767261600 \
  HF_LIVE_QUEUE_FILE="$queue" bash "$p/hf-live-age.sh") || rc=$?
[[ $rc == 1 ]]
[[ $output == *'warning=180 min'* && $output == *'escalation=360 min'* ]]
[[ $output == *'ALERT PR #101 age=210 min (3h30m); ledger_rows=1'* ]]
[[ $output != *'queue-first PR #101'* ]]
[[ $output == *'ALERT PR #202 age=480 min (8h00m); ledger_rows=3'* ]]
[[ $output == *'SUGGEST queue-first PR #202 age=480 min (8h00m); ledger_rows=3'* ]]
[[ $output == *'ALERT PR #303 age=540 min (9h00m); ledger_rows=2'* ]]
[[ $output == *'SUGGEST retire PR #303 age=540 min (9h00m); ledger_rows=2'* ]]
[[ $output != *'ALERT PR #900'* ]]
[[ $(cat "$queue") == existing ]]
assert_contains 'alert output carries a stable episode start' "$output" 'started_at=2026-01-01T02:00:00Z'
assert_eq 'cached open and uncached ledger PRs are viewed within the round limit' $'101\n202\n303\n900\n901\n902\n4040' "$(cat "$gh_calls")"

: > "$gh_calls"
rc=0
output=$(PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$gh_calls" HF_OPEN_PR_JSON='[{"number":101},{"number":202}]' AGENT_HOME="$t/agent" ZF_HOTFIX_STATE="$t/state" HF_NOW=1767261600 \
  HF_LIVE_QUEUE_FILE="$queue" bash "$p/hf-live-age.sh") || rc=$?
assert_eq 'cached merged durations leave only open PRs to read' $'101\n202' "$(cat "$gh_calls")"

limit_state="$t/limit-state"
mkdir -p "$limit_state"
limit_ledger="$limit_state/ledger.tsv"
limit_open='['
for i in {1..25}; do
  pr=$((2000 + i))
  printf '2026-01-01T00:00:00Z\tpr%s\tengine\tfile.py\tbase\tfix\n' "$pr" >> "$limit_ledger"
  [[ $i == 1 ]] || limit_open+=','
  limit_open+="{\"number\":$pr}"
done
limit_open+=']'
limit_calls="$t/limit.calls"
: > "$limit_calls"
rc=0
PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$limit_calls" HF_OPEN_PR_JSON="$limit_open" ZF_HOTFIX_STATE="$limit_state" HF_NOW=1767261600 \
  HF_LIVE_MAX_PR_READS=3 HF_LIVE_WARN_MIN=1000 bash "$p/hf-live-age.sh" >/dev/null 2>&1 || rc=$?
assert_eq 'per-round PR read limit is honored' 3 "$(wc -l < "$limit_calls" | tr -d '[:space:]')"
: > "$limit_calls"
rc=0
PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$limit_calls" HF_OPEN_PR_JSON="$limit_open" ZF_HOTFIX_STATE="$limit_state" HF_NOW=1767261600 \
  HF_LIVE_MAX_PR_READS=3 HF_LIVE_WARN_MIN=1000 bash "$p/hf-live-age.sh" >/dev/null 2>&1 || rc=$?
assert_eq 'bounded reads rotate to later PRs' $'2004\n2005\n2006' "$(cat "$limit_calls")"
for i in {26..28}; do
  pr=$((2000 + i))
  printf '2026-01-01T00:00:00Z\tpr%s\tengine\tfile.py\tbase\tfix\n' "$pr" >> "$limit_ledger"
  limit_open=${limit_open%]}
  limit_open+=",{\"number\":$pr}]"
done
: > "$limit_calls"
rc=0
PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$limit_calls" HF_OPEN_PR_JSON="$limit_open" ZF_HOTFIX_STATE="$limit_state" HF_NOW=1767261600 \
  HF_LIVE_MAX_PR_READS=3 HF_LIVE_WARN_MIN=1000 bash "$p/hf-live-age.sh" >/dev/null 2>&1 || rc=$?
assert_eq 'new PRs do not preempt the current bounded read pass' $'2007\n2008\n2009' "$(cat "$limit_calls")"

history_state="$t/history-state"
mkdir -p "$history_state"
printf '2026-01-01T00:00:00Z\tpr8000\tengine\tfile.py\tbase\tfix\n' > "$history_state/ledger.tsv"
for i in {1..1200}; do
  pr=$((5000 + i))
  if (( i <= 200 )); then duration=50000; else duration=$((i - 200)); fi
  printf '%s\tMERGED\t%s\t%s\n' "$pr" "$duration" "$((1767000000 + i))" >> "$history_state/pr-cache.tsv"
done
history_calls="$t/history.calls"
: > "$history_calls"
rc=0
history_output=$(PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$history_calls" HF_OPEN_PR_JSON='[{"number":8000}]' ZF_HOTFIX_STATE="$history_state" HF_NOW=1767261600 HF_LIVE_MAX_PR_READS=1 bash "$p/hf-live-age.sh" 2>&1) || rc=$?
assert_eq 'p90 uses the bounded recent merged sample' 0 "$rc"
assert_contains 'recent merged sample excludes older outliers' "$history_output" 'warning=900 min'
assert_contains 'p90 source names its bounded sample' "$history_output" 'latest 1000 merged live-to-merge durations'
assert_eq 'merged cache stays bounded plus current open PR state' 1001 "$(wc -l < "$history_state/pr-cache.tsv" | tr -d '[:space:]')"

baseline_state="$t/baseline-state"
mkdir -p "$baseline_state"
printf '2026-01-01T00:00:00Z\tpr3001\tengine\tfile.py\tbase\tfix\n' > "$baseline_state/ledger.tsv"
baseline_calls="$t/baseline.calls"
: > "$baseline_calls"
rc=0
baseline_output=$(env -u HF_LIVE_WARN_MIN -u HF_LIVE_ESCALATE_MIN PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$baseline_calls" HF_OPEN_PR_JSON='[]' ZF_HOTFIX_STATE="$baseline_state" HF_NOW=1767261600 bash "$p/hf-live-age.sh" 2>&1) || rc=$?
assert_eq 'uncached merged ledger PR forms a baseline successfully' 0 "$rc"
assert_contains 'fresh cache computes its warning from the merged ledger PR' "$baseline_output" 'warning=30 min'
assert_eq 'uncached merged ledger PR is read once' 3001 "$(cat "$baseline_calls")"
assert_contains 'merged ledger PR is cached' "$(cat "$baseline_state/pr-cache.tsv")" $'3001\tMERGED\t30'
: > "$baseline_calls"
rc=0
env -u HF_LIVE_WARN_MIN -u HF_LIVE_ESCALATE_MIN PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$baseline_calls" HF_OPEN_PR_JSON='[]' ZF_HOTFIX_STATE="$baseline_state" HF_NOW=1767261600 bash "$p/hf-live-age.sh" >/dev/null 2>&1 || rc=$?
assert_eq 'cached merged ledger PR leaves the baseline available' 0 "$rc"
assert_eq 'cached merged PR is never queried again' '' "$(cat "$baseline_calls")"

partial_state="$t/partial-state"
mkdir -p "$partial_state"
printf '2026-01-01T00:00:00Z\tpr3101\tengine\tfile.py\tbase\tfix\n2026-01-01T00:00:00Z\tpr3102\tengine\tfile.py\tbase\tfix\n' > "$partial_state/ledger.tsv"
printf '3101\tOPEN\t-\t-\n' > "$partial_state/pr-cache.tsv"
partial_calls="$t/partial.calls"
: > "$partial_calls"
rc=0
partial_output=$(PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$partial_calls" HF_FAIL_PRS=3101 HF_OPEN_PR_JSON='[{"number":3102}]' ZF_HOTFIX_STATE="$partial_state" HF_NOW=1767261600 HF_LIVE_WARN_MIN=30 bash "$p/hf-live-age.sh" 2>&1) || rc=$?
assert_eq 'one failed PR does not fail successful PR alerts' 1 "$rc"
assert_contains 'failed PR is logged and skipped' "$partial_output" 'hf-live-age: cannot read PR #3101'
assert_contains 'successful PR still alerts' "$partial_output" 'ALERT PR #3102'
assert_contains 'successful PR still receives its suggestion' "$partial_output" 'SUGGEST queue-first PR #3102'

future_state="$t/future-state"
mkdir -p "$future_state"
printf '2026-01-01T11:00:00Z\tpr1003\tengine\tfile.py\tbase\tfix\n2026-01-01T09:00:00Z\tpr1004\tengine\tfile.py\tbase\tfix\n' > "$future_state/ledger.tsv"
future_calls="$t/future.calls"
: > "$future_calls"
rc=0
future_output=$(PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$future_calls" HF_OPEN_PR_JSON='[{"number":1003},{"number":1004}]' ZF_HOTFIX_STATE="$future_state" HF_NOW=1767261600 HF_LIVE_WARN_MIN=30 bash "$p/hf-live-age.sh" 2>&1) || rc=$?
assert_eq 'future row does not stop the remaining PR checks' 1 "$rc"
assert_contains 'future timestamp is reported and skipped' "$future_output" 'hf-live-age: PR #1003 has a future live timestamp; skipping'
assert_not_contains 'future PR does not produce an age alert' "$future_output" 'ALERT PR #1003'
assert_contains 'valid PR still produces an age alert' "$future_output" 'ALERT PR #1004'
assert_eq 'future PR is skipped while valid PR is read' 1004 "$(cat "$future_calls")"
assert_eq 'cursor advances after the future PR is skipped' $'1004\t1004' "$(cat "$future_state/read-cursor")"
assert_contains 'cache is written for the valid PR' "$(cat "$future_state/pr-cache.tsv")" $'1004\tOPEN\t-\t-'

closed_state="$t/closed-state"
mkdir -p "$closed_state"
printf '2026-01-01T00:00:00Z\tpr4100\tengine\tfile.py\tbase\tfix\n' > "$closed_state/ledger.tsv"
printf '4100\tOPEN\t-\t-\n' > "$closed_state/pr-cache.tsv"
closed_calls="$t/closed.calls"
: > "$closed_calls"
rc=0
closed_output=$(PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$closed_calls" HF_OPEN_PR_JSON='[]' ZF_HOTFIX_STATE="$closed_state" HF_NOW=1767261600 HF_LIVE_WARN_MIN=30 bash "$p/hf-live-age.sh" 2>&1) || rc=$?
assert_eq 'closed PR is reported after its first state read' 1 "$rc"
assert_contains 'closed PR gets retirement suggestion on first read' "$closed_output" 'SUGGEST retire PR #4100'
: > "$closed_calls"
rc=0
closed_output=$(PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$closed_calls" HF_OPEN_PR_JSON='[]' ZF_HOTFIX_STATE="$closed_state" HF_NOW=1767261600 HF_LIVE_WARN_MIN=30 bash "$p/hf-live-age.sh" 2>&1) || rc=$?
assert_eq 'cached closed PR remains reportable without another GitHub read' 1 "$rc"
assert_contains 'closed PR keeps its retirement suggestion' "$closed_output" 'SUGGEST retire PR #4100'
assert_eq 'cached closed PR is not read again' '' "$(cat "$closed_calls")"

closed_history_state="$t/closed-history-state"
mkdir -p "$closed_history_state"
closed_history_ledger="$closed_history_state/ledger.tsv"
closed_history_cache="$closed_history_state/pr-cache.tsv"
for i in {1..1001}; do
  pr=$((5000 + i))
  printf '2026-01-01T00:00:00Z\tpr%s\tengine\tfile.py\tbase\tfix\n' "$pr" >> "$closed_history_ledger"
  printf '%s\tCLOSED\t-\t-\n' "$pr" >> "$closed_history_cache"
done
rc=0
PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$closed_calls" HF_OPEN_PR_JSON='[]' ZF_HOTFIX_STATE="$closed_history_state" HF_NOW=1767261600 HF_LIVE_WARN_MIN=100000 bash "$p/hf-live-age.sh" >/dev/null 2>&1 || rc=$?
assert_eq 'closed-state cache is bounded' 0 "$rc"
assert_eq 'closed-state history keeps at most 1000 rows' 1000 "$(wc -l < "$closed_history_cache" | tr -d '[:space:]')"
assert_not_contains 'closed-state cache evicts its oldest PR' "$(cat "$closed_history_cache")" $'5001\tCLOSED'
assert_contains 'closed-state cache retains its newest PR' "$(cat "$closed_history_cache")" $'6001\tCLOSED'

all_failed_state="$t/all-failed-state"
mkdir -p "$all_failed_state"
printf '2026-01-01T00:00:00Z\tpr3301\tengine\tfile.py\tbase\tfix\n2026-01-01T00:00:00Z\tpr3302\tengine\tfile.py\tbase\tfix\n' > "$all_failed_state/ledger.tsv"
printf '3301\tOPEN\t-\t-\n3302\tOPEN\t-\t-\n' > "$all_failed_state/pr-cache.tsv"
all_failed_calls="$t/all-failed.calls"
: > "$all_failed_calls"
rc=0
all_failed_output=$(PATH="$t/bin:$PATH" GH_TOKEN=fixture GH_CALL_LOG="$all_failed_calls" HF_FAIL_PRS=3301,3302 HF_OPEN_PR_JSON='[]' ZF_HOTFIX_STATE="$all_failed_state" HF_NOW=1767261600 HF_LIVE_WARN_MIN=30 bash "$p/hf-live-age.sh" 2>&1) || rc=$?
assert_eq 'all failed PR reads remain an error' 2 "$rc"
assert_contains 'all failed PRs are logged' "$all_failed_output" 'hf-live-age: cannot read PR #3301'
assert_contains 'second failed PR is logged too' "$all_failed_output" 'hf-live-age: cannot read PR #3302'

(( FAILED == 0 ))
printf 'hf-live-age.test.sh: historical p90, merged-baseline backfill, bounded reads, future-row isolation, and partial-read alerts PASS\n'
