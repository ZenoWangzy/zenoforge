#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/.." && pwd -P)"
fixture="$test_env_root/intake-judge-station"
mkdir -p "$fixture/bin" "$fixture/repo" "$fixture/supervisor/autopi"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" \
  MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi" REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
cp "$engine_dir/mac-autopilot/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

A="$fixture/runtime"; LOG="$A/scheduler.log"; PAUSE_FILE="$A/PAUSE"
INTAKE_JUDGE_LOCK="$A/.intake-judge-station.lock"; STAMP="$(date -u +%FT%TZ)"
REPO="$ZF_REPO"; CFG="$(cat "$MAC_AUTOPILOT_RUNTIME_DIR/config.json")"
mkdir -p "$A"
export A HERE LOG STAMP REPO
export ZF_INTAKE_PRIORITY_SCRIPT="$fixture/intake-priority.sh"
export JUDGE_CALLS="$fixture/judge-calls" JUDGE_MODE=apply JUDGE_FALLBACK_NUMBERS=2,4
export ACTIVE_FILE="$fixture/active" ACTIVE_LOCK="$fixture/active.lock" MAX_ACTIVE_FILE="$fixture/max-active"
export CANDIDATE_FILE="$fixture/candidates.json" QUERY_CALLS="$fixture/query-calls"
export CONTEXT_CALLS="$fixture/context-calls"

fail() { printf 'intake-judge-station.test.sh: %s\n' "$*" >&2; exit 1; }

cat > "$ZF_INTAKE_PRIORITY_SCRIPT" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
issue="$(cat)"
number="$(jq -r '.number' <<<"$issue")"
printf '%s\n' "$number" >>"$JUDGE_CALLS"
exec 9>>"$ACTIVE_LOCK"
flock -x 9
active="$(cat "$ACTIVE_FILE" 2>/dev/null || echo 0)"
active=$((active + 1))
printf '%s\n' "$active" >"$ACTIVE_FILE"
max="$(cat "$MAX_ACTIVE_FILE" 2>/dev/null || echo 0)"
(( active <= max )) || printf '%s\n' "$active" >"$MAX_ACTIVE_FILE"
flock -u 9
sleep 0.15
flock -x 9
active="$(cat "$ACTIVE_FILE")"
printf '%s\n' "$((active - 1))" >"$ACTIVE_FILE"
flock -u 9
case "$JUDGE_MODE" in
  apply) printf 'intake-priority: applied issue=#%s priority=normal route=none-fits\n' "$number" ;;
  fail) printf 'intake-priority: answer not adopted for issue #%s reason=credits-exhausted\n' "$number" ;;
  defer) printf 'intake-priority: deferred issue=#%s reason=claude-held\n' "$number"; exit 75 ;;
  skip) echo 'intake-priority: skipped (missing-typesafe-key)' ;;
  *) exit 2 ;;
esac
if [[ "$JUDGE_MODE" == apply && "$number" == 3580 ]]; then
  jq 'map(if .number == 3580 then .labels += [{name:"priority:normal"}] else . end)' "$CANDIDATE_FILE" > "$CANDIDATE_FILE.tmp"
  mv -f -- "$CANDIDATE_FILE.tmp" "$CANDIDATE_FILE"
fi
STUB
cat > "$fixture/bin/gh" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
case "${1:-} ${2:-}" in
  'issue view')
    number="${3:-}"
    if [[ ",$JUDGE_FALLBACK_NUMBERS," == *",$number,"* ]]; then
      echo '{"labels":[{"name":"judge:fallback"}]}'
    else
      echo '{"labels":[]}'
    fi
    ;;
  *) exit 2 ;;
esac
STUB
chmod +x "$ZF_INTAKE_PRIORITY_SCRIPT" "$fixture/bin/gh"
export PATH="$fixture/bin:$PATH"

state_schema_ok() { [[ "${SCHEMA_OK:-true}" == true ]]; }
gh() {
  if [[ "$1 ${2:-}" == 'issue view' ]]; then
    number="${3:-}"
    if [[ ",${JUDGE_FALLBACK_NUMBERS:-}," == *",$number,"* ]]; then echo '{"labels":[{"name":"judge:fallback"}]}'
    else echo '{"labels":[]}'
    fi
  elif [[ "$1" == api && "${2:-}" == repos/*/issues\?* ]]; then
    local label="${2#*labels=}"
    local page="${2#*&page=}"
    label="${label%%&*}"
    page="${page%%&*}"
    printf '%s\n' "$*" >> "$QUERY_CALLS"
    if [[ "${QUERY_OVERLAP:-false}" == true && ! -e "$QUERY_CALLS.overlap-done" ]]; then
      : > "$QUERY_CALLS.overlap-done"
      issue="$(jq -c 'first(.[] | select(.number == 1))' "$CANDIDATE_FILE")"
      intake_judge_claim_begin 1 1200 || return 98
      intake_priority_judge_issue "$issue" 1 "$REPO" || { intake_judge_claim_end; return 98; }
      intake_judge_claim_end
    fi
    jq -c --arg label "$label" --argjson page "$page" '[.[] | select((.state // "OPEN") == "OPEN" and any(.labels[]?; .name == $label))
      | {number,title,body:(.body // ""),state:((.state // "OPEN") | ascii_downcase),created_at:"2026-01-01T00:00:00Z",
          updated_at:"2026-01-01T00:00:00Z",labels,user:{login:"fixture"}}] | .[(($page - 1) * 100):($page * 100)]' "$CANDIDATE_FILE"
  elif [[ "$1 ${2:-}" == 'api graphql' ]]; then
    printf '%s\n' "$*" >> "$CONTEXT_CALLS"
    local context='{}' issue_number
    while IFS= read -r issue_number; do
      [[ "$issue_number" =~ ^[1-9][0-9]*$ ]] || continue
      context="$(jq -cn --argjson context "$context" --argjson number "$issue_number" \
        '$context + {("i" + ($number | tostring)):{number:$number,blockedBy:{nodes:[]},subIssues:{totalCount:0,nodes:[]},subIssuesSummary:{total:0,completed:0}}}')"
    done < <(grep -oE 'issue\(number: [0-9]+\)' <<<"$*" | grep -oE '[0-9]+')
    jq -cn --argjson context "$context" '{data:{repository:$context}}'
  else
    return 97
  fi
}
git() { :; }

make_candidates() {
  jq -cn '([6,5,4,3,2,1] | map({number:.,title:("issue " + tostring),body:"",state:"OPEN",labels:[{name:"ready-for-agent"}]})) + [
    {number:7,title:"needs triage",body:"",state:"OPEN",labels:[{name:"needs-triage"}]},
    {number:8,title:"already prioritized",body:"",state:"OPEN",labels:[{name:"priority:high"}]},
    {number:9,title:"closed",body:"",state:"CLOSED",labels:[]}
  ]' > "$CANDIDATE_FILE"
}
reset() {
  rm -rf "$INTAKE_JUDGE_LOCK" "$A/.intake-judge-epoch" "$A/.intake-judge-claims" "$A/.intake-judge-candidates.json" \
    "$A/.intake-judge-candidates.json.lock" "$PAUSE_FILE"
  rm -f "$A/.intake-judge-consumed.tsv"
  rm -f "$A/intake-skip-noted.tsv" "$A/intake-skip-noted.tsv.lock"
  : > "$LOG"; : > "$JUDGE_CALLS"; : > "$QUERY_CALLS"; : > "$CONTEXT_CALLS"; rm -f "$QUERY_CALLS.overlap-done"; echo 0 > "$ACTIVE_FILE"; echo 0 > "$MAX_ACTIVE_FILE"
  JUDGE_MODE=apply; SCHEMA_OK=true; QUERY_OVERLAP=false; make_candidates
}

target_repo=example-owner/example-target
SCHEDULER_LIB_CONTEXT_FOR="$SCHEDULER_AGENT_LIB" SCHEDULER_LIB_REPO="$target_repo"
ZF_REPO="$target_repo" REPO=ZenoWangzy/zenoforge
reset
rc=0; intake_judge_station_pass || rc=$?
[[ "$rc" == 2 ]] || fail "a different REPO was not refused (rc=$rc judged=$(cat "$JUDGE_CALLS"))"
[[ ! -s "$JUDGE_CALLS" && ! -s "$QUERY_CALLS" ]] || fail 'a different REPO triggered GitHub work'
grep -Fq "intake-judge refused: repo=$REPO differs from target=$target_repo" "$LOG" || fail 'the REPO mismatch refusal was not logged'
line="$(grep 'intake-judge done' "$LOG")"
[[ "$line" == *"repo=$target_repo"* ]] || fail "pass summary omitted its target repo: $line"

reset
REPO="$target_repo" ZF_REPO=example-owner/other-target
rc=0; intake_judge_station_pass || rc=$?
[[ "$rc" == 2 && ! -s "$JUDGE_CALLS" && ! -s "$QUERY_CALLS" ]] || fail 'a different ZF_REPO was not refused before GitHub work'
grep -Fq "intake-judge refused: repo=$ZF_REPO differs from target=$target_repo" "$LOG" || fail 'the ZF_REPO mismatch refusal was not logged'

reset
REPO="$target_repo" ZF_REPO="$target_repo" ZF_INTAKE_JUDGE_PER_PASS=1 ZF_INTAKE_JUDGE_PARALLEL=1
intake_judge_station_pass || fail 'the matching target repo was not judged'
[[ "$(cat "$JUDGE_CALLS")" == 1 ]] || fail 'the matching target repo did not judge its oldest candidate'
line="$(grep 'intake-judge done' "$LOG")"
[[ "$line" == *"repo=$target_repo"* ]] || fail "matching pass summary omitted its repo: $line"

reset; touch "$PAUSE_FILE"
AUTOPI_INTAKE_JUDGE_DURING_PAUSE=true ZF_INTAKE_JUDGE_PER_PASS=1 ZF_INTAKE_JUDGE_PARALLEL=1 intake_judge_station_pass || fail 'the label-only pass under PAUSE failed'
[[ "$(cat "$JUDGE_CALLS")" == 1 ]] || fail 'the label-only pass under PAUSE did not judge its oldest candidate'
label_pass_summary="$(grep 'intake-judge done' "$LOG")"
[[ "$label_pass_summary" == *'judged=1 applied=1'* && "$label_pass_summary" == *'rc=0'* ]] || fail "the label-only pass under PAUSE did not report its applied label: $label_pass_summary"
timer_fixture="$fixture/pipeline-timer"
mkdir -p "$timer_fixture/bin" "$timer_fixture/repo/.zenoforge/systemd" "$timer_fixture/agent" "$timer_fixture/units" "$timer_fixture/state"
: > "$timer_fixture/repo/.zenoforge/systemd/pipeline-timers.list"
cat > "$timer_fixture/bin/systemctl" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$SYSTEMCTL_LOG"
for unit in "$@"; do :; done
case "${1:-} ${2:-}" in
  '--user daemon-reload') exit 0 ;;
  '--user is-enabled')
    if [[ -f "$UNIT_DIR/$unit" ]]; then
      if [[ -f "$TIMER_STATE_DIR/$unit.enabled" ]]; then printf 'enabled\n'; else printf 'disabled\n'; exit 1; fi
    else
      printf 'not-found\n'; exit 1
    fi
    ;;
  '--user is-active') [[ -f "$TIMER_STATE_DIR/$unit.active" ]] ;;
  '--user enable') touch "$TIMER_STATE_DIR/$unit.enabled" "$TIMER_STATE_DIR/$unit.active" ;;
  '--user start') touch "$TIMER_STATE_DIR/$unit.active" ;;
  *) exit 1 ;;
esac
STUB
chmod +x "$timer_fixture/bin/systemctl"
SYSTEMCTL_LOG="$timer_fixture/systemctl.log" TIMER_STATE_DIR="$timer_fixture/state" UNIT_DIR="$timer_fixture/units" \
AGENT_HOME="$timer_fixture/agent" ZF_HOME="$timer_fixture/agent" ZF_REPO_DIR="$timer_fixture/repo" \
ZF_CONFIG_ROOT="$timer_fixture/repo/.zenoforge" ZF_ENGINE_DIR="$engine_dir" ZF_REPO=example/repo \
SYSTEMD_USER_UNIT_DIR="$timer_fixture/units" LAUNCH_AGENTS_DIR="$timer_fixture/agents" \
MAC_AUTOPILOT_SUPERVISOR_DIR="$timer_fixture/supervisor" ZF_TIMERS=systemd ZF_UNIT_PREFIX=acme \
PATH="$timer_fixture/bin:$PATH" bash "$engine_dir/pipeline-timers.sh" > "$timer_fixture/output" 2>&1 \
  || fail 'the timer reconciler failed with a target timer-list override'
[[ -f "$timer_fixture/units/acme-intake-judge.timer" ]] || fail 'the target timer-list override omitted the mandatory intake judge timer'
grep -Fq -- '--user enable --now acme-intake-judge.timer' "$timer_fixture/systemctl.log" || fail 'the timer reconciler did not enable the mandatory intake judge timer'
grep -Fq 'Environment=AUTOPI_INTAKE_JUDGE_DURING_PAUSE=true' "$timer_fixture/units/acme-intake-judge.service" || fail 'the rendered judge service lost its PAUSE label-only setting'
grep -Fq "ExecStart=$timer_fixture/supervisor/autopi-live/scheduler.sh --intake-judge" "$timer_fixture/units/acme-intake-judge.service" || fail 'the rendered judge service does not call the normal station entrypoint'

# Six candidates, cap four, and two in flight: the four oldest are selected, the active count stays at two.
reset
ZF_INTAKE_JUDGE_PER_PASS=4 ZF_INTAKE_JUDGE_PARALLEL=2 intake_judge_station_pass || fail 'the bounded pass failed'
[[ "$(sort -n "$JUDGE_CALLS" | paste -sd, -)" == '1,2,3,4' ]] || fail "the pass did not judge the oldest four: $(cat "$JUDGE_CALLS")"
[[ "$(wc -l < "$JUDGE_CALLS" | tr -d ' ')" == 4 ]] || fail 'the pass judged more than its cap'
[[ "$(cat "$MAX_ACTIVE_FILE")" == 2 ]] || fail "parallelism was not bounded at two: $(cat "$MAX_ACTIVE_FILE")"
line="$(grep 'intake-judge done' "$LOG")"
[[ "$line" =~ intake-judge\ done\ secs=[0-9]+\ judged=4\ applied=4\ fallback=2\ deferred=2\ rc=0 ]] || fail "pass summary was wrong: $line"
[[ "$(wc -l < "$QUERY_CALLS" | tr -d ' ')" == 2 ]] || fail 'the station did not populate one candidate snapshot'
grep -Fq 'labels=ready-for-agent' "$QUERY_CALLS" || fail 'the station did not use the configured intake-label query'
[[ ! -s "$CONTEXT_CALLS" ]] || fail 'the station fetched dependency context that judging does not use'
# The next pass consumes the rest of that snapshot without another full candidate scan or a repeat judge.
ZF_INTAKE_JUDGE_PER_PASS=4 ZF_INTAKE_JUDGE_PARALLEL=2 intake_judge_station_pass || fail 'the cached follow-up pass failed'
[[ "$(sort -n "$JUDGE_CALLS" | paste -sd, -)" == '1,2,3,4,5,6' ]] || fail "the next pass repeated a judge or skipped candidates: $(cat "$JUDGE_CALLS")"
[[ "$(wc -l < "$QUERY_CALLS" | tr -d ' ')" == 2 ]] || fail 'the station rescanned candidates before its snapshot expired'

reset
jq -cn '[range(1;251) | {number:.,title:("issue " + tostring),body:"",state:"OPEN",
  labels:([{name:"ready-for-agent"}] + if . > 2 then [{name:"priority:normal"}] else [] end)}] | reverse' > "$CANDIDATE_FILE"
ZF_INTAKE_JUDGE_PER_PASS=2 ZF_INTAKE_JUDGE_PARALLEL=2 intake_judge_station_pass || fail 'the paginated pass failed'
[[ "$(sort -n "$JUDGE_CALLS" | paste -sd, -)" == '1,2' ]] || fail 'the station missed the two oldest unlabelled issues'
[[ "$(grep 'intake-judge done' "$LOG")" =~ judged=2\ applied=2 ]] || fail 'the paginated pass did not report both issues judged and applied'
[[ "$(wc -l < "$QUERY_CALLS" | tr -d ' ')" == 4 ]] || fail 'the station did not scan all three REST pages once'
[[ ! -s "$CONTEXT_CALLS" ]] || fail 'the station fetched dependency context that judging does not use'
ZF_INTAKE_JUDGE_PER_PASS=2 intake_judge_station_pass || fail 'the cached paginated follow-up pass failed'
[[ "$(wc -l < "$QUERY_CALLS" | tr -d ' ')" == 4 ]] || fail 'the station repeated the paginated scan before its snapshot expired'
[[ "$(sort -n "$JUDGE_CALLS" | paste -sd, -)" == '1,2' ]] || fail 'the cached pass repeated a judged issue'

# A held-provider deferral neither stamps nor consumes the snapshot row; the next pass retries it.
reset; JUDGE_MODE=defer
ZF_INTAKE_JUDGE_PER_PASS=1 ZF_INTAKE_JUDGE_PARALLEL=1 intake_judge_station_pass || fail 'the held-provider pass failed'
[[ "$(cat "$JUDGE_CALLS")" == 1 ]] || fail 'the held-provider pass did not judge its oldest candidate'
[[ ! -e "$A/intake-skip-noted.tsv" ]] || fail 'the held-provider candidate received a cooldown stamp'
jq -e '[.rows[].number] | index(1) != null' "$A/.intake-judge-candidates.json" >/dev/null \
  || fail 'the held-provider candidate was consumed'
JUDGE_MODE=apply
ZF_INTAKE_JUDGE_PER_PASS=1 ZF_INTAKE_JUDGE_PARALLEL=1 intake_judge_station_pass || fail 'the post-hold retry pass failed'
[[ "$(cat "$JUDGE_CALLS")" == $'1\n1' ]] || fail 'the next pass did not retry the held-provider candidate'
jq -e '[.rows[].number] | index(1) == null' "$A/.intake-judge-candidates.json" >/dev/null \
  || fail 'the successful retry did not consume its candidate'

# A live claim excludes that issue; the remaining oldest issues still run.
reset
mkdir -p "$A/.intake-judge-claims/1"; printf '%s\ttest\n' "$(date +%s)" > "$A/.intake-judge-claims/1/start"
ZF_INTAKE_JUDGE_PER_PASS=6 ZF_INTAKE_JUDGE_PARALLEL=2 intake_judge_station_pass || fail 'the claimed-issue pass failed'
! grep -qx 1 "$JUDGE_CALLS" || fail 'a held claim was judged'
[[ "$(grep 'intake-judge done' "$LOG")" =~ deferred=1\ rc=0 ]] || fail 'a held claim was not reported as deferred'

# The existing six-hour stamp removes its issue before the pass cap is counted.
reset
jq -c '. + [{number:10,title:"cooldown",body:"",state:"OPEN",labels:[]}]' "$CANDIDATE_FILE" > "$CANDIDATE_FILE.tmp" && mv -f "$CANDIDATE_FILE.tmp" "$CANDIDATE_FILE"
intake_skip_stamp 10 'intake priority label not applied'
ZF_INTAKE_JUDGE_PER_PASS=10 ZF_INTAKE_JUDGE_PARALLEL=4 intake_judge_station_pass || fail 'the cooldown pass failed'
[[ "$(sort -n "$JUDGE_CALLS" | paste -sd, -)" == '1,2,3,4,5,6' ]] || fail 'the station ignored the existing cooldown'
[[ "$(grep 'intake-judge done' "$LOG")" =~ judged=6\ applied=6\ fallback=2\ deferred=0\ rc=0 ]] || fail 'filtered candidate counts were wrong'

# A claim older than the station kill timeout is atomically reclaimed.
reset
mkdir -p "$A/.intake-judge-claims/1"; printf '%s\ttest\n' "$(( $(date +%s) - 1201 ))" > "$A/.intake-judge-claims/1/start"
ZF_INTAKE_JUDGE_PER_PASS=1 ZF_INTAKE_JUDGE_PARALLEL=1 intake_judge_station_pass || fail 'the stale-claim pass failed'
grep -qx 1 "$JUDGE_CALLS" || fail 'an expired claim was not reclaimed'
[[ ! -e "$A/.intake-judge-claims/1" ]] || fail 'the finished call left its claim behind'

# A fresh station epoch suppresses the full tick's in-intake fallback.
reset
date +%s > "$A/.intake-judge-epoch"
intake_priority_open_unlabelled_candidates '' '' <<<"$(jq -cn '{number:77,title:"tick candidate",body:"",state:"OPEN",labels:[]}')" >/dev/null
[[ ! -s "$JUDGE_CALLS" ]] || fail 'a fresh epoch did not suppress the tick judge'

# If the tick already owns a candidate from the station snapshot, its shared judge call consumes the row.
reset
intake_judge_station_raw_candidates >/dev/null || fail 'the overlap fixture could not create a station snapshot'
intake_priority_open_unlabelled_candidates '' '' <<<"$(jq -cn '{number:1,title:"tick candidate",body:"",state:"OPEN",labels:[]}')" >/dev/null
[[ "$(cat "$JUDGE_CALLS")" == 1 ]] || fail 'the stale-station tick did not judge its candidate'
jq -e '[.rows[].number] | index(1) == null' "$A/.intake-judge-candidates.json" >/dev/null || fail 'the tick left its judged issue in the station snapshot'
ZF_INTAKE_JUDGE_PER_PASS=1 ZF_INTAKE_JUDGE_PARALLEL=1 intake_judge_station_pass || fail 'the post-tick station pass failed'
[[ "$(sort -n "$JUDGE_CALLS" | paste -sd, -)" == '1,2' ]] || fail 'the station repeated the tick judge from its stale snapshot'

# A tick that finishes while the station query is in flight cannot be reintroduced by the fresh snapshot.
reset; QUERY_OVERLAP=true
ZF_INTAKE_JUDGE_PER_PASS=1 ZF_INTAKE_JUDGE_PARALLEL=1 intake_judge_station_pass || fail 'the in-flight refresh overlap pass failed'
[[ "$(sort -n "$JUDGE_CALLS" | paste -sd, -)" == '1,2' ]] || fail 'the station refresh reintroduced a tick-judged issue'
jq -e '[.rows[].number] | index(1) == null' "$A/.intake-judge-candidates.json" >/dev/null || fail 'the refreshed station cache retained the tick-judged issue'

# Disabled-key skips keep #1206's no-stamp behavior.
reset; JUDGE_MODE=skip
ZF_INTAKE_JUDGE_PER_PASS=1 ZF_INTAKE_JUDGE_PARALLEL=1 intake_judge_station_pass || fail 'the skipped pass failed'
[[ ! -e "$A/intake-skip-noted.tsv" ]] || fail 'a missing-key skip was stamped'

# PAUSE and an invalid state schema stop external work but still leave the epoch and pass line.
reset; touch "$PAUSE_FILE"
intake_judge_station_pass || fail 'a paused pass returned nonzero'
[[ ! -s "$JUDGE_CALLS" && -s "$A/.intake-judge-epoch" ]] || fail 'a paused pass judged or left no epoch'
[[ "$(grep 'intake-judge done' "$LOG")" =~ rc=0 ]] || fail 'a paused pass did not log its completion'
reset; SCHEMA_OK=false
rc=0; intake_judge_station_pass || rc=$?
[[ "$rc" == 2 && ! -s "$JUDGE_CALLS" ]] || fail 'an invalid schema pass made an external call'
[[ "$(grep 'intake-judge done' "$LOG")" =~ rc=2 ]] || fail 'an invalid schema pass did not log its refusal'
SCHEMA_OK=true

# Simultaneous non-applied results serialize the read-modify-write and retain every cooldown row.
reset; JUDGE_MODE=fail
ZF_INTAKE_JUDGE_PER_PASS=6 ZF_INTAKE_JUDGE_PARALLEL=4 intake_judge_station_pass || fail 'the parallel stamping pass failed'
[[ "$(awk -F'\t' '{print $1}' "$A/intake-skip-noted.tsv" | awk '{print $1}' | sort -n | paste -sd, -)" == '1,2,3,4,5,6' ]] \
  || fail "parallel stamp writes lost rows: $(cat "$A/intake-skip-noted.tsv")"

# The station route bypasses config reconciliation, and loop.sh launches the detached station on the requested cadence and timeout.
grep -Fq -- '--intake-judge) SCHED_STATION=true; intake_judge_station_tick ;;' "$engine_dir/mac-autopilot/scheduler.sh" || fail 'scheduler.sh does not route --intake-judge'
grep -Fq '"${1:-}" != --intake-judge' "$engine_dir/mac-autopilot/scheduler.sh" || fail 'the station would reconcile runtime config'
grep -Fq '"${AUTOPI_INTAKE_JUDGE_KILL_SECONDS:-1200}" bash "$LIVE/scheduler.sh" --intake-judge' "$engine_dir/mac-autopilot/loop.sh" || fail 'loop.sh does not apply the station kill timeout'
grep -Fq 'Environment=AUTOPI_INTAKE_JUDGE_DURING_PAUSE=true' "$engine_dir/systemd/templates/zenoforge-intake-judge.service.in" || fail 'the dedicated judge service does not allow label-only passes under PAUSE'
grep -Fq 'ExecStart=@LIVE@/scheduler.sh --intake-judge' "$engine_dir/systemd/templates/zenoforge-intake-judge.service.in" || fail 'the dedicated judge service does not run the normal station entrypoint'
grep -Fq 'OnActiveSec=1min' "$engine_dir/systemd/zenoforge-intake-judge.timer" || fail 'the dedicated judge timer does not start after one minute'
grep -Fq 'OnUnitActiveSec=1min' "$engine_dir/systemd/zenoforge-intake-judge.timer" || fail 'the dedicated judge timer does not repeat every minute'
grep -Fq 'zenoforge-intake-judge.timer - timer-alerted-zenoforge-intake-judge.timer' "$engine_dir/systemd/pipeline-timers.list" || fail 'the dedicated judge timer is not managed by the pipeline timer reconciler'

reset
jq -cn '[{number:3580,title:"needs-advisor bug without priority",body:"",state:"OPEN",labels:[{name:"bug"},{name:"needs-advisor"}]}]' > "$CANDIDATE_FILE"
dispatch_after_priority() (
  source "$engine_dir/lib.d/dispatch-gates.sh"
  source "$engine_dir/issue-pipeline-advisor.sh"
  ZF_ENGINE_DIR="$engine_dir" ZF_REPO_DIR="$fixture/repo" ZF_CONFIG_ROOT="$fixture/repo"
  ADVISOR_RUNTIME_MAX_SEC=60 UNIT_PREFIX_TRANSIENT=zf
  ZF_ADVISOR_BATCH_UNIT_ENV=()
  NEEDS_ADVISOR_IDS=3580 ADVISOR_QUEUE_SNAPSHOT="$priority_snapshot"
  zf_advisor_batch_runner() { printf '%s\n' "$ZF_INTAKE_PRIORITY_SCRIPT"; }
  pipeline_advisor_issue_skip_inflight() { return 1; }
  hand_agent_issue_is_live_owned() { return 1; }
  issue_spend_budget_status() { printf 'clear\t0\t0\n'; }
  ensure_issue_roadmap_parent_for_dispatch() { return 0; }
  agent_memory_floor_allows() { return 0; }
  stage_unit_active() { return 1; }
  coord_new_owner() { printf 'fixture-owner'; }
  pipeline_batch_claim_acquire() { return 0; }
  pipeline_batch_claim_keep() { :; }
  pipeline_batch_launch() { printf 'dispatch:%s\n' "$2"; }
  dispatch_advisor_batch 0
)
priority_snapshot="$(jq -c '[.[] | select(.number == 3580)]' "$CANDIDATE_FILE")"
dispatch_output="$(dispatch_after_priority)"
[[ -z "$dispatch_output" ]] || fail "the advisor dispatched an unclassified needs-advisor issue: $dispatch_output"
ZF_INTAKE_JUDGE_PER_PASS=1 ZF_INTAKE_JUDGE_PARALLEL=1 intake_judge_station_pass || fail 'the needs-advisor judge pass failed'
[[ "$(cat "$JUDGE_CALLS")" == 3580 ]] || fail 'the needs-advisor bug was not judged before advisor dispatch'
grep -Fq 'labels=needs-advisor' "$QUERY_CALLS" || fail 'the station snapshot did not query needs-advisor issues'
grep -Fq 'intake-priority: applied issue=#3580 priority=normal' "$LOG" || fail 'the needs-advisor bug did not receive a priority'
priority_snapshot="$(jq -c '[.[] | select(.number == 3580)]' "$CANDIDATE_FILE")"
jq -e 'any(.[]; .number == 3580 and any(.labels[]?; .name == "priority:normal"))' <<<"$priority_snapshot" >/dev/null \
  || fail 'the advisor snapshot did not contain the priority written by the judge'
dispatch_output="$(dispatch_after_priority)"
[[ "$dispatch_output" == 'dispatch:3580' ]] || fail "the advisor did not receive the issue after the judge wrote its priority: $dispatch_output"

echo 'intake-judge-station.test.sh: pass (oldest-first cap, cached snapshot, tick overlap, refresh race, parallel bound, claims, freshness fallback, no-stamp skip and concurrent cooldown writes)'
