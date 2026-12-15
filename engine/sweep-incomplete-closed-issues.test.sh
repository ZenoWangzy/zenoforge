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
  {number:3823, state:"CLOSED", body:"## Acceptance criteria\n- [ ] Test: environment park is released after a new engine version.\n- [ ] Test: same-head requeue spends the repair budget.\n- [ ] Test: equal pending units dispatch oldest first.", closedAt:$recent, comments:[]},
  {number:1007, state:"CLOSED", body:"## Change\nSwitch release runner configuration.", closedAt:$recent, comments:[{body:"Engine side is ready: engine/config.sh:324-335. The switch itself is a config change owned by head. (2026-11-20)"}]},
  {number:710003, state:"CLOSED", body:"## Acceptance\n- [x] Work is complete.", closedAt:$recent, comments:[]},
  {number:710004, state:"CLOSED", body:"## Acceptance\n- [ ] Keep remaining work attached.", closedAt:$recent, comments:[{body:"Follow-up: #700099"}]},
  {number:710005, state:"CLOSED", body:"## Acceptance\n- [ ] Keep linked work attached.", closedAt:$recent, comments:[{body:("Remaining work: https://github.com/" + $repo + "/issues/700100")}]},
  {number:710006, state:"CLOSED", body:"## Acceptance\n- [ ] This issue closed more than seven days ago.", closedAt:$old, comments:[]}
]' > "$test_root/closed.json"
cat > "$test_root/bin/gh" <<'CLOSED_INTEGRITY_GH'
#!/usr/bin/env bash
set -euo pipefail
if [[ "$1 ${2:-}" == "issue list" && "$*" == *"--state closed"* ]]; then
  printf '%s\n' "$*" >> "$FAKE_GH_LOG"
  if [[ -n "${FAKE_SATURATED_MINUTE:-}" && "$*" == *"closed:>=$FAKE_SATURATED_MINUTE closed:<$FAKE_SATURATED_MINUTE_END"* ]]; then
    cat "$FAKE_SATURATED_MINUTE_ISSUES"
  elif [[ -n "${FAKE_SATURATED_HOUR:-}" && "$*" == *"closed:>=$FAKE_SATURATED_HOUR closed:<$FAKE_SATURATED_HOUR_END"* ]]; then
    cat "$FAKE_SATURATED_HOUR_ISSUES"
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
  if [[ "$*" == *"number,state,body,closedAt,comments"* ]]; then
    jq -c --argjson issue "$issue" '.[] | select(.number == $issue)' "$FAKE_CLOSED_ISSUES"
    exit 0
  fi
  case "$issue" in
    700099|700100) printf 'OPEN\n' ;;
    *) printf 'CLOSED\n' ;;
  esac
  exit 0
fi
if [[ "$1 ${2:-}" == "issue comment" || "$1 ${2:-}" == "issue reopen" ]]; then
  printf '%s\n' "$*" >> "$FAKE_GH_LOG"
  exit 0
fi
printf 'unexpected fake gh invocation: %s\n' "$*" >&2
exit 1
CLOSED_INTEGRITY_GH
chmod +x "$test_root/bin/gh"
stale_log="$test_root/agent/logs/incomplete-closure-reopens/2000-01-01.jsonl"
mkdir -p "$(dirname -- "$stale_log")"
printf '%s\n' '{"at":"2000-01-01T00:00:00Z","number":1}' > "$stale_log"
touch -d '3 days ago' "$stale_log"

status=0
PATH="$test_root/bin:$PATH" AGENT_HOME="$test_root/agent" AGENT_DRY_RUN=0 ZF_COORD=off \
  REPO="$repo_name" FAKE_CLOSED_ISSUES="$test_root/closed.json" FAKE_GH_LOG="$test_root/gh.log" \
  bash -c 'source "$1/lib.sh"; sweep_incomplete_closed_issues' _ "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)" \
  || status=$?

[[ "$status" == 0 ]] || { echo "not ok - sweep returned $status" >&2; exit 1; }
actions="$(cat "$test_root/gh.log")"
[[ "$actions" == *"issue reopen 3823"* ]] || { echo 'not ok - #3823 acceptance fixture stayed closed' >&2; exit 1; }
[[ "$actions" == *"- [ ] Test: environment park is released after a new engine version."* ]] \
  || { echo 'not ok - reopen comment omitted unchecked acceptance' >&2; exit 1; }
[[ "$actions" == *'Follow-up: #<n>'* ]] || { echo 'not ok - reopen comment omitted the open follow-up line' >&2; exit 1; }
[[ "$actions" == *"issue reopen 1007"* ]] || { echo 'not ok - #1007 handoff fixture stayed closed' >&2; exit 1; }
for issue in 710003 710004 710005 710006; do
  [[ "$actions" != *"issue reopen $issue"* ]] || { printf '%s\n' "$actions" >&2; echo "not ok - issue $issue was reopened" >&2; exit 1; }
done
event_dir="$test_root/agent/logs/incomplete-closure-reopens"
event_file="$event_dir/$(date -u +%Y-%m-%d).jsonl"
[[ -f "$event_file" ]] \
  || { echo 'not ok - sweep did not record reopen events' >&2; exit 1; }
[[ "$(wc -l < "$event_file")" == 2 ]] \
  || { echo 'not ok - sweep reopen event count differs from successful reopens' >&2; exit 1; }
[[ ! -e "$stale_log" ]] || { echo 'not ok - sweep retained a daily reopen log older than 48 hours' >&2; exit 1; }

jq -n --arg recent "$recent_closed_at" '
  [{number:3823,state:"CLOSED",body:"## Acceptance\n- [ ] Recover the final handoff.",closedAt:$recent,comments:[]}]
  + [range(0;199) | {number:(720000 + .),state:"CLOSED",body:"## Acceptance\n- [x] Complete.",closedAt:$recent,comments:[]}]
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

jq -n --arg recent "$recent_closed_at" '
  [{number:3823,state:"CLOSED",body:"## Acceptance\n- [ ] Recover the final handoff.",closedAt:$recent,comments:[]}]
  + [range(0;999) | {number:(730000 + .),state:"CLOSED",body:"## Acceptance\n- [x] Complete.",closedAt:$recent,comments:[]}]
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
