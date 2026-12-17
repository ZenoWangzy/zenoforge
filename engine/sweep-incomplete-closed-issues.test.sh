#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

test_root="$test_env_root/closed-integrity"
repo_name=example-maintainer/example-repo
mkdir -p "$test_root/bin"
recent_closed_at="$(date -u -d '1 day ago' +%Y-%m-%dT%H:%M:%SZ)"
old_closed_at="$(date -u -d '8 days ago' +%Y-%m-%dT%H:%M:%SZ)"
jq -n --arg recent "$recent_closed_at" --arg old "$old_closed_at" --arg repo "$repo_name" '
[
  {number:3823, state:"CLOSED", stateReason:"COMPLETED", body:"## Acceptance criteria\n- [ ] Test: environment park is released after a new engine version.\n- [ ] Test: same-head requeue spends the repair budget.\n- [ ] Test: equal pending units dispatch oldest first.", closedAt:$recent, comments:[]},
  {number:1007, state:"CLOSED", body:"## Change\nSwitch release runner configuration.", closedAt:$recent, comments:[{body:"Done by #456"}]},
  {number:710003, state:"CLOSED", stateReason:null, body:"## Acceptance\n- [x] Work is complete.", closedAt:$recent, comments:[]},
  {number:710004, state:"CLOSED", stateReason:"COMPLETED", body:"## Acceptance\n- [ ] Keep remaining work attached.", closedAt:$recent, comments:[{body:"Follow-up: #700099"}]},
  {number:710005, state:"CLOSED", stateReason:"COMPLETED", body:"## Acceptance\n- [ ] Keep linked work attached.", closedAt:$recent, comments:[{body:"Follow-up: #700100"}]},
  {number:710006, state:"CLOSED", stateReason:"COMPLETED", body:"## Acceptance\n- [ ] This issue closed more than seven days ago.", closedAt:$old, comments:[]},
  {number:710007, state:"CLOSED", stateReason:"COMPLETED", body:"## Change\nCarry remaining work.", closedAt:$recent, comments:[{body:"Follow-up: #700101"}]},
  {number:710008, state:"CLOSED", stateReason:"COMPLETED", body:"## Change\nCarry remaining work.", closedAt:$recent, comments:[{body:"Follow-up: #700102"}]},
  {number:710009, state:"CLOSED", stateReason:"NOT_PLANNED", body:"## Acceptance\n- [ ] The rejected work is not planned.", closedAt:$recent, comments:[]},
  {number:710010, state:"CLOSED", stateReason:"DUPLICATE", body:"## Acceptance\n- [ ] The duplicate points to its source.", closedAt:$recent, comments:[]},
  {number:710011, state:"CLOSED", body:"## Acceptance\n- [ ] A close with no reason is eligible.", closedAt:$recent, comments:[]}
]' > "$test_root/closed.json"
cat > "$test_root/bin/gh" <<'CLOSED_INTEGRITY_GH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1 ${2:-}" == "issue list" && "$*" == *"--state closed"* ]]; then
  printf '%s\n' "$*" >> "$FAKE_GH_LOG"
  if [[ "${FAKE_GH_RATE_LIMIT:-0}" == 1 ]]; then
    echo "HTTP ${FAKE_GH_RATE_LIMIT_STATUS:-429}: API rate limit exceeded" >&2
    exit 1
  fi
  if [[ -n "${FAKE_GH_RATE_LIMIT_DAY:-}" && "$*" == *"--search closed:$FAKE_GH_RATE_LIMIT_DAY"* ]]; then
    echo 'HTTP 403: API rate limit exceeded' >&2
    exit 1
  fi
  if [[ -n "${FAKE_SATURATED_MINUTE:-}" && "$*" == *"closed:>=$FAKE_SATURATED_MINUTE closed:<$FAKE_SATURATED_MINUTE_END"* ]]; then
    cat "$FAKE_SATURATED_MINUTE_ISSUES"
  elif [[ -n "${FAKE_SATURATED_HOUR:-}" && "$*" == *"closed:>=$FAKE_SATURATED_HOUR closed:<$FAKE_SATURATED_HOUR_END"* ]]; then
    cat "$FAKE_SATURATED_HOUR_ISSUES"
  elif [[ "${FAKE_DAILY_ISSUES_BY_DAY:-0}" == 1 && "$*" == *'--search closed:'* && "$*" != *'--search closed:>='* ]]; then
    if [[ "$*" == *"--search closed:$FAKE_DAILY_TARGET_DAY"* ]]; then
      cat "$FAKE_DAILY_TARGET_ISSUES"
    else
      cat "$FAKE_DAILY_EMPTY_ISSUES"
    fi
  elif [[ -n "${FAKE_DAILY_ISSUES_ALL:-}" && "$*" == *'--search closed:'* && "$*" != *'--search closed:>='* ]]; then
    cat "$FAKE_DAILY_ISSUES_ALL"
  elif [[ -n "${FAKE_HOURLY_ISSUES:-}" && "$*" == *'closed:>='*T* ]]; then
    cat "$FAKE_HOURLY_ISSUES"
  elif [[ -n "${FAKE_DAILY_ISSUES:-}" && "$*" == *"closed:$FAKE_SATURATED_DAY"* ]]; then
    cat "$FAKE_DAILY_ISSUES"
  else
    cat "$FAKE_CLOSED_ISSUES"
  fi
  exit 0
fi
if [[ "$1 ${2:-}" == "issue view" ]]; then
  issue="$3"
  printf '%s\n' "$*" >> "$FAKE_GH_LOG"
  if [[ "$issue" == 700102 && -n "${FAKE_GH_VIEW_READY_FILE:-}" ]]; then
    : > "$FAKE_GH_VIEW_READY_FILE"
    for attempt in {1..200}; do
      [[ -e "$FAKE_GH_VIEW_BARRIER" ]] && break
      sleep 0.05
    done
    [[ -e "$FAKE_GH_VIEW_BARRIER" ]] || exit 1
  fi
  if [[ "$*" == *"number,state,body,closedAt,comments"* ]]; then
    jq -c --argjson issue "$issue" '.[] | select(.number == $issue)' "$FAKE_CLOSED_ISSUES"
    exit 0
  fi
  case "$issue" in
    700099|700100|700101) printf 'OPEN\n' ;;
    *) printf 'CLOSED\n' ;;
  esac
  exit 0
fi
if [[ "$1 ${2:-}" == "issue comment" || "$1 ${2:-}" == "issue reopen" ]]; then
  gh_operation="$1 ${2:-}"
  printf '%s\n' "$*" >> "$FAKE_GH_LOG"
  if [[ "$gh_operation" == "issue comment" ]]; then
    comment_number="${3:-}"
    comment_body=''
    while (($#)); do
      if [[ "$1" == --body ]]; then
        comment_body="${2:-}"
        shift 2
      else
        shift
      fi
    done
    if [[ -n "${FAKE_GH_COMMENT_FAIL_ONCE_FILE:-}" && ! -e "$FAKE_GH_COMMENT_FAIL_ONCE_FILE" ]]; then
      : > "$FAKE_GH_COMMENT_FAIL_ONCE_FILE"
      echo 'HTTP 500: comment write failed' >&2
      exit 1
    fi
    if [[ -n "${FAKE_GH_COMMENT_SUCCESS_LOG:-}" ]]; then
      jq -cn --argjson number "$comment_number" --arg body "$comment_body" '{number:$number,body:$body}' \
        >> "$FAKE_GH_COMMENT_SUCCESS_LOG"
    fi
  fi
  if [[ "$gh_operation" == "issue reopen" && -n "${FAKE_GH_REOPEN_BARRIER:-}" ]]; then
    for attempt in {1..200}; do
      [[ -e "$FAKE_GH_REOPEN_BARRIER" ]] && break
      sleep 0.05
    done
    [[ -e "$FAKE_GH_REOPEN_BARRIER" ]] || exit 1
  fi
  exit 0
fi
printf 'unexpected fake gh invocation: %s\n' "$*" >&2
exit 1
CLOSED_INTEGRITY_GH
chmod +x "$test_root/bin/gh"
stale_log="$test_root/agent/logs/incomplete-closure-reopens/2000-01-01.jsonl"
mkdir -p "$(dirname -- "$stale_log")"
printf '%s\n' '{"at":"2000-01-01T00:00:00Z","number":1}' > "$stale_log"
touch -d '10 days ago' "$stale_log"

status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/closed.json" FAKE_GH_LOG="$test_root/gh.log" \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  || status=$?

[[ "$status" == 0 ]] || { echo "not ok - sweep returned $status" >&2; exit 1; }
actions="$(cat "$test_root/gh.log")"
[[ "$actions" == *"issue reopen 3823"* ]] || { echo 'not ok - #3823 acceptance fixture stayed closed' >&2; exit 1; }
[[ "$actions" == *"issue reopen 710011"* ]] || { echo 'not ok - close with no state reason was skipped' >&2; exit 1; }
[[ "$actions" == *"- [ ] Test: environment park is released after a new engine version."* ]] \
  || { echo 'not ok - reopen comment omitted unchecked acceptance' >&2; exit 1; }
[[ "$actions" == *'Follow-up: #<n>'* ]] || { echo 'not ok - reopen comment omitted the open follow-up line' >&2; exit 1; }
[[ "$actions" == *"issue reopen 710008"* ]] || { echo 'not ok - closed explicit follow-up did not reopen' >&2; exit 1; }
for issue in 1007 710003 710004 710005 710006 710007 710009 710010; do
  [[ "$actions" != *"issue reopen $issue"* ]] || { printf '%s\n' "$actions" >&2; echo "not ok - issue $issue was reopened" >&2; exit 1; }
done
for issue in 3823 1007 710003 710004 710005 710006 710007 710008 710009 710010 710011; do
  [[ "$actions" != *"issue view $issue "* ]] || { printf '%s\n' "$actions" >&2; echo "not ok - candidate issue $issue was reread" >&2; exit 1; }
done
event_dir="$test_root/agent/logs/incomplete-closure-reopens"
event_file="$event_dir/$(date -u +%Y-%m-%d).jsonl"
[[ -f "$event_file" ]] \
  || { echo 'not ok - sweep did not record reopen events' >&2; exit 1; }
[[ "$(wc -l < "$event_file")" == 3 ]] \
  || { echo 'not ok - sweep reopen event count differs from successful reopens' >&2; exit 1; }
[[ "$(jq -r 'all(.[]; (.number | type == "number") and (has("closedAt") | not))' <<< "$(jq -s '.' "$event_file")")" == true ]] \
  || { echo 'not ok - reopen events do not deduplicate by issue number alone' >&2; exit 1; }
[[ ! -e "$stale_log" ]] || { echo 'not ok - sweep retained a daily reopen log older than nine days' >&2; exit 1; }

status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/closed.json" FAKE_GH_LOG="$test_root/repeat-gh.log" \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  || status=$?
[[ "$status" == 0 ]] || { echo "not ok - repeated-event sweep returned $status" >&2; exit 1; }
[[ "$(cat "$test_root/repeat-gh.log")" != *"issue reopen 3823"* ]] \
  || { echo 'not ok - the same issue and closedAt event reopened twice' >&2; exit 1; }

human_reclosed_at="$(date -u -d '12 hours ago' +%Y-%m-%dT%H:%M:%SZ)"
jq -n --arg closedAt "$human_reclosed_at" '[{number:3823,state:"CLOSED",stateReason:"COMPLETED",body:"## Acceptance\n- [ ] The human closed this issue again.",closedAt:$closedAt,comments:[]}]' \
  > "$test_root/human-reclosed.json"
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/human-reclosed.json" FAKE_GH_LOG="$test_root/human-reclosed-gh.log" \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  || status=$?
[[ "$status" == 0 ]] || { echo "not ok - human-reclose sweep returned $status" >&2; exit 1; }
[[ "$(cat "$test_root/human-reclosed-gh.log")" != *"issue reopen 3823"* ]] \
  || { echo 'not ok - a human re-close of a previously reopened issue was reopened again' >&2; exit 1; }

jq -n --arg recent "$recent_closed_at" \
  '[{number:760001,state:"CLOSED",stateReason:"COMPLETED",body:"## Acceptance\n- [ ] Keep work attached.\n\nFollow-up: #700102",closedAt:$recent,comments:[]}]' \
  > "$test_root/coord-race-closed.json"
coord_race_log="$test_root/coord-race-gh.log"
coord_race_agent="$test_root/coord-race-agent"
coord_race_reopen_barrier="$test_root/coord-race-reopen-barrier"
coord_race_view_ready="$test_root/coord-race-view-ready"
coord_race_view_barrier="$test_root/coord-race-view-barrier"
race_status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$coord_race_agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/coord-race-closed.json" \
  FAKE_GH_LOG="$coord_race_log" FAKE_GH_REOPEN_BARRIER="$coord_race_reopen_barrier" \
  bash -c 'source "$1/lib.sh"; source "$1/coord.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/coord-race-first.stderr" &
first_sweep_pid=$!
for attempt in {1..100}; do
  [[ -f "$coord_race_log" ]] && grep -q '^issue reopen 760001 ' "$coord_race_log" && break
  sleep 0.05
done
[[ -f "$coord_race_log" ]] && grep -q '^issue reopen 760001 ' "$coord_race_log" \
  || { [[ ! -f "$coord_race_log" ]] || cat "$coord_race_log" >&2; cat "$test_root/coord-race-first.stderr" >&2; echo 'not ok - first overlapping sweep did not reach reopen' >&2; exit 1; }
PATH="$test_root/bin:$PATH" AGENT_HOME="$coord_race_agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/coord-race-closed.json" \
  FAKE_GH_LOG="$coord_race_log" FAKE_GH_VIEW_READY_FILE="$coord_race_view_ready" \
  FAKE_GH_VIEW_BARRIER="$coord_race_view_barrier" \
  bash -c 'source "$1/lib.sh"; source "$1/coord.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" &
second_sweep_pid=$!
for attempt in {1..200}; do
  [[ -e "$coord_race_view_ready" ]] && break
  sleep 0.05
done
if [[ ! -e "$coord_race_view_ready" ]]; then
  : > "$coord_race_reopen_barrier"
  : > "$coord_race_view_barrier"
  wait "$first_sweep_pid" || true
  wait "$second_sweep_pid" || true
  echo 'not ok - second overlapping sweep did not reach its follow-up check' >&2
  exit 1
fi
: > "$coord_race_reopen_barrier"
wait "$first_sweep_pid" || race_status=$?
: > "$coord_race_view_barrier"
wait "$second_sweep_pid" || race_status=$?
[[ "$race_status" == 0 ]] || { echo "not ok - overlapping sweeps returned $race_status" >&2; exit 1; }
[[ "$(grep -c '^issue reopen 760001 ' "$coord_race_log")" == 1 ]] \
  || { echo 'not ok - overlapping sweeps reopened the same issue more than once' >&2; exit 1; }
coord_race_event_file="$coord_race_agent/logs/incomplete-closure-reopens/$(date -u +%Y-%m-%d).jsonl"
[[ "$(jq -s '[.[] | select(.number == 760001)] | length' "$coord_race_event_file")" == 1 ]] \
  || { echo 'not ok - overlapping sweeps wrote more than one reopen record' >&2; exit 1; }

jq -n --arg recent "$recent_closed_at" '
  [{number:770001,state:"CLOSED",stateReason:"COMPLETED",body:"## Acceptance\n- [ ] Continue this work.",closedAt:$recent,comments:[]}]
  + [range(0;199) | {number:(770100 + .),state:"CLOSED",stateReason:"NOT_PLANNED",body:"## Acceptance\n- [x] Complete.",closedAt:$recent,comments:[]}]
' > "$test_root/rotation-initial.json"
jq -n --arg recent "$recent_closed_at" \
  '[range(0;1000) | {number:(780000 + .),state:"CLOSED",stateReason:"NOT_PLANNED",body:"## Acceptance\n- [x] Complete.",closedAt:$recent,comments:[]}]' \
  > "$test_root/rotation-saturated.json"
rotation_status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/rotation-agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/rotation-initial.json" \
  FAKE_DAILY_ISSUES_ALL="$test_root/rotation-saturated.json" FAKE_GH_LOG="$test_root/rotation-gh.log" \
  ZF_INCOMPLETE_CLOSURE_MAX_QUERIES=1 \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/rotation-first.stderr" || rotation_status=$?
[[ "$rotation_status" == 0 ]] || { echo "not ok - first rotating-window sweep returned $rotation_status" >&2; exit 1; }
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/rotation-agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/rotation-initial.json" \
  FAKE_DAILY_ISSUES_ALL="$test_root/rotation-saturated.json" FAKE_GH_LOG="$test_root/rotation-gh.log" \
  ZF_INCOMPLETE_CLOSURE_MAX_QUERIES=1 \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/rotation-second.stderr" || rotation_status=$?
[[ "$rotation_status" == 0 ]] || { echo "not ok - second rotating-window sweep returned $rotation_status" >&2; exit 1; }
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/rotation-agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/rotation-initial.json" \
  FAKE_DAILY_ISSUES_ALL="$test_root/rotation-saturated.json" FAKE_GH_LOG="$test_root/rotation-gh.log" \
  ZF_INCOMPLETE_CLOSURE_MAX_QUERIES=1 \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/rotation-third.stderr" || rotation_status=$?
[[ "$rotation_status" == 0 ]] || { echo "not ok - third rotating-window sweep returned $rotation_status" >&2; exit 1; }
[[ "$(grep -c '^issue list --repo' "$test_root/rotation-gh.log")" == 3 ]] \
  || { echo 'not ok - rotating-window sweeps exceeded their query budgets' >&2; exit 1; }
grep -Eq 'closed:>=[0-9]{4}-[0-9]{2}-[0-9]{2}T00:00:00Z closed:<[0-9]{4}-[0-9]{2}-[0-9]{2}T01:00:00Z' "$test_root/rotation-gh.log" \
  || { echo 'not ok - later tick did not continue from the saved hour window' >&2; exit 1; }

jq -n --arg recent "$recent_closed_at" '
  [{number:3823,state:"CLOSED",body:"## Acceptance\n- [ ] Recover the final handoff.",closedAt:$recent,comments:[]}]
  + [range(0;199) | {number:(720000 + .),state:"CLOSED",stateReason:"NOT_PLANNED",body:"## Acceptance\n- [x] Complete.",closedAt:$recent,comments:[]}]
' > "$test_root/saturated-closed.json"
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/fallback-agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/saturated-closed.json" FAKE_GH_LOG="$test_root/fallback-gh.log" \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  || status=$?
[[ "$status" == 0 ]] || { echo "not ok - saturated sweep returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue list --repo' "$test_root/fallback-gh.log")" == 9 ]] \
  || { echo 'not ok - saturated issue list did not split into UTC close-date queries' >&2; exit 1; }
[[ "$(cat "$test_root/fallback-gh.log")" == *"issue reopen 3823"* ]] \
  || { echo 'not ok - saturated issue list skipped the unchecked issue' >&2; exit 1; }

jq -n --arg recent "$recent_closed_at" '[range(0;6) | {number:(740000 + .),state:"CLOSED",stateReason:"COMPLETED",body:"## Acceptance\n- [ ] Finish this work.",closedAt:$recent,comments:[]}]' \
  > "$test_root/reopen-budget.json"
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/budget-agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/reopen-budget.json" FAKE_GH_LOG="$test_root/budget-gh.log" \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  || status=$?
[[ "$status" == 0 ]] || { echo "not ok - reopen-budget sweep returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue reopen ' "$test_root/budget-gh.log")" == 5 ]] \
  || { echo 'not ok - default per-tick reopen limit was not enforced' >&2; exit 1; }

status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/configured-budget-agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/reopen-budget.json" \
  FAKE_GH_LOG="$test_root/configured-budget-gh.log" ZF_INCOMPLETE_CLOSURE_MAX_REOPENS=2 \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  || status=$?
[[ "$status" == 0 ]] || { echo "not ok - configured reopen-budget sweep returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue reopen ' "$test_root/configured-budget-gh.log")" == 2 ]] \
  || { echo 'not ok - configured per-tick reopen limit was not enforced' >&2; exit 1; }

reopen_capped_day="$(date -u -d '1 day ago' +%Y-%m-%d)"
jq -n --arg day "$reopen_capped_day" '
  [range(0;6) | {number:(765001 + .),state:"CLOSED",stateReason:"COMPLETED",body:"## Acceptance\n- [ ] Finish this work.",closedAt:($day+"T00:30:00Z"),comments:[]}]
  + [range(0;194) | {number:(766000 + .),state:"CLOSED",stateReason:"NOT_PLANNED",body:"## Acceptance\n- [x] Complete.",closedAt:($day+"T00:30:00Z"),comments:[]}]
' > "$test_root/reopen-capped-initial.json"
printf '[]\n' > "$test_root/reopen-capped-empty-day.json"
reopen_capped_log="$test_root/reopen-capped-gh.log"
reopen_capped_agent="$test_root/reopen-capped-agent"
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$reopen_capped_agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/reopen-capped-initial.json" \
  FAKE_DAILY_ISSUES_BY_DAY=1 FAKE_DAILY_TARGET_DAY="$reopen_capped_day" \
  FAKE_DAILY_TARGET_ISSUES="$test_root/reopen-capped-initial.json" \
  FAKE_DAILY_EMPTY_ISSUES="$test_root/reopen-capped-empty-day.json" FAKE_GH_LOG="$reopen_capped_log" \
  ZF_INCOMPLETE_CLOSURE_MAX_REOPENS=5 ZF_INCOMPLETE_CLOSURE_MAX_QUERIES=8 \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  || status=$?
[[ "$status" == 0 ]] || { echo "not ok - first capped reopen sweep returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue reopen ' "$reopen_capped_log")" == 5 ]] \
  || { echo 'not ok - first capped reopen sweep exceeded its action budget' >&2; exit 1; }
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$reopen_capped_agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/reopen-capped-initial.json" \
  FAKE_DAILY_ISSUES_BY_DAY=1 FAKE_DAILY_TARGET_DAY="$reopen_capped_day" \
  FAKE_DAILY_TARGET_ISSUES="$test_root/reopen-capped-initial.json" \
  FAKE_DAILY_EMPTY_ISSUES="$test_root/reopen-capped-empty-day.json" FAKE_GH_LOG="$reopen_capped_log" \
  ZF_INCOMPLETE_CLOSURE_MAX_REOPENS=5 ZF_INCOMPLETE_CLOSURE_MAX_QUERIES=8 \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  || status=$?
[[ "$status" == 0 ]] || { echo "not ok - resumed capped reopen sweep returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue reopen ' "$reopen_capped_log")" == 6 ]] \
  || { echo 'not ok - candidate fetched before the query cap was lost after the reopen cap' >&2; exit 1; }

jq -n --arg recent "$recent_closed_at" '
  [{number:3823,state:"CLOSED",body:"## Acceptance\n- [ ] Recover the final handoff.",closedAt:$recent,comments:[]}]
  + [range(0;199) | {number:(720000 + .),state:"CLOSED",stateReason:"NOT_PLANNED",body:"## Acceptance\n- [x] Complete.",closedAt:$recent,comments:[]}]
' > "$test_root/query-budget-initial.json"
jq -n --arg recent "$recent_closed_at" '[range(0;1000) | {number:(750000 + .),state:"CLOSED",stateReason:"NOT_PLANNED",body:"## Acceptance\n- [x] Complete.",closedAt:$recent,comments:[]}]' \
  > "$test_root/query-budget-saturated.json"
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/query-budget-agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/query-budget-initial.json" \
  FAKE_DAILY_ISSUES_ALL="$test_root/query-budget-saturated.json" \
  FAKE_SATURATED_HOUR_ISSUES="$test_root/query-budget-saturated.json" \
  FAKE_GH_LOG="$test_root/query-budget-gh.log" ZF_INCOMPLETE_CLOSURE_MAX_QUERIES=3 \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/query-budget.stderr" || status=$?
[[ "$status" == 0 ]] || { echo "not ok - query-budget sweep returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue list --repo' "$test_root/query-budget-gh.log")" == 3 ]] \
  || { echo 'not ok - configured per-tick query limit was not enforced' >&2; exit 1; }
[[ "$(grep -Fc 'query limit 3 reached' "$test_root/query-budget.stderr")" == 1 ]] \
  || { echo 'not ok - query-budget stop was not logged once' >&2; exit 1; }
[[ "$(grep -c '^issue reopen 3823 ' "$test_root/query-budget-gh.log")" == 1 ]] \
  || { echo 'not ok - query-budget sweep did not reopen the candidate it had already fetched' >&2; exit 1; }
query_budget_event_file="$test_root/query-budget-agent/logs/incomplete-closure-reopens/$(date -u +%Y-%m-%d).jsonl"
[[ -f "$query_budget_event_file" ]] \
  || { echo 'not ok - query-budget sweep did not record the successful reopen' >&2; exit 1; }
[[ "$(jq -s '[.[] | select(.number == 3823)] | length' "$query_budget_event_file")" == 1 ]] \
  || { echo 'not ok - query-budget sweep did not write exactly one issue record' >&2; exit 1; }

followup_budget_day="$(date -u -d "$recent_closed_at" +%Y-%m-%d)"
jq -n --arg closed_at "$recent_closed_at" '
  [{number:800001,state:"CLOSED",stateReason:"COMPLETED",body:"## Change\nCarry the unfinished handoff.\n\nFollow-up: #800002",closedAt:$closed_at,comments:[]}]
' > "$test_root/followup-budget-closed.json"
printf '[]\n' > "$test_root/followup-budget-empty.json"
followup_budget_agent="$test_root/followup-budget-agent"
followup_budget_log="$test_root/followup-budget-gh.log"
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$followup_budget_agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/followup-budget-closed.json" \
  FAKE_GH_LOG="$followup_budget_log" ZF_INCOMPLETE_CLOSURE_MAX_QUERIES=1 \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/followup-budget-first.stderr" || status=$?
[[ "$status" == 0 ]] || { echo "not ok - first Follow-up-budget sweep returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue reopen 800001 ' "$followup_budget_log" 2>/dev/null || true)" == 0 ]] \
  || { echo 'not ok - Follow-up-budget sweep reopened before checking its follow-up' >&2; exit 1; }
[[ "$(cat "$followup_budget_agent/state/incomplete-closure-window")" == "$followup_budget_day day 0 0 0" ]] \
  || { echo 'not ok - exhausted Follow-up query budget did not retain the candidate window' >&2; exit 1; }
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$followup_budget_agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/followup-budget-closed.json" \
  FAKE_DAILY_ISSUES_BY_DAY=1 FAKE_DAILY_TARGET_DAY="$followup_budget_day" \
  FAKE_DAILY_TARGET_ISSUES="$test_root/followup-budget-closed.json" \
  FAKE_DAILY_EMPTY_ISSUES="$test_root/followup-budget-empty.json" \
  FAKE_GH_LOG="$followup_budget_log" ZF_INCOMPLETE_CLOSURE_MAX_QUERIES=3 \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/followup-budget-second.stderr" || status=$?
[[ "$status" == 0 ]] || { echo "not ok - resumed Follow-up-budget sweep returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue reopen 800001 ' "$followup_budget_log")" == 1 ]] \
  || { echo 'not ok - next tick did not reopen the candidate after its Follow-up query budget was available' >&2; exit 1; }

comment_retry_agent="$test_root/comment-retry-agent"
comment_retry_log="$test_root/comment-retry-gh.log"
comment_retry_success="$test_root/comment-retry-success.jsonl"
comment_retry_failure="$test_root/comment-retry-failed"
jq -n --arg closed_at "$recent_closed_at" '
  [{number:800101,state:"CLOSED",stateReason:"COMPLETED",body:"## Acceptance\n- [ ] Finish the remaining repair.",closedAt:$closed_at,comments:[]}]
' > "$test_root/comment-retry-closed.json"
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$comment_retry_agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/comment-retry-closed.json" \
  FAKE_GH_LOG="$comment_retry_log" FAKE_GH_COMMENT_FAIL_ONCE_FILE="$comment_retry_failure" \
  FAKE_GH_COMMENT_SUCCESS_LOG="$comment_retry_success" \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/comment-retry-first.stderr" || status=$?
[[ "$status" == 1 ]] || { echo "not ok - failed explanation write returned $status instead of recording a retry" >&2; exit 1; }
[[ "$(grep -c '^issue reopen 800101 ' "$comment_retry_log")" == 1 ]] \
  || { echo 'not ok - first comment retry tick did not reopen exactly once' >&2; exit 1; }
[[ -f "$comment_retry_agent/state/incomplete-closure-comment-outbox/800101.json" ]] \
  || { echo 'not ok - failed explanation write was not retained for retry' >&2; exit 1; }
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$comment_retry_agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/comment-retry-closed.json" \
  FAKE_GH_LOG="$comment_retry_log" FAKE_GH_COMMENT_FAIL_ONCE_FILE="$comment_retry_failure" \
  FAKE_GH_COMMENT_SUCCESS_LOG="$comment_retry_success" \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/comment-retry-second.stderr" || status=$?
[[ "$status" == 0 ]] || { echo "not ok - explanation retry tick returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue reopen 800101 ' "$comment_retry_log")" == 1 ]] \
  || { echo 'not ok - explanation retry reopened the issue a second time' >&2; exit 1; }
[[ "$(grep -c '^issue comment 800101 ' "$comment_retry_log")" == 2 ]] \
  || { echo 'not ok - explanation retry did not make one failed and one successful attempt' >&2; exit 1; }
[[ "$(jq -s '[.[] | select(.number == 800101 and (.body | contains("<!-- zf-incomplete-closure-sweep -->")))] | length' "$comment_retry_success")" == 1 ]] \
  || { echo 'not ok - explanation retry did not deliver exactly one marked explanation' >&2; exit 1; }
[[ ! -e "$comment_retry_agent/state/incomplete-closure-comment-outbox/800101.json" ]] \
  || { echo 'not ok - successful explanation left an outbox entry pending' >&2; exit 1; }

status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/rate-limit-agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/closed.json" FAKE_GH_LOG="$test_root/rate-limit-gh.log" \
  FAKE_GH_RATE_LIMIT=1 \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/rate-limit.stderr" || status=$?
[[ "$status" == 0 ]] || { echo "not ok - rate-limited sweep returned $status" >&2; exit 1; }
rate_limit_queries="$(grep -c '^issue list --repo' "$test_root/rate-limit-gh.log" 2>/dev/null || true)"
[[ "$rate_limit_queries" == 1 ]] \
  || { cat "$test_root/rate-limit-gh.log" >&2; echo "not ok - HTTP 429 produced $rate_limit_queries issue-list calls" >&2; exit 1; }
[[ "$(grep -c '403/429' "$test_root/rate-limit.stderr")" == 1 ]] \
  || { echo 'not ok - rate-limited sweep did not log exactly one stop line' >&2; exit 1; }

status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/rate-limit-recovery-agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/closed.json" \
  FAKE_GH_LOG="$test_root/rate-limit-recovery-gh.log" FAKE_GH_RATE_LIMIT=1 FAKE_GH_RATE_LIMIT_STATUS=403 \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/rate-limit-recovery-first.stderr" || status=$?
[[ "$status" == 0 ]] || { echo "not ok - HTTP 403 sweep returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue list --repo' "$test_root/rate-limit-recovery-gh.log")" == 1 ]] \
  || { echo 'not ok - HTTP 403 did not stop the current tick after one query' >&2; exit 1; }
[[ "$(grep -c '^issue reopen ' "$test_root/rate-limit-recovery-gh.log" 2>/dev/null || true)" == 0 ]] \
  || { echo 'not ok - HTTP 403 tick processed an issue after stopping' >&2; exit 1; }
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/rate-limit-recovery-agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/closed.json" \
  FAKE_GH_LOG="$test_root/rate-limit-recovery-gh.log" \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/rate-limit-recovery-second.stderr" || status=$?
[[ "$status" == 0 ]] || { echo "not ok - clean sweep after HTTP 403 returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue list --repo' "$test_root/rate-limit-recovery-gh.log")" == 2 ]] \
  || { echo 'not ok - next tick did not start fresh after HTTP 403' >&2; exit 1; }
[[ "$(grep -c '^issue reopen 3823 ' "$test_root/rate-limit-recovery-gh.log")" == 1 ]] \
  || { echo 'not ok - next tick did not process a candidate after HTTP 403' >&2; exit 1; }

rate_resume_day="$(date -u -d '6 days ago' +%Y-%m-%d)"
rate_resume_closed_at="$(date -u -d "$rate_resume_day 12:00:00" +%Y-%m-%dT%H:%M:%SZ)"
rate_resume_stop_day="$(date -u -d "$rate_resume_day + 1 day" +%Y-%m-%d)"
jq -n --arg closedAt "$rate_resume_closed_at" '
  [{number:3823,state:"CLOSED",body:"## Acceptance\n- [ ] Recover the final handoff.",closedAt:$closedAt,comments:[]}]
  + [range(0;199) | {number:(770100 + .),state:"CLOSED",stateReason:"NOT_PLANNED",body:"## Acceptance\n- [x] Complete.",closedAt:$closedAt,comments:[]}]
' > "$test_root/rate-resume-initial.json"
jq -n --arg closedAt "$rate_resume_closed_at" \
  '[{number:3823,state:"CLOSED",body:"## Acceptance\n- [ ] Recover the final handoff.",closedAt:$closedAt,comments:[]}]' \
  > "$test_root/rate-resume-candidate.json"
printf '[]\n' > "$test_root/rate-resume-empty.json"
rate_resume_agent="$test_root/rate-resume-agent"
rate_resume_log="$test_root/rate-resume-gh.log"
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$rate_resume_agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/rate-resume-initial.json" \
  FAKE_DAILY_ISSUES_BY_DAY=1 FAKE_DAILY_TARGET_DAY="$rate_resume_day" \
  FAKE_DAILY_TARGET_ISSUES="$test_root/rate-resume-candidate.json" \
  FAKE_DAILY_EMPTY_ISSUES="$test_root/rate-resume-empty.json" \
  FAKE_GH_RATE_LIMIT_DAY="$rate_resume_stop_day" FAKE_GH_LOG="$rate_resume_log" \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/rate-resume-first.stderr" || status=$?
[[ "$status" == 0 ]] || { echo "not ok - mid-sweep HTTP 403 returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue list --repo' "$rate_resume_log")" == 4 ]] \
  || { echo 'not ok - mid-sweep HTTP 403 did not stop after four queries' >&2; exit 1; }
[[ "$(grep -c '^issue reopen ' "$rate_resume_log" 2>/dev/null || true)" == 0 ]] \
  || { echo 'not ok - mid-sweep HTTP 403 processed candidates after stopping' >&2; exit 1; }
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$rate_resume_agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/rate-resume-initial.json" \
  FAKE_DAILY_ISSUES_BY_DAY=1 FAKE_DAILY_TARGET_DAY="$rate_resume_day" \
  FAKE_DAILY_TARGET_ISSUES="$test_root/rate-resume-candidate.json" \
  FAKE_DAILY_EMPTY_ISSUES="$test_root/rate-resume-empty.json" FAKE_GH_LOG="$rate_resume_log" \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  2> "$test_root/rate-resume-second.stderr" || status=$?
[[ "$status" == 0 ]] || { echo "not ok - next tick after mid-sweep HTTP 403 returned $status" >&2; exit 1; }
[[ "$(grep -c '^issue reopen 3823 ' "$rate_resume_log")" == 1 ]] \
  || { echo 'not ok - next tick lost a candidate fetched before HTTP 403' >&2; exit 1; }
[[ "$(sed -n '5p' "$rate_resume_log")" == *"--search closed:$rate_resume_stop_day"* ]] \
  || { echo 'not ok - next tick after mid-sweep HTTP 403 did not start at the stopped window' >&2; exit 1; }
[[ "$(grep -Fc -- "--search closed:$rate_resume_day" "$rate_resume_log")" == 1 ]] \
  || { echo 'not ok - next tick after mid-sweep HTTP 403 rechecked the first candidate window' >&2; exit 1; }

jq -n --arg recent "$recent_closed_at" '
  [{number:3823,state:"CLOSED",body:"## Acceptance\n- [ ] Recover the final handoff.",closedAt:$recent,comments:[]}]
  + [range(0;999) | {number:(730000 + .),state:"CLOSED",stateReason:"NOT_PLANNED",body:"## Acceptance\n- [x] Complete.",closedAt:$recent,comments:[]}]
' > "$test_root/saturated-day.json"
jq -n --arg recent "$recent_closed_at" '[{number:3823,state:"CLOSED",body:"## Acceptance\n- [ ] Recover the final handoff.",closedAt:$recent,comments:[]}]' \
  > "$test_root/saturated-hour.json"
status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/hourly-agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/saturated-closed.json" \
  FAKE_DAILY_ISSUES="$test_root/saturated-day.json" FAKE_HOURLY_ISSUES="$test_root/saturated-hour.json" \
  FAKE_MINUTE_ISSUES="$test_root/saturated-hour.json" FAKE_SECOND_ISSUES="$test_root/saturated-hour.json" \
  FAKE_SATURATED_HOUR_ISSUES="$test_root/saturated-day.json" \
  FAKE_SATURATED_MINUTE_ISSUES="$test_root/saturated-day.json" \
  FAKE_SATURATED_DAY="$(date -u -d "$recent_closed_at" +%Y-%m-%d)" FAKE_GH_LOG="$test_root/hourly-gh.log" \
  FAKE_SATURATED_HOUR="$(date -u -d "$recent_closed_at" +%Y-%m-%dT%H:00:00Z)" \
  FAKE_SATURATED_HOUR_END="$(date -u -d "$(date -u -d "$recent_closed_at" +%Y-%m-%dT%H:00:00Z) + 1 hour" +%Y-%m-%dT%H:%M:%SZ)" \
  FAKE_SATURATED_MINUTE="$(date -u -d "$recent_closed_at" +%Y-%m-%dT%H:%M:00Z)" \
  FAKE_SATURATED_MINUTE_END="$(date -u -d "$(date -u -d "$recent_closed_at" +%Y-%m-%dT%H:%M:00Z) + 1 minute" +%Y-%m-%dT%H:%M:%SZ)" \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  || status=$?
[[ "$status" == 0 ]] || { echo "not ok - hourly split sweep returned $status" >&2; exit 1; }
query_count="$(grep -c '^issue list --repo' "$test_root/hourly-gh.log")"
[[ "$query_count" == 153 ]] \
  || { echo "not ok - saturated date, hour, and minute made $query_count queries instead of 153" >&2; exit 1; }
[[ "$(cat "$test_root/hourly-gh.log")" == *"issue reopen 3823"* ]] \
  || { echo 'not ok - hourly split skipped the unchecked issue' >&2; exit 1; }
echo 'closed incomplete issue sweep: PASS'
