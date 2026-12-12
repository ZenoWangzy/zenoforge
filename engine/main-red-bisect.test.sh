#!/usr/bin/env bash
# Main-red validation bisect lifecycle (#4356, #4477), driven through the tick's
# post-dispatch maintenance entry point against a real git fixture (bare
# origin + clone) and fake gh behind engine/gh-shim. Asserts actions:
# the same-SHA rerun, the source-workflow midpoint probe on a train ref,
# both bisect bounds, the revert PR, reopened ticket and ledger requeue,
# merges held through the revert's red Postsubmit, and the flaky path.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/." && pwd -P)/test-env.sh"

test_root="${test_env_root:?}"
trap 'rm -rf -- "$test_root" "$test_env_root"' EXIT

SCRIPT_DIR="$(cd "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO="test/repo"
export REPO
DRY_RUN=0
AGENT_DRY_RUN=0
export DRY_RUN AGENT_DRY_RUN

FAILED=0
assert_contains() {
  local desc="$1" haystack="$2" needle="$3" failure_log="${4:-}"
  if [[ "$haystack" == *"$needle"* ]]; then
    printf 'ok - %s\n' "$desc"
  else
    printf 'not ok - %s (expected to find [%s])\n' "$desc" "$needle" >&2
    if (( $# >= 4 )); then
      printf 'captured log:\n%s\n' "$failure_log" >&2
    fi
    FAILED=1
  fi
}
assert_not_contains() {
  local desc="$1" haystack="$2" needle="$3"
  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'ok - %s\n' "$desc"
  else
    printf 'not ok - %s (expected NOT to find [%s])\n' "$desc" "$needle" >&2
    FAILED=1
  fi
}
assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    printf 'ok - %s\n' "$desc"
  else
    printf 'not ok - %s (expected [%s], got [%s])\n' "$desc" "$expected" "$actual" >&2
    FAILED=1
  fi
}

# --- git fixture: green G, one clean commit, a culprit, then the red tip.
# The first midpoint is red; the next midpoint is green, exercising both
# bounds before the culprit is selected.
origin="$test_root/origin.git"
repo="$test_root/repo"
git init -q -b main --bare "$origin"
git init -q -b main "$repo"
git -C "$repo" remote add origin "$origin"
git -C "$repo" config user.name 'Fixture'
git -C "$repo" config user.email fixture@example.test
COMMIT_COUNT=0
commit() {
  local msg="$1"
  COMMIT_COUNT=$((COMMIT_COUNT + 1))
  printf '%s\n' "$msg" > "$repo/fixture-$COMMIT_COUNT.txt"
  git -C "$repo" add -A
  git -C "$repo" commit -q -m "$msg"
}
commit "base"
GREEN_SHA="$(git -C "$repo" rev-parse HEAD)"
commit "chore: clean one"
GREEN_MID_SHA="$(git -C "$repo" rev-parse HEAD)"
commit "fix(#4102): culprit"
CULPRIT_SHA="$(git -C "$repo" rev-parse HEAD)"
commit "chore: red tip"
RED_SHA="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" push -q origin main
export ZF_REPO_DIR="$repo" ZF_REPO="$REPO"

# --- fake gh behind the real gh-shim guard chain
FAKE_BIN="$test_root/fake-bin"
mkdir -p "$FAKE_BIN" "$test_root/gh-state"
export FAKE_GH_STATE="$test_root/gh-state"
export PATH="$SCRIPT_DIR/gh-shim:$FAKE_BIN:$PATH"
export ZF_GH_REAL_CLI="$FAKE_BIN/gh"
cat > "$FAKE_BIN/gh" <<'GH'
#!/usr/bin/env bash
state="${FAKE_GH_STATE:?}"
printf '%s\n' "$*" >> "$state/calls.log"
api_path=""
api_include=0
for arg in "$@"; do [[ "$arg" != --include ]] || api_include=1; done
api_response() {
  if [ "$api_include" = 1 ]; then printf 'HTTP/1.1 200 OK\n\n'; fi
  printf '%s\n' "$1"
}
if [ "${1:-}" = api ]; then
  for arg in "$@"; do case "$arg" in repos/*) api_path="$arg"; break ;; esac; done
fi
if [ "${1:-}" = api ]; then
  case "$api_path" in
    repos/*/actions/workflows/ci.yml/runs?*) body="$(cat "$state/completed-runs.json")" ;;
    repos/*/actions/workflows/pipeline-suites.yml/runs?*) body="$(cat "$state/pipeline-suites-runs.json")" ;;
    repos/*/actions/workflows/engine-tests.yml/runs?*) body="$(cat "$state/engine-test-runs.json")" ;;
    repos/*/actions/runs?head_sha=*)
      sha="${api_path#*head_sha=}"; sha="${sha%%&*}"
      body="$(jq -cn --argjson runs "$(cat "$state/per-sha-runs.json")" --arg sha "$sha" \
        '{workflow_runs: ($runs[$sha] // [])}')"
      ;;
    repos/*/issues) body='[[]]' ;;
    repos/*/issues/*/sub_issues) body='{}' ;;
    repos/*/issues/9001)
      if [ "${FAKE_ROADMAP_BAD_ID:-0}" = 1 ]; then body='{"id":900100}'; else body='900100'; fi
      ;;
    repos/*/issues/*) body='{"id":900100}' ;;
    *) body='{}' ;;
  esac
  api_response "$body"
  exit 0
fi
case "${1:-} ${2:-}" in
  "label list") printf '%s\n' pipeline-system ready-for-agent auto-filed incident ; exit 0 ;;
  "label create") exit 0 ;;
  "issue create")
    printf '%s\n' "$*" >> "$state/actions.log"
    body_file=""
    previous=""
    for arg in "$@"; do
      [[ "$previous" != --body-file ]] || body_file="$arg"
      previous="$arg"
    done
    [ -n "$body_file" ] && cp "$body_file" "$state/created-issue-body"
    printf 'https://github.com/test/repo/issues/9001\n'
    exit 0 ;;
  "run rerun") printf 'rerun %s\n' "$3" >> "$state/actions.log"; exit 0 ;;
  "workflow run")
    if [ "${FAKE_FAIL_WORKFLOW_DISPATCH:-0}" = 1 ]; then printf '%s\n' "${FAKE_GH_WORKFLOW_ERROR:-fake workflow dispatch failed}" >&2; exit 1; fi
    printf 'dispatch %s %s %s\n' "$3" "$7" "${9#source_sha=}" >> "$state/actions.log"
    exit 0 ;;
  "run view")
    if [[ " $* " == *" --log-failed "* ]]; then
      cat "$state/run-$3.log"
      exit 0
    fi
    printf '%s\n' "$*" >> "$state/run-view-calls"
    run_view='{"headSha":"0123456789012345678901234567890123456789","attempt":1,"status":"completed","conclusion":"failure","jobs":[{"name":"Pipeline suites focused","status":"completed","conclusion":"success","steps":[{"name":"Run focused pipeline suites","conclusion":"failure"}]}]}'
    if [[ " $* " == *" -q .jobs "* ]]; then jq -c '.jobs' <<< "$run_view"; else printf '%s\n' "$run_view"; fi
    exit 0 ;;
  "pr create")
    count=0
    [ ! -r "$state/pr-create-count" ] || count="$(cat "$state/pr-create-count")"
    count=$((count + 1))
    printf '%s\n' "$count" > "$state/pr-create-count"
    if [ "$count" -eq 1 ] && [ "${FAKE_FAIL_FIRST_PR_CREATE:-0}" = 1 ]; then exit 1; fi
    printf 'https://github.com/test/repo/pull/6001\n'
    exit 0 ;;
  "pr view")
    case "$*" in
      *"--json state -q .state"*)
        case "$3" in
          6001) printf '%s\n' "${FAKE_REVERT_PR_STATE:-OPEN}" ;;
          *) printf 'OPEN\n' ;;
        esac
        exit 0 ;;
    esac
    ;;
  "issue view")
    if [[ " $* " == *" --json state,body "* ]]; then
      jq -cn --arg state "${FAKE_ISSUE_STATE:-CLOSED}" --rawfile body "$state/incident-issue-body" \
        '{state:$state,body:$body}'
    elif [[ " $* " == *" --json number,title,body,state,labels "* ]]; then
      jq -cn --argjson number "$3" --rawfile body "$state/created-issue-body" \
        '{number:$number,title:"Main red streak incident",body:$body,state:"OPEN",labels:[{name:"pipeline-system"},{name:"ready-for-agent"}]}'
    else
      printf '%s\n' "${FAKE_ISSUE_STATE:-CLOSED}"
    fi
    exit 0 ;;
  "issue reopen") printf 'reopen %s\n' "$3" >> "$state/actions.log"; exit 0 ;;
  "issue edit")
    printf 'edit %s %s\n' "$3" "$*" >> "$state/actions.log"
    body_file=""
    previous=""
    for arg in "$@"; do
      [[ "$previous" != --body-file ]] || body_file="$arg"
      previous="$arg"
    done
    [[ -z "$body_file" ]] || cp "$body_file" "$state/incident-issue-body"
    exit 0 ;;
  "issue comment")
    issue_number="$3"
    body_file=""
    while (($#)); do
      if [ "$1" = --body-file ]; then body_file="$2"; break; fi
      shift
    done
    printf 'issue comment %s\n' "$issue_number" >> "$state/actions.log"
    if [ -n "$body_file" ]; then
      cat "$body_file" >> "$state/actions.log"
      cat "$body_file" >> "$state/incident-issue-comments"
    fi
    exit 0 ;;
  "pr list")
    if [[ " $* " == *" --json number,files "* ]]; then cat "$state/open-prs.json"; fi
    exit 0 ;;
esac
exit 0
GH
chmod +x "$FAKE_BIN/gh"
: > "$FAKE_GH_STATE/actions.log"
printf '{}' > "$FAKE_GH_STATE/per-sha-runs.json"
printf '{"workflow_runs":[]}\n' > "$FAKE_GH_STATE/pipeline-suites-runs.json"
printf '{"workflow_runs":[]}\n' > "$FAKE_GH_STATE/engine-test-runs.json"
printf 'Prior issue context.\n' > "$FAKE_GH_STATE/incident-issue-body"
: > "$FAKE_GH_STATE/incident-issue-comments"
printf '[]\n' > "$FAKE_GH_STATE/open-prs.json"

main_runs() { # <green-conclusion> <red-conclusion> [red run_attempt] -> completed-runs.json
  jq -cn --arg green "$GREEN_SHA" --arg red "$RED_SHA" \
    --arg gc "${1:-success}" --arg rc "${2:-failure}" --argjson ra "${3:-1}" \
    '{workflow_runs:[
      {id:400,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:$gc,created_at:"2026-10-27T09:00:00Z"},
      {id:501,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:$rc,run_attempt:$ra,created_at:"2026-10-27T10:00:00Z"}]}'
}
# Set the per-SHA run history for one SHA (write is tmp+mv so a caller can
# never redirect-read the same file into truncation).
probe_runs() { # <sha> <status> <conclusion> [workflow]
  local tmp workflow="${4:-ci.yml}"
  tmp="$(mktemp)"
  jq -cn --arg sha "$1" --arg status "$2" --arg conclusion "$3" --arg workflow "$workflow" \
    --argjson existing "$(cat "$FAKE_GH_STATE/per-sha-runs.json")" \
    '$existing * {($sha): [{id:601,head_sha:$sha,head_branch:"train/bisect-fixture",event:"workflow_dispatch",path:(".github/workflows/" + $workflow),status:$status,conclusion:(if $status == "completed" then $conclusion else null end),created_at:"2026-10-27T11:00:00Z"}]}' \
    > "$tmp" && mv -f -- "$tmp" "$FAKE_GH_STATE/per-sha-runs.json"
}

main_runs > "$FAKE_GH_STATE/completed-runs.json"

source "$SCRIPT_DIR/lib.sh"
source "$SCRIPT_DIR/issue-pipeline-slices.sh"
MAIN_RED_MAX_RUN_AGE_SECONDS=$((10 * 365 * 86400)) # the fixtures carry fixed dates; the age bound has its own case below
export GH_KEY_CACHE_DIR="$test_root/main-red-run-cache"
: > "$FAKE_GH_STATE/run-view-calls"
focused_result=0
main_red_focused_suite_step_failed 501 1 || focused_result=1
assert_eq "focused failure fixture is recognized" 0 "$focused_result"
focused_result=0
main_red_focused_suite_step_failed 501 1 || focused_result=1
assert_eq "cached focused failure is recognized" 0 "$focused_result"
assert_eq "completed focused run jobs are fetched once per attempt" 1 "$(wc -l < "$FAKE_GH_STATE/run-view-calls")"

big_runs="$(jq -cn '{workflow_runs:[range(0;400) | {id:.,head_sha:"x",status:"completed",conclusion:"success",created_at:"2026-11-07T00:00:00Z",padding:("y"*1000)}]}')"
assert_eq "a run list over the argv limit still reads" 800 \
  "$(ci_main_completed_push_runs() { printf '%s\n' "$big_runs"; }; main_red_completed_runs | jq '.workflow_runs | length')"
# Run the tick-owned maintenance loop from its durable resume point. The
# other maintenance owners are quiet fixtures; main-red is the real sweep.
eval "$(sed -n '/^maintenance_record_deferred_step() {/,/^}/p; /^maintenance_scheduler_log() {/,/^}/p; /^maintenance_clear_deferred_step() {/,/^}/p; /^maintenance_now_epoch_ms() {/,/^}/p; /^maintenance_set_optional_deadline() {/,/^}/p; /^maintenance_restore_slice_deadline() {/,/^}/p; /^maintenance_defer_optional_step() {/,/^}/p; /^maintenance_run_optional_step() {/,/^}/p; /^run_post_dispatch_maintenance() {/,/^}/p' "$SCRIPT_DIR/issue-pipeline.sh")"
profile_mark() { :; }
checks_blocked_sweep() { :; }
hold_sweep() { :; }
supervisor_hold_sweep() { :; }
reconcile_maintainer_outcomes() { :; }
flush_maintainer_outcome_digest() { :; }
read_needs_info_email_replies() { :; }
sweep_reopened_issues() { :; }
sweep_blocking_issue_roots() { OPEN_ISSUE_BLOCKER_GRAPH_STATUS=available; }
sweep_unlabeled_issues() { :; }
reconcile_needs_info_issues() { :; }
is_on_hold() { return 1; }
recut_parent_has_open_child() { return 3; }
roadmap_ensure_issue_parent() { :; }
IMPLEMENT_TICK_ID=main-red-fixture
TICK_UNIT_TIMEOUT_SECONDS=1200
MAINTENANCE_STEP_RESERVE_SECONDS=240
maintenance_tick() {
  mkdir -p "$AGENT_HOME/night"
  printf 'main-red-bisect\n' > "$AGENT_HOME/night/maintenance-resume"
  SECONDS=0
  run_post_dispatch_maintenance
}

# Outward-effect recorders replace the network/notify surfaces.
EVENTS="$test_root/events.log"
: > "$EVENTS"
supervisor_inbox_append() { printf 'event %s\n' "$*" >> "$EVENTS"; }
STATE_DIR="$AGENT_HOME/state"
mkdir -p "$STATE_DIR"

session_json() { jq -c . "$AGENT_HOME/main-red/$RED_SHA.json" 2>/dev/null || echo '{}'; }

# A deleted workflow keeps a failed last run for ever: an old red with no session starts nothing.
MAIN_RED_MAX_RUN_AGE_SECONDS=86400
maintenance_tick
assert_eq "an old red opens no session" null "$(session_json | jq -r .status)"
if grep -q 'rerun 501' "$FAKE_GH_STATE/actions.log" 2>/dev/null; then OLD_RED=reran; else OLD_RED=quiet; fi
assert_eq "an old red requests no rerun" quiet "$OLD_RED"
fresh_run="$(jq -cn --arg now "$(date -u +%FT%TZ)" '{created_at:$now}')"
if main_red_run_is_current "$fresh_run"; then FRESH=current; else FRESH=old; fi
assert_eq "a fresh run is current" current "$FRESH"
if main_red_run_is_current '{}'; then NO_DATE=current; else NO_DATE=old; fi
assert_eq "a run with no date is not current" old "$NO_DATE"
MAIN_RED_MAX_RUN_AGE_SECONDS=$((10 * 365 * 86400))

# Tick 1: the red appears; the same-SHA rerun (flaky check) is requested.
red_check_cache="$(gh_key_cache_file "check-runs:$REPO:$RED_SHA")"
mkdir -p -- "${red_check_cache%/*}"
{ date +%s; printf '%s' '{"total_count":1,"check_runs":[{"status":"completed"}]}'; } > "$red_check_cache"
maintenance_tick
assert_contains "tick 1 requests the one same-SHA rerun" "$(cat "$FAKE_GH_STATE/actions.log")" "rerun 501"
assert_eq "tick 1 opens a rerun-requested session" rerun-requested "$(session_json | jq -r .status)"
[[ ! -e "$red_check_cache" ]] || { printf 'not ok - successful same-SHA rerun kept completed check-run cache\n' >&2; FAILED=1; }

# Tick 2: the rerun finished red; the bisect window opens. The bound stops new sessions only: this one is older than it and still advances.
main_runs failure failure 2 > "$FAKE_GH_STATE/completed-runs.json"
MAIN_RED_MAX_RUN_AGE_SECONDS=86400
maintenance_tick
MAIN_RED_MAX_RUN_AGE_SECONDS=$((10 * 365 * 86400))
assert_eq "tick 2 moves to bisecting after the rerun stayed red" bisecting "$(session_json | jq -r .status)"

# Tick 3: the first midpoint is the culprit and has no verdict yet; the tick
# dispatches ci.yml Postsubmit on it via workflow_dispatch from a train ref.
maintenance_tick
ACTIONS="$(cat "$FAKE_GH_STATE/actions.log")"
assert_contains "tick 3 dispatches a midpoint Postsubmit probe" "$ACTIONS" \
  "dispatch ci.yml train/bisect-${RED_SHA:0:12} $CULPRIT_SHA"
assert_contains "the train ref for the probe was pushed" \
  "$(git -C "$origin" for-each-ref --format='%(refname:short)' refs/heads/)" "train/bisect-${RED_SHA:0:12}"
# While the culprit is unknown, merging is stopped: the gate is closed.
if main_merge_clear >/dev/null 2>&1; then GATE3=clear; else GATE3=held; fi
assert_eq "merging is stopped while the bisect has no culprit" held "$GATE3"

# An in-flight midpoint is held without a duplicate dispatch.
probe_runs "$CULPRIT_SHA" in_progress ""
maintenance_tick
assert_eq "pending midpoint keeps the same probe in flight" "$CULPRIT_SHA" "$(session_json | jq -r '.probe.sha')"
assert_eq "pending midpoint is not dispatched again" 1 "$(grep -c '^dispatch ' "$FAKE_GH_STATE/actions.log")"

# Tick 5: the red midpoint narrows the upper bound.
probe_runs "$CULPRIT_SHA" completed failure
maintenance_tick
# Tick 6 dispatches the clean midpoint; tick 7 observes its green verdict.
maintenance_tick
assert_contains "tick 6 dispatches the next midpoint" "$(cat "$FAKE_GH_STATE/actions.log")" \
  "dispatch ci.yml train/bisect-${RED_SHA:0:12} $GREEN_MID_SHA"
probe_runs "$GREEN_MID_SHA" completed success
maintenance_tick
maintenance_tick
assert_eq "tick 8 has selected the culprit" "$CULPRIT_SHA" "$(session_json | jq -r .culprit)"

# Tick 9's PR-create call fails after the branch push; tick 10 reuses that
# exact branch SHA, opens the PR, reopens the ticket and requeues its ledger.
jq -cn '{state:"awaiting-release",attempts:3,model_policy:{unit:"release",step:"production",history:[]}}' \
  > "$STATE_DIR/4102.json"
FAKE_FAIL_FIRST_PR_CREATE=1 maintenance_tick
BRANCH_SHA_AFTER_FAILED_CREATE="$(git --git-dir="$origin" rev-parse "refs/heads/agent/revert-main-4102-${CULPRIT_SHA:0:12}")"
assert_eq "failed PR creation leaves the original revert branch available" culprit-found "$(session_json | jq -r .status)"
maintenance_tick
BRANCH_SHA_AFTER_RETRY="$(git --git-dir="$origin" rev-parse "refs/heads/agent/revert-main-4102-${CULPRIT_SHA:0:12}")"
assert_eq "retry reuses the pushed revert SHA" "$BRANCH_SHA_AFTER_FAILED_CREATE" "$BRANCH_SHA_AFTER_RETRY"
assert_eq "tick 10 records an open revert PR" revert-open "$(session_json | jq -r .status)"
assert_contains "the revert branch was pushed" \
  "$(git -C "$origin" for-each-ref --format='%(refname:short)' refs/heads/)" \
  "agent/revert-main-4102-${CULPRIT_SHA:0:12}"
CALLS="$(cat "$FAKE_GH_STATE/actions.log")"
assert_contains "the culprit's ticket gets the bisect evidence" "$CALLS" "issue comment 4102"
assert_contains "the evidence names the culprit commit" "$CALLS" "$CULPRIT_SHA"
assert_contains "the evidence links the revert PR" "$CALLS" "#6001"
assert_contains "the closed ticket is reopened" "$CALLS" "reopen 4102"
REVERT_SHA="$(session_json | jq -r .revert_head)"
assert_contains "the original ticket gets a persisted incident class" "$(cat "$FAKE_GH_STATE/incident-issue-comments")" \
  "zf-revert-incident-class:v1:$REVERT_SHA:"
assert_eq "incident recording leaves the issue body untouched" 'Prior issue context.' \
  "$(<"$FAKE_GH_STATE/incident-issue-body")"
assert_contains "the original ticket gets the incident label" "$CALLS" "--add-label incident"
INCIDENT_RECORD="$(grep -o "zf-revert-incident-class:v1:$REVERT_SHA:[A-Za-z0-9+/=]*" \
  "$FAKE_GH_STATE/incident-issue-comments" | cut -d: -f4 | base64 -d)"
assert_eq "the incident class stores the original ticket" 4102 "$(jq -r .issue <<< "$INCIDENT_RECORD")"
assert_eq "the incident class stores the culprit SHA" "$CULPRIT_SHA" "$(jq -r .culprit_sha <<< "$INCIDENT_RECORD")"
assert_eq "the incident class stores the confirmed revert SHA" "$REVERT_SHA" "$(jq -r .revert_sha <<< "$INCIDENT_RECORD")"
assert_eq "the incident class stores the failed run id" 501 "$(jq -r .run_id <<< "$INCIDENT_RECORD")"
assert_eq "the incident class stores the changed source path" fixture-3.txt "$(jq -r '.source_paths[0]' <<< "$INCIDENT_RECORD")"
assert_eq "the issue ledger returns to implementation" ready-for-agent "$(jq -r .state "$STATE_DIR/4102.json")"
assert_eq "the issue ledger resets the implement attempt budget" 0 "$(jq -r .attempts "$STATE_DIR/4102.json")"
# Naming a culprit does not open the ordinary merge gate; only the revert PR
# can pass until a later Postsubmit on the reverted main is green.
if main_merge_clear >/dev/null 2>&1; then GATE7=clear; else GATE7=held; fi
assert_eq "ordinary merges stay held while the revert PR is open" held "$GATE7"

# Tick 11: the revert PR merged, but the old red still holds ordinary merges.
FAKE_REVERT_PR_STATE=MERGED maintenance_tick
assert_eq "tick 10 records the merged revert" reverted "$(session_json | jq -r .status)"
if main_merge_clear >/dev/null 2>&1; then GATE8=clear; else GATE8=held; fi
assert_eq "ordinary merges stay held until the revert Postsubmit is green" held "$GATE8"
git -C "$repo" -c user.name='Fixture' -c user.email=fixture@example.test revert --no-edit "$CULPRIT_SHA" >/dev/null
REVERTED_MAIN_SHA="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" push -q origin main
jq -cn --arg green "$REVERTED_MAIN_SHA" --arg red "$RED_SHA" \
  '{workflow_runs:[
    {id:400,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-27T10:00:00Z"},
    {id:700,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T12:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
maintenance_tick
if main_merge_clear >/dev/null 2>&1; then GATE_GREEN=clear; else GATE_GREEN=held; fi
assert_eq "later green Postsubmit releases ordinary merges" clear "$GATE_GREEN"
assert_not_contains "no supervisor event fired on the happy path" "$(cat "$EVENTS")" "event main-red-bisect"

# --- Revert then red: a red after the landed revert alerts once, opens no rerun or second revert, and keeps the gate held.
commit "chore: after the revert"
AFTER_REVERT_SHA="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" push -q origin main
: > "$FAKE_GH_STATE/actions.log"
: > "$FAKE_GH_STATE/calls.log"
: > "$EVENTS"
jq -cn --arg green "$REVERTED_MAIN_SHA" --arg red "$RED_SHA" --arg after "$AFTER_REVERT_SHA" \
  '{workflow_runs:[
    {id:400,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-27T10:00:00Z"},
    {id:700,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T12:00:00Z"},
    {id:703,head_sha:$after,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-27T13:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
maintenance_tick
maintenance_tick
assert_eq "a red after the revert is recorded unattributed" unattributed \
  "$(jq -r .status "$AGENT_HOME/main-red/$AFTER_REVERT_SHA.json")"
assert_eq "a red after the revert sends one escalation event" 1 \
  "$(grep -c 'status=unattributed reason=red-after-revert' "$EVENTS")"
assert_not_contains "a red after the revert requests no rerun" "$(cat "$FAKE_GH_STATE/actions.log")" "rerun 703"
assert_not_contains "a red after the revert dispatches no probe" "$(cat "$FAKE_GH_STATE/actions.log")" "dispatch"
assert_not_contains "a red after the revert opens no revert PR" "$(cat "$FAKE_GH_STATE/calls.log")" "pr create"
if main_merge_clear >/dev/null 2>&1; then GATE_AFTER=clear; else GATE_AFTER=held; fi
assert_eq "a red after the revert keeps the merge lane held" held "$GATE_AFTER"

# --- Revert then no suite run within the bound: one revert-unverified event, lane held.
# A cancelled run on the revert SHA is no verdict and must not count as verified.
jq -cn --arg green "$GREEN_SHA" --arg red "$RED_SHA" --arg rev "$REVERTED_MAIN_SHA" \
  '{workflow_runs:[
    {id:400,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-27T10:00:00Z"},
    {id:401,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T09:00:00Z"},
    {id:402,head_sha:$rev,head_branch:"main",event:"push",status:"completed",conclusion:"cancelled",created_at:"2026-10-27T14:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
: > "$EVENTS"
: > "$FAKE_GH_STATE/actions.log"
: > "$FAKE_GH_STATE/calls.log"
MAIN_RED_REVERT_VERIFY_SECONDS=0
maintenance_tick
maintenance_tick
MAIN_RED_REVERT_VERIFY_SECONDS=7200
assert_eq "a revert with no suite run sends one revert-unverified event" 1 \
  "$(grep -c "status=revert-unverified revert=${REVERTED_MAIN_SHA:0:12}" "$EVENTS")"
assert_eq "the revert-unverified event is never repeated" reverted \
  "$(session_json | jq -r .status)"
if main_merge_clear >/dev/null 2>&1; then GATE_UNVERIFIED=clear; else GATE_UNVERIFIED=held; fi
assert_eq "an unverified revert keeps the merge lane held" held "$GATE_UNVERIFIED"
assert_not_contains "an unverified revert opens no second revert PR" "$(cat "$FAKE_GH_STATE/calls.log")" "pr create"
assert_not_contains "an unverified revert dispatches no probe or second revert" "$(cat "$FAKE_GH_STATE/actions.log")" "dispatch"

jq 'del(.revert_unverified,.revert_verified)' "$AGENT_HOME/main-red/$RED_SHA.json" > "$test_root/session-rollover.json"
mv "$test_root/session-rollover.json" "$AGENT_HOME/main-red/$RED_SHA.json"
ROLLOVER_CREATED_AT="$(date -u -d "@$(($(git -C "$repo" log -1 --format=%ct "$REVERTED_MAIN_SHA") + 60))" +%FT%TZ)"
jq -cn --arg head "$CULPRIT_SHA" --arg created "$ROLLOVER_CREATED_AT" \
  '{workflow_runs:[range(0;50) as $i | {id:(5000+$i),head_sha:$head,head_branch:"main",event:"push",path:".github/workflows/ci.yml",status:"completed",conclusion:"success",created_at:$created}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
printf '{"%s":[]}' "$REVERTED_MAIN_SHA" > "$FAKE_GH_STATE/per-sha-runs.json"
gh_key_cache_invalidate "workflow-runs:$REPO:$REVERTED_MAIN_SHA"
: > "$EVENTS"
: > "$FAKE_GH_STATE/calls.log"
MAIN_RED_REVERT_VERIFY_SECONDS=0
maintenance_tick
maintenance_tick
MAIN_RED_REVERT_VERIFY_SECONDS=7200
assert_contains "a rolled-over revert looks up exact-SHA run evidence" "$(cat "$FAKE_GH_STATE/calls.log")" \
  "actions/runs?head_sha=$REVERTED_MAIN_SHA"
assert_eq "an old revert with no covering completed run is flagged once" 1 \
  "$(grep -c "status=revert-unverified revert=${REVERTED_MAIN_SHA:0:12}" "$EVENTS")"

jq 'del(.revert_unverified,.revert_verified)' "$AGENT_HOME/main-red/$RED_SHA.json" > "$test_root/session-exact-success.json"
mv "$test_root/session-exact-success.json" "$AGENT_HOME/main-red/$RED_SHA.json"
jq -cn --arg sha "$REVERTED_MAIN_SHA" --arg created "$ROLLOVER_CREATED_AT" \
  --argjson existing "$(cat "$FAKE_GH_STATE/per-sha-runs.json")" \
  '$existing * {($sha): [{id:7001,head_sha:$sha,head_branch:"main",event:"push",path:".github/workflows/ci.yml",status:"completed",conclusion:"success",created_at:$created}]}' \
  > "$FAKE_GH_STATE/per-sha-runs.json"
gh_key_cache_invalidate "workflow-runs:$REPO:$REVERTED_MAIN_SHA"
: > "$EVENTS"
: > "$FAKE_GH_STATE/calls.log"
MAIN_RED_REVERT_VERIFY_SECONDS=0
maintenance_tick
MAIN_RED_REVERT_VERIFY_SECONDS=7200
assert_contains "a rolled-over revert checks the exact-SHA success" "$(cat "$FAKE_GH_STATE/calls.log")" \
  "actions/runs?head_sha=$REVERTED_MAIN_SHA"
assert_eq "an exact covering success does not flag the old revert" 0 \
  "$(grep -c 'status=revert-unverified' "$EVENTS")"
assert_eq "an exact covering success is recorded on the session" true \
  "$(session_json | jq -r '.revert_verified // false')"

# --- An old session file over a just-landed revert is not idle: the clock starts at the revert commit.
jq 'del(.revert_unverified,.revert_verified)' "$AGENT_HOME/main-red/$RED_SHA.json" > "$test_root/session-reset.json"
mv "$test_root/session-reset.json" "$AGENT_HOME/main-red/$RED_SHA.json"
touch -d '3 hours ago' "$AGENT_HOME/main-red/$RED_SHA.json"
: > "$EVENTS"
maintenance_tick
assert_eq "a freshly landed revert is not flagged unverified by an old session file" 0 \
  "$(grep -c 'status=revert-unverified' "$EVENTS")"

# --- Flaky: the same SHA reruns green; no revert, no bisect.
FLAKY_RED="$test_root/flaky"
rm -rf "$AGENT_HOME/main-red"
: > "$FAKE_GH_STATE/actions.log"
: > "$FAKE_GH_STATE/calls.log"
commit "fix(#4104): fourth"
FLAKY_SHA="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" push -q origin main
FLAKY_SHA="$FLAKY_SHA" RED_SHA="$FLAKY_SHA" main_runs > "$FAKE_GH_STATE/completed-runs.json"
maintenance_tick
assert_contains "flaky tick 1 requests the same-SHA rerun" "$(cat "$FAKE_GH_STATE/actions.log")" "rerun 501"
FLAKY_SHA="$FLAKY_SHA" RED_SHA="$FLAKY_SHA" main_runs failure success 2 > "$FAKE_GH_STATE/completed-runs.json"
probe_runs "$FLAKY_SHA" completed success
maintenance_tick
assert_eq "a red that reruns green is recorded flaky" flaky \
  "$(jq -r .status "$AGENT_HOME/main-red/$FLAKY_SHA.json")"
assert_not_contains "the flaky path never creates a revert PR" "$(cat "$FAKE_GH_STATE/calls.log")" "pr create"
assert_not_contains "the flaky path never dispatches a probe" "$(cat "$FAKE_GH_STATE/actions.log")" "dispatch"
assert_not_contains "the flaky path never comments on a ticket" "$(cat "$FAKE_GH_STATE/actions.log")" "issue comment"

# --- Recovered: a bisecting session is closed when main goes green on a later commit (no revert, no probe).
rm -rf "$AGENT_HOME/main-red"
: > "$FAKE_GH_STATE/actions.log"
commit "fix(#4106): red tip"
REC_RED_SHA="$(git -C "$repo" rev-parse HEAD)"
commit "fix(#4106): fix forward"
REC_GREEN_SHA="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" push -q origin main
main_red_session_write "$REC_RED_SHA" bisecting ".red_workflow = \"ci.yml\""
jq -cn --arg red "$REC_RED_SHA" --arg green "$REC_GREEN_SHA" \
  '{workflow_runs:[
    {id:810,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-29T10:00:00Z"},
    {id:811,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-29T11:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
maintenance_tick
assert_eq "an open session is closed recovered once main is green on a descendant" recovered \
  "$(jq -r .status "$AGENT_HOME/main-red/$REC_RED_SHA.json")"
assert_eq "the recovered session names the green SHA" "$REC_GREEN_SHA" \
  "$(jq -r .recovered_by_sha "$AGENT_HOME/main-red/$REC_RED_SHA.json")"
assert_eq "the recovered session records when it closed" "$(jq -r .updated_at "$AGENT_HOME/main-red/$REC_RED_SHA.json")" \
  "$(jq -r .closed_at "$AGENT_HOME/main-red/$REC_RED_SHA.json")"
assert_not_contains "the recovered path never dispatches a probe" "$(cat "$FAKE_GH_STATE/actions.log")" "dispatch"
# A green run on an unrelated (older) commit is not a recovery.
main_red_session_write "$REC_RED_SHA" bisecting
jq -cn --arg red "$REC_RED_SHA" --arg old "$GREEN_SHA" \
  '{workflow_runs:[
    {id:810,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-29T10:00:00Z"},
    {id:812,head_sha:$old,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-29T09:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
main_red_bisect_sweep
assert_eq "a green run on an ancestor does not close the session" bisecting \
  "$(jq -r .status "$AGENT_HOME/main-red/$REC_RED_SHA.json")"

# No successful baseline cannot anchor attribution. The tick emits one
# supervisor event and keeps the red gate closed; later ticks do not repeat it.
rm -rf "$AGENT_HOME/main-red"
: > "$FAKE_GH_STATE/actions.log"
commit "fix(#4105): no baseline"
NO_BASE_SHA="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" push -q origin main
jq -cn --arg red "$NO_BASE_SHA" \
  '{workflow_runs:[{id:501,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-28T10:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
maintenance_tick
assert_contains "unanchored red requests the same-SHA rerun" "$(cat "$FAKE_GH_STATE/actions.log")" "rerun 501"
jq -cn --arg red "$NO_BASE_SHA" \
  '{workflow_runs:[{id:501,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",run_attempt:2,created_at:"2026-10-28T10:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
maintenance_tick
assert_contains "unanchored red emits one supervisor event" "$(cat "$EVENTS")" "reason=no-green-baseline"
if main_merge_clear >/dev/null 2>&1; then GATE_UNANCHORED=clear; else GATE_UNANCHORED=held; fi
assert_eq "unattributed red keeps ordinary merges held" held "$GATE_UNANCHORED"
maintenance_tick
assert_eq "unattributed red does not repeat its event" 1 "$(grep -c 'reason=no-green-baseline' "$EVENTS")"

# Failed workflow_dispatch probes are counted before the external call, then
# stop with one supervisor event instead of retrying forever.
rm -rf "$AGENT_HOME/main-red"
printf '{}' > "$FAKE_GH_STATE/per-sha-runs.json"
commit "chore: probe dispatch baseline"
commit "fix(#4106): probe dispatch culprit"
commit "chore: probe dispatch red tip"
DISPATCH_RED_SHA="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" push -q origin main
jq -cn --arg green "$GREEN_SHA" --arg red "$DISPATCH_RED_SHA" \
  '{workflow_runs:[
    {id:400,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T09:00:00Z"},
    {id:501,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-28T10:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
FAKE_FAIL_WORKFLOW_DISPATCH=1 maintenance_tick
jq -cn --arg green "$GREEN_SHA" --arg red "$DISPATCH_RED_SHA" \
  '{workflow_runs:[
    {id:400,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-27T09:00:00Z"},
    {id:501,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",run_attempt:2,created_at:"2026-10-28T10:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
FAKE_FAIL_WORKFLOW_DISPATCH=1 maintenance_tick
# Tick 3 attempts the first midpoint dispatch.
FAKE_FAIL_WORKFLOW_DISPATCH=1 maintenance_tick
DISPATCH_SESSION="$AGENT_HOME/main-red/$DISPATCH_RED_SHA.json"
assert_eq "failed midpoint dispatch is durably counted" 1 "$(jq -r '.probe.attempts' "$DISPATCH_SESSION")"
touch -d '20 minutes ago' "$DISPATCH_SESSION"
FAKE_FAIL_WORKFLOW_DISPATCH=1 maintenance_tick
assert_eq "second failed midpoint dispatch consumes the bounded retry" 2 "$(jq -r '.probe.attempts' "$DISPATCH_SESSION")"
touch -d '20 minutes ago' "$DISPATCH_SESSION"
FAKE_FAIL_WORKFLOW_DISPATCH=1 maintenance_tick
assert_eq "exhausted midpoint dispatch becomes unattributed" unattributed "$(jq -r .status "$DISPATCH_SESSION")"
assert_eq "exhausted dispatch emits one event" 1 "$(grep -c 'reason=probe-dispatch-exhausted' "$EVENTS")"
maintenance_tick
assert_eq "exhausted dispatch does not repeat its event" 1 "$(grep -c 'reason=probe-dispatch-exhausted' "$EVENTS")"
unset FAKE_FAIL_WORKFLOW_DISPATCH

# A bisected commit without a fix(#N) owner is held for a human and never
# creates a revert PR.
rm -rf "$AGENT_HOME/main-red"
: > "$FAKE_GH_STATE/calls.log"
UNOWNED_BASE="$(git -C "$repo" rev-parse HEAD)"
commit "feat: unowned main regression"
UNOWNED_SHA="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" push -q origin main
jq -cn --arg green "$UNOWNED_BASE" --arg red "$UNOWNED_SHA" \
  '{workflow_runs:[
    {id:600,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-28T11:00:00Z"},
    {id:601,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-28T12:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
maintenance_tick
jq -cn --arg green "$UNOWNED_BASE" --arg red "$UNOWNED_SHA" \
  '{workflow_runs:[
    {id:600,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-28T11:00:00Z"},
    {id:601,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",run_attempt:2,created_at:"2026-10-28T12:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
maintenance_tick
maintenance_tick
maintenance_tick
UNOWNED_SESSION="$AGENT_HOME/main-red/$UNOWNED_SHA.json"
assert_eq "ownerless culprit becomes unattributed" unattributed "$(jq -r .status "$UNOWNED_SESSION")"
assert_contains "ownerless culprit notifies the supervisor" "$(cat "$EVENTS")" "reason=no-owner-issue"
assert_not_contains "ownerless culprit never creates a revert PR" "$(cat "$FAKE_GH_STATE/calls.log")" "pr create"

# A Pipeline suites-only red is discovered even when Postsubmit has no run on
# that SHA. The same workflow owns its rerun and midpoint probe.
rm -rf "$AGENT_HOME/main-red"
: > "$FAKE_GH_STATE/actions.log"
: > "$FAKE_GH_STATE/calls.log"
: > "$EVENTS"
printf '{}' > "$FAKE_GH_STATE/per-sha-runs.json"
jq -cn --arg green "$GREEN_SHA" \
  '{workflow_runs:[{id:400,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T09:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
jq -cn --arg green "$GREEN_SHA" --arg red "$RED_SHA" \
  '{workflow_runs:[
    {id:800,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T09:00:00Z"},
    {id:801,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-27T10:00:00Z"}]}' \
  > "$FAKE_GH_STATE/pipeline-suites-runs.json"
maintenance_tick
SUITE_SESSION="$AGENT_HOME/main-red/$RED_SHA.json"
assert_eq "a suites-only red opens the existing rerun session" rerun-requested "$(jq -r '.status' "$SUITE_SESSION")"
assert_eq "the session records Pipeline suites as its red source" pipeline-suites.yml "$(jq -r '.red_workflow' "$SUITE_SESSION")"
assert_contains "a suites-only red reruns its main run" "$(cat "$FAKE_GH_STATE/actions.log")" "rerun 801"

jq -cn --arg green "$GREEN_SHA" --arg red "$RED_SHA" \
  '{workflow_runs:[
    {id:800,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T09:00:00Z"},
    {id:801,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-27T10:00:00Z",run_attempt:2}]}' \
  > "$FAKE_GH_STATE/pipeline-suites-runs.json"
maintenance_tick
assert_eq "the same-SHA suites rerun failure advances to bisecting" bisecting "$(jq -r '.status' "$SUITE_SESSION")"
maintenance_tick
assert_contains "a suites-only red dispatches a Pipeline suites midpoint" \
  "$(cat "$FAKE_GH_STATE/actions.log")" "dispatch pipeline-suites.yml train/bisect-${RED_SHA:0:12}"

# A Pipeline suites same-SHA rerun that passes is recorded as flaky without
# falling back to the unrelated ci.yml verdict.
rm -rf "$AGENT_HOME/main-red"
: > "$FAKE_GH_STATE/actions.log"
printf '{}' > "$FAKE_GH_STATE/per-sha-runs.json"
jq -cn --arg green "$GREEN_SHA" --arg red "$RED_SHA" \
  '{workflow_runs:[
    {id:800,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T09:00:00Z"},
    {id:801,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-27T10:00:00Z"}]}' \
  > "$FAKE_GH_STATE/pipeline-suites-runs.json"
maintenance_tick
probe_runs "$RED_SHA" completed success pipeline-suites.yml
jq -cn --arg green "$GREEN_SHA" --arg red "$RED_SHA" \
  '{workflow_runs:[
    {id:800,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T09:00:00Z"},
    {id:801,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T10:00:00Z",run_attempt:2}]}' \
  > "$FAKE_GH_STATE/pipeline-suites-runs.json"
maintenance_tick
assert_eq "a suites red whose same-SHA rerun passes becomes flaky" flaky \
  "$(jq -r '.status' "$AGENT_HOME/main-red/$RED_SHA.json")"
assert_not_contains "the suites flaky path does not dispatch a midpoint" \
  "$(cat "$FAKE_GH_STATE/actions.log")" "dispatch"

# A newer green attempt in the same workflow supersedes its earlier red.
rm -rf "$AGENT_HOME/main-red"
: > "$FAKE_GH_STATE/actions.log"
jq -cn --arg green "$GREEN_SHA" \
  '{workflow_runs:[{id:400,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T09:00:00Z"}]}' \
  > "$FAKE_GH_STATE/completed-runs.json"
jq -cn --arg green "$GREEN_SHA" --arg red "$RED_SHA" \
  '{workflow_runs:[
    {id:800,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T09:00:00Z"},
    {id:801,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-27T10:00:00Z"},
    {id:802,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T11:00:00Z"}]}' \
  > "$FAKE_GH_STATE/pipeline-suites-runs.json"
maintenance_tick
assert_eq "a newer same-workflow green does not reopen an old red" absent \
  "$(if [ -e "$AGENT_HOME/main-red/$RED_SHA.json" ]; then echo present; else echo absent; fi)"
assert_not_contains "a superseded suite red does not request another rerun" \
  "$(cat "$FAKE_GH_STATE/actions.log")" "rerun"

# A valid PAUSE still discovers that red and queues one supervisor event, but
# neither the pause gate nor its delegated release exception advances recovery.
rm -rf "$AGENT_HOME/main-red"
: > "$FAKE_GH_STATE/actions.log"
: > "$EVENTS"
rm -f "$AGENT_HOME/supervisor-inbox" "$AGENT_HOME/supervisor-inbox.once"
jq -cn --arg green "$GREEN_SHA" --arg red "$RED_SHA" \
  '{workflow_runs:[
    {id:800,head_sha:$green,head_branch:"main",event:"push",status:"completed",conclusion:"success",created_at:"2026-10-27T09:00:00Z"},
    {id:801,head_sha:$red,head_branch:"main",event:"push",status:"completed",conclusion:"failure",created_at:"2026-10-27T10:00:00Z"}]}' \
  > "$FAKE_GH_STATE/pipeline-suites-runs.json"
supervisor_inbox_append() {
  printf 'event %s\n' "$2" >> "$EVENTS"
  printf '%s\n' "$2" >> "$AGENT_HOME/supervisor-inbox"
}
PAUSE_GATE_BODY="$(sed -n '/^if \[ -e "\$PAUSE_FILE" \]; then$/,/^# Kill switch: gh variable AGENT_PIPELINE/p' \
  "$SCRIPT_DIR/issue-pipeline.sh" | sed '$d')"
PIPELINE_STAGE=implement ZF_RELEASE_TRAIN_DELEGATE=0
export PIPELINE_STAGE ZF_RELEASE_TRAIN_DELEGATE
jq -n --arg timestamp "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  '{reason:"fixture pause",caller:"operator",issue:"none",provider:"none",model:"none",timestamp:$timestamp}' \
  > "$PAUSE_FILE"
pause_gate_tick() (
  PIPELINE_STAGE="${1:-implement}"
  ZF_RELEASE_TRAIN_DELEGATE="${2:-0}"
  eval "$PAUSE_GATE_BODY"
  printf 'continued\n'
)
PAUSE_TICK_RESULT="$(pause_gate_tick implement 0)"
assert_eq "the valid PAUSE gate exits after reporting the red" '' "$PAUSE_TICK_RESULT"
assert_contains "the paused suites red queues a supervisor inbox event" "$(cat "$EVENTS")" \
  "event main-red-bisect red=${RED_SHA:0:12} status=paused workflow=pipeline-suites.yml run=801"
assert_contains "the paused suites red is written to the supervisor inbox" \
  "$(cat "$AGENT_HOME/supervisor-inbox")" \
  "main-red-bisect red=${RED_SHA:0:12} status=paused workflow=pipeline-suites.yml run=801"
assert_eq "repeated valid PAUSE discovery is deduplicated" 1 \
  "$(grep -c 'status=paused workflow=pipeline-suites.yml' "$EVENTS")"
assert_eq "paused discovery does not open a bisect session" absent \
  "$(if [ -e "$AGENT_HOME/main-red/$RED_SHA.json" ]; then echo present; else echo absent; fi)"
PAUSE_TICK_RESULT="$(pause_gate_tick release 1)"
assert_eq "the delegated release slice may continue under PAUSE" continued "$PAUSE_TICK_RESULT"
PIPELINE_STAGE=release ZF_RELEASE_TRAIN_DELEGATE=1 maintenance_tick
assert_not_contains "PAUSE prevents the release exception from starting bisect actions" \
  "$(cat "$FAKE_GH_STATE/actions.log")" "rerun 801"
assert_eq "PAUSE keeps the bisect session unopened in maintenance" absent \
  "$(if [ -e "$AGENT_HOME/main-red/$RED_SHA.json" ]; then echo present; else echo absent; fi)"
rm -f "$PAUSE_FILE"

# A session steps only while its run is the latest verdict: one that stops must reach the supervisor, and stay open for a probe or a revert PR still running.
IDLE_SHA="$(printf 'a%.0s' {1..40})"
main_runs success success > "$FAKE_GH_STATE/completed-runs.json"
main_red_session_write "$IDLE_SHA" bisecting
MAIN_RED_MAX_RUN_AGE_SECONDS=86400
main_red_bisect_sweep
assert_eq "a session with recent writes raises nothing" 0 "$(grep -c session-idle "$AGENT_HOME/supervisor-inbox" 2>/dev/null || true)"
touch -d '2 days ago' "$AGENT_HOME/main-red/$IDLE_SHA.json"
main_red_bisect_sweep
main_red_bisect_sweep
assert_eq "an idle session reaches the supervisor once a day" 1 "$(grep -c "red=${IDLE_SHA:0:12} .*reason=session-idle" "$AGENT_HOME/supervisor-inbox" 2>/dev/null || true)"
assert_eq "an idle session stays open for its probe or revert PR" bisecting "$(jq -r .status "$AGENT_HOME/main-red/$IDLE_SHA.json")"

# A rerun cancelled by a superseding push leaves no verdict and its run is no longer the latest failed one: the session must re-request within the cap, then close, never sit open for ever.
CANCEL_SHA="$(printf 'b%.0s' {1..40})"
CANCEL_FILE="$AGENT_HOME/main-red/$CANCEL_SHA.json"
main_runs success success > "$FAKE_GH_STATE/completed-runs.json"
probe_runs "$CANCEL_SHA" completed cancelled
main_red_session_write "$CANCEL_SHA" rerun-requested '.red_run_id = "701" | .red_workflow = "ci.yml"'
main_red_bisect_sweep
assert_not_contains "a cancelled rerun is not re-requested before the retry delay" "$(cat "$FAKE_GH_STATE/actions.log")" "rerun 701"
touch -d '1 hour ago' "$CANCEL_FILE"
main_red_bisect_sweep
assert_eq "a cancelled rerun is re-requested once" 1 "$(grep -c '^rerun 701$' "$FAKE_GH_STATE/actions.log")"
assert_eq "the re-request is counted against the cap" 2 "$(jq -r .rerun_attempts "$CANCEL_FILE")"
touch -d '1 hour ago' "$CANCEL_FILE"
main_red_bisect_sweep
assert_eq "a rerun cancelled again closes the session unattributed" unattributed "$(jq -r .status "$CANCEL_FILE")"
assert_eq "the exhausted cap does not re-request again" 1 "$(grep -c '^rerun 701$' "$FAKE_GH_STATE/actions.log")"
assert_contains "the closed session reaches the supervisor" "$(cat "$EVENTS")" \
  "red=${CANCEL_SHA:0:12} status=unattributed reason=rerun-not-found run=701"

# --- Pipeline-suites session: a post-land run is green only for the suites its own range maps to, so a green post-land run on a descendant alone does not close it.
# The session's own range is re-run on the descendant (a probe); only that probe going green closes it as recovered.
rm -rf "$AGENT_HOME/main-red"
: > "$FAKE_GH_STATE/actions.log"
commit "fix(#4107): suites red tip"
PS_RED="$(git -C "$repo" rev-parse HEAD)"
commit "fix(#4107): suites fix forward"
PS_DESC="$(git -C "$repo" rev-parse HEAD)"
git -C "$repo" push -q origin main
git -C "$repo" fetch -q origin main
printf '{"workflow_runs":[]}\n' > "$FAKE_GH_STATE/completed-runs.json"
ps_runs() { # recovery probe, same-SHA rerun, and baseline probe conclusions
  jq -cn --arg red "$PS_RED" --arg base "$GREEN_SHA" --arg desc "$PS_DESC" \
    --arg pc "${1:-}" --arg rc "${2:-}" --arg bc "${3:-}" \
    '{workflow_runs:([{id:910,head_sha:$desc,head_branch:"main",event:"workflow_dispatch",path:".github/workflows/pipeline-suites.yml",status:"completed",conclusion:"success",created_at:"2026-11-09T04:00:00Z",display_title:("Pipeline suites post-land " + $desc + " " + $red)}]
      + (if $pc == "" then [] else [{id:911,head_sha:$desc,head_branch:"main",event:"workflow_dispatch",path:".github/workflows/pipeline-suites.yml",status:"completed",conclusion:$pc,run_attempt:1,created_at:"2026-11-09T04:10:00Z",display_title:("Pipeline suites post-land probe " + $desc + " " + $red)}] end)
      + (if $rc == "" then [] else [{id:912,head_sha:$red,head_branch:"main",event:"workflow_dispatch",path:".github/workflows/pipeline-suites.yml",status:"completed",conclusion:$rc,run_attempt:2,created_at:"2026-11-09T03:50:00Z",display_title:("Pipeline suites post-land " + $red + " " + $base)}] end)
      + (if $bc == "" then [] else [{id:913,head_sha:$base,head_branch:"main",event:"workflow_dispatch",path:".github/workflows/pipeline-suites.yml",status:"completed",conclusion:$bc,run_attempt:1,created_at:"2026-11-09T03:40:00Z",display_title:("Pipeline suites post-land probe " + $base + " " + $red)}] end))}' \
    > "$FAKE_GH_STATE/pipeline-suites-runs.json"
}
# A red post-land rerun must advance even when a descendant's focused probe is
# red. This mirrors the real run/attempt/title fields returned by Actions.
rm -rf "$AGENT_HOME/main-red"
printf '{"workflow_runs":[]}\n' > "$FAKE_GH_STATE/completed-runs.json"
main_red_session_write "$PS_RED" rerun-requested \
  ".red_run_id = \"912\" | .red_run_attempt = 1 | .red_workflow = \"pipeline-suites.yml\" | .focused_base_sha = \"$GREEN_SHA\" | .focused_head_sha = \"$PS_RED\" | .recovery_probe_sha = \"$PS_DESC\" | .recovery_probe_attempts = 1"
ps_runs failure failure success
main_red_bisect_sweep
assert_eq "a red post-land rerun advances a rerun-requested session to bisect" bisecting \
  "$(jq -r .status "$AGENT_HOME/main-red/$PS_RED.json")"

# A descendant passing the original focused range closes a rerun-requested
# session even if its original same-SHA rerun stayed red.
rm -rf "$AGENT_HOME/main-red"
main_red_session_write "$PS_RED" rerun-requested \
  ".red_run_id = \"912\" | .red_run_attempt = 1 | .red_workflow = \"pipeline-suites.yml\" | .focused_base_sha = \"$GREEN_SHA\" | .focused_head_sha = \"$PS_RED\" | .recovery_probe_sha = \"$PS_DESC\" | .recovery_probe_attempts = 1"
ps_runs success failure success
main_red_bisect_sweep
assert_eq "a passing descendant focused probe recovers a rerun-requested session" recovered \
  "$(jq -r .status "$AGENT_HOME/main-red/$PS_RED.json")"

# Keep the existing recovery cases independent of the rerun fixtures above.
rm -rf "$AGENT_HOME/main-red"
PS_FILE="$AGENT_HOME/main-red/$PS_RED.json"
main_red_session_write "$PS_RED" bisecting ".red_workflow = \"pipeline-suites.yml\" | .focused_base_sha = \"$GREEN_SHA\" | .focused_head_sha = \"$PS_RED\""
ps_runs
main_red_bisect_sweep
assert_eq "a green post-land run alone does not close a pipeline-suites session" bisecting "$(jq -r .status "$PS_FILE")"
assert_contains "the session's own range is re-run on the descendant" "$(cat "$FAKE_GH_STATE/actions.log")" \
  "dispatch pipeline-suites.yml main post_land_base_sha=$GREEN_SHA"
assert_eq "the recovery probe names the descendant" "$PS_DESC" "$(jq -r .recovery_probe_sha "$PS_FILE")"
main_red_bisect_sweep
assert_eq "the probe is not dispatched twice inside the retry delay" 1 "$(grep -c '^dispatch pipeline-suites.yml' "$FAKE_GH_STATE/actions.log")"
ps_runs failure
main_red_bisect_sweep
assert_eq "a red probe keeps the session open" bisecting "$(jq -r .status "$PS_FILE")"
ps_runs success
main_red_bisect_sweep
assert_eq "a green probe of the session's range closes it recovered" recovered "$(jq -r .status "$PS_FILE")"
assert_eq "the recovered session names the probed descendant" "$PS_DESC" "$(jq -r .recovered_by_sha "$PS_FILE")"
# A session with no recorded range cannot be re-run, so a post-land green still never closes it.
main_red_session_write "$PS_RED" bisecting ".red_workflow = \"pipeline-suites.yml\" | del(.focused_base_sha, .focused_head_sha, .recovered_by_sha, .recovery_probe_sha)"
: > "$FAKE_GH_STATE/actions.log"
ps_runs
main_red_bisect_sweep
assert_eq "a session with no recorded range stays open on a post-land green" bisecting "$(jq -r .status "$PS_FILE")"
assert_not_contains "no probe is dispatched without a recorded range" "$(cat "$FAKE_GH_STATE/actions.log")" "dispatch"

# Red run 912 was post-land for GREEN_SHA..PS_RED; this green covers the separate PS_RED..PS_DESC landing.
main_red_session_write "$PS_RED" rerun-requested ".red_run_id = \"912\" | .red_workflow = \"pipeline-suites.yml\" | .focused_base_sha = \"$GREEN_SHA\" | .focused_head_sha = \"$PS_RED\""
ps_runs
main_red_bisect_sweep
assert_eq "a different descendant post-land landing does not close the red session" rerun-requested "$(jq -r .status "$PS_FILE")"

# A failed focused probe reports gh's first error line once and keeps the current attempt cap.
main_red_session_write "$PS_DESC" bisecting ".red_run_id = \"913\" | .red_workflow = \"pipeline-suites.yml\" | .focused_base_sha = \"$PS_RED\" | .focused_head_sha = \"$PS_DESC\" | .recovery_probe_sha = \"$PS_RED\" | .recovery_probe_attempts = 0"
ps_runs; : > "$FAKE_GH_STATE/actions.log"
export FAKE_FAIL_WORKFLOW_DISPATCH=1 FAKE_GH_WORKFLOW_ERROR=$'gh: HTTP 422: Unexpected inputs: post_land_probe_sha\nsecond error line'
main_red_bisect_sweep
assert_eq "failed probe dispatch spends only its current attempt" 1 "$(jq -r .recovery_probe_attempts "$AGENT_HOME/main-red/$PS_DESC.json")"
assert_contains "failed probe dispatch logs gh's first error line" "$(cat "$AGENT_HOME/logs/main-red.log")" "probe dispatch failed workflow=pipeline-suites.yml error=gh: HTTP 422: Unexpected inputs: post_land_probe_sha"
assert_contains "failed probe dispatch reaches the supervisor inbox" "$(cat "$AGENT_HOME/supervisor-inbox")" "main-red-probe-dispatch-failed:pipeline-suites.yml: gh: HTTP 422: Unexpected inputs: post_land_probe_sha"
assert_eq "failed probe dispatch writes one inbox line" 1 "$(grep -Fc 'main-red-probe-dispatch-failed:pipeline-suites.yml' "$AGENT_HOME/supervisor-inbox")"

mkdir -p "$AGENT_HOME/main-red"
: > "$FAKE_GH_STATE/actions.log"
printf '%s\n' '{"roots":[{"number":900,"title":"Roadmap","state":"open","labels":["roadmap"],"milestone":null,"dependents_count":0,"dependents_truncated":false,"children_truncated":false,"blockers_truncated":false,"children_total":1,"children":[{"number":901,"title":"Main red and CI recovery","state":"open","labels":["roadmap-theme"],"milestone":"开发流水线与运行稳定","dependents_count":0,"dependents_truncated":false,"children_truncated":false,"blockers_truncated":false,"children_total":1,"children":[{"number":902,"title":"Main red streak incident","state":"open","labels":["roadmap-epic"],"milestone":null,"dependents_count":0,"dependents_truncated":false,"children_truncated":false,"blockers_truncated":false,"children_total":0,"children":[]}]}]}]}' \
  > "$test_root/roadmap-tree.json"
export ZF_ROADMAP_TREE_CACHE_FILE="$test_root/roadmap-tree.json"
first_streak_sha="$GREEN_SHA"
second_streak_sha="$PS_RED"
third_streak_sha="$PS_DESC"
jq -cn --arg first "$first_streak_sha" --arg second "$second_streak_sha" --arg third "$third_streak_sha" \
  '{workflow_runs:[
    {id:620,head_sha:$first,head_branch:"main",event:"push",status:"completed",conclusion:"failure",run_attempt:1,created_at:"2026-11-28T10:00:00Z"},
    {id:621,head_sha:$second,head_branch:"main",event:"push",status:"completed",conclusion:"failure",run_attempt:1,created_at:"2026-11-28T11:00:00Z"},
    {id:622,head_sha:$third,head_branch:"main",event:"push",status:"completed",conclusion:"failure",run_attempt:1,created_at:"2026-11-28T12:00:00Z"}]}' \
  > "$FAKE_GH_STATE/engine-test-runs.json"
for run_id in 620 621 622; do
  printf '%s\n' 'suites (4) Run FAIL engine/mac-autopilot/scheduler-part-4.test.sh rc=1' \
    > "$FAKE_GH_STATE/run-$run_id.log"
done
MAIN_CI_RED_RECONCILIATION_DONE=1
main_red_bisect_sweep
assert_eq "main red streak opens one incident" 1 "$(grep -c '^issue create ' "$FAKE_GH_STATE/actions.log")"
assert_contains "main red incident names the failing file" "$(cat "$FAKE_GH_STATE/created-issue-body")" \
  'engine/mac-autopilot/scheduler-part-4.test.sh'
assert_contains "main red incident names the first red SHA" "$(cat "$FAKE_GH_STATE/created-issue-body")" \
  "First red SHA: \`$first_streak_sha\`"
assert_contains "main red incident links the first red run" "$(cat "$FAKE_GH_STATE/created-issue-body")" \
  'https://github.com/test/repo/actions/runs/620'
main_red_bisect_sweep
assert_eq "main red streak: no duplicate incident" 1 "$(grep -c '^issue create ' "$FAKE_GH_STATE/actions.log")"

streak_state="$AGENT_HOME/main-red/test-file-streaks.json" streak_hold_home="$AGENT_HOME/main-red-revert"
mkdir -p "$streak_hold_home"
export ZF_MAIN_RED_REVERT_HOME="$streak_hold_home" ZF_MAIN_RED_REVERT_HOLD_SECS=7200
reset_streak_case() {
  : > "$FAKE_GH_STATE/actions.log"; printf '%s\n' '{"version":1,"active":{},"runs":{}}' > "$streak_state"
  : > "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold"; printf '[]\n' > "$FAKE_GH_STATE/open-prs.json"
}
run_streak_case() {
  local scenario="$1" description="$2" expected="$3"
  reset_streak_case
  case "$scenario" in
    fresh) printf '%s\n' 'malformed claim line extra' "$first_streak_sha fixture $(date +%s)" > "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold" ;;
    expired) printf '%s %s %s\n' "$first_streak_sha" fixture "$(( $(date +%s) - ZF_MAIN_RED_REVERT_HOLD_SECS - 1 ))" > "$ZF_MAIN_RED_REVERT_HOME/main-red-revert.hold" ;;
    open-pr) jq -cn --arg path 'engine/mac-autopilot/scheduler-part-4.test.sh' '[{number:1832,files:[{path:$path}]}]' > "$FAKE_GH_STATE/open-prs.json" ;;
  esac
  main_red_test_file_streak_sweep
  assert_eq "$description" "$expected" "$(grep -c '^issue create ' "$FAKE_GH_STATE/actions.log" || true)"
}
run_streak_case fresh "fresh first-red claim suppresses incident" 0
run_streak_case expired "expired claim does not suppress incident" 1
run_streak_case open-pr "open PR touching failing test suppresses incident" 0

reset_streak_case
(
  export FAKE_ROADMAP_BAD_ID=1
  main_red_test_file_streak_sweep
) >"$test_root/placement-failure.log" 2>&1
assert_eq "roadmap placement failure leaves one created incident" 1 "$(grep -c '^issue create ' "$FAKE_GH_STATE/actions.log")"
assert_eq "roadmap placement failure records the streak as filed" "$first_streak_sha" \
  "$(jq -r '.active["engine/mac-autopilot/scheduler-part-4.test.sh"].first_sha // empty' "$streak_state")"
main_red_test_file_streak_sweep
assert_eq "filed incident after placement failure is not retried" 1 "$(grep -c '^issue create ' "$FAKE_GH_STATE/actions.log")"

if [ "$FAILED" -eq 1 ]; then
  printf 'FAILED\n' >&2
  exit 1
fi
printf 'ALL PASS\n'
