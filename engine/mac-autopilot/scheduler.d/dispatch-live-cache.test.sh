#!/usr/bin/env bash
# The live-worker count is read as $(live_workers); a cache refresh inside that subshell is lost, so a pass re-ran the refresh
# (a jq per field and a process-table read for every worker) on every capacity check. dispatch_pending now refreshes in its own shell:
# the number of refreshes in a pass must not grow with the number of pending units.
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/dispatch-live-cache"
mkdir -p "$fixture/repo/engine/bin" "$fixture/supervisor/autopi/alerts" "$fixture/agent"
git -C "$fixture/repo" init --quiet --initial-branch=main
git -C "$fixture/repo" config user.name Fixture
git -C "$fixture/repo" config user.email fixture@example.invalid
printf '%s\n' worker > "$fixture/repo/engine/bin/worker"
git -C "$fixture/repo" add engine/bin/worker
git -C "$fixture/repo" commit --quiet -m fixture
git -C "$fixture/repo" update-ref refs/remotes/origin/main HEAD
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export ZF_REPO_DIR="$fixture/repo" ZF_ENGINE_DIR="$engine_dir"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.max_workers=8 | .implement_cap=8 | .hotfix_lane.supervisor_owned=false' \
  "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
REPO=fixture-owner/fixture-repo

LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
WORKERS="$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
NOW_EPOCH="$(date +%s)"
SCHED_LOCK_HELD=true
DRY_RUN=0

fail() { echo "dispatch-live-cache.test.sh: $*" >&2; exit 1; }

sha=2222222222222222222222222222222222222222
FIXTURE_PRS="$fixture/prs.json"
gh() {
  case "${1:-} ${2:-}" in
    'issue view') printf '%s\n' '{"number":930101,"state":"OPEN","body":"## Paths\n- engine/bin/worker","labels":[{"name":"ready-for-agent"}]}' ;;
    'api -i')
      if [[ "$*" == *'pulls?state=open&per_page=100'* ]]; then
        local census_json
        census_json="$(jq -c 'map({number,state:"open",draft:(.isDraft // false),head:{ref:.headRefName,sha:.headRefOid},base:{ref:(.baseRefName // "main")},title,body,labels,mergeable:null,created_at:(.createdAt // "2026-11-01T00:00:00Z"),updated_at:(.updatedAt // "2026-11-01T00:00:00Z")})' "$FIXTURE_PRS")"
        printf 'HTTP/2.0 200 OK\nEtag: "stub"\n\n%s\n' "$census_json"
      else
        return 97
      fi ;;
    'pr list') cat "$FIXTURE_PRS" ;;
    *) return 97 ;;
  esac
}
alive() { return 0; }
SCHEDULER_AGENT_LIB="$fixture/supervisor-inbox-test.sh"
printf '%s\n' 'supervisor_inbox_append_once() { :; }' > "$SCHEDULER_AGENT_LIB"
dispatch_calls=0
pick_review_for_unit() { PICK_MODEL=fixture; PICK_EFFORT=high; return 0; }
verify_handoff_delivery() { return 0; }
ensure_clone() { printf '%s\n' "$ROOT"; }
checkout_pr_head() { return 0; }
review_prompt() { :; }
arbiter_rule() { :; }
hotpatch_rule() { :; }
supervisor_rule() { :; }
review_conflict_to_repair() { return 1; }
dispatch_if_room() { dispatch_calls=$((dispatch_calls + 1)); return 0; }

# Count refreshes through a file: a call inside $(...) increments nothing in this shell, which is the bug.
REFRESHES="$fixture/refreshes"
eval "real_refresh_live_worker_cache() $(declare -f refresh_live_worker_cache | tail -n +2)"
# The 10 s TTL runs on wall time, so a slow host would add refreshes to a long pass: pin it for the test.
refresh_live_worker_cache() { echo r >> "$REFRESHES"; real_refresh_live_worker_cache; LIVE_WORKER_CACHE_UNTIL=$((SECONDS + 100000)); }

pass_refreshes() { # pending units -> refreshes in one full-tick pass, 3 of 8 slots taken
  local n="$1"
  jq -n --arg sha "$sha" --argjson n "$n" '[range(0; $n) | {number:(500 + .),headRefOid:$sha,headRefName:"agent/issue-\(4900 + .)",baseRefName:"main",
    isDraft:false,title:"fixture",labels:[],body:"",statusCheckRollup:[],mergeable:"UNKNOWN",createdAt:"2026-11-03T00:00:00Z"}]' > "$FIXTURE_PRS"
  jq -n --argjson n "$n" '{units:[range(0; $n) | {id:"issue-\(4900 + .)",stage:"review-pending",pr:(500 + .),branch:"agent/issue-\(4900 + .)",lane:"pr",title:"fixture review",history:[]}]}' > "$UNITS"
  jq -n '{workers:[range(1; 4) | {pid:(100000 + .),unit:("busy-" + tostring),type:"implement"}]}' > "$WORKERS"
  LIVE_WORKER_CACHE_UNTIL=0; tick_prs_changed; dispatch_calls=0
  : > "$REFRESHES"; : > "$LOG"
  dispatch_pending false
  [[ "$dispatch_calls" == "$n" ]] || fail "$n pending units: $dispatch_calls dispatched, expected $n"
  wc -l < "$REFRESHES" | tr -d ' '
}
small="$(pass_refreshes 5)"; large="$(pass_refreshes 20)"
[[ "$small" == "$large" ]] || fail "refreshes grew with the pending units: 5 units $small, 20 units $large"
(( large == 1 )) || fail "expected a single refresh with the TTL pinned, got $large"

(
  refresh_live_worker_cache() { echo r >> "$REFRESHES"; real_refresh_live_worker_cache; }
  eval "real_room_for() $(declare -f room_for | tail -n +2)"
  room_for() { SECONDS=$((SECONDS + 11)); real_room_for "$@"; }
  AUTOPI_TICK_DISPATCH_SECONDS=10000
  expired_small="$(pass_refreshes 5)"
  expired_large="$(pass_refreshes 20)"
  [[ "$expired_small" == 1 && "$expired_large" == 1 ]] \
    || fail "a long pass recomputed the live-worker census: 5 units $expired_small, 20 units $expired_large"
)
(
  pass_refreshes 5 >/dev/null
  [[ "$LIVE_WORKER_CACHE_UNTIL" == 0 ]] || fail 'a dispatch pass left the outside worker cache fresh'
)

# A failed worker launch must clear the issue reservation without charging it.
issue=930101; ROOT="$fixture/repo" A="$fixture/agent" SUP="$fixture/supervisor" AGENT_HOME="$fixture/agent" CODEX_MODE=exec CODEX_PATH_REASON=fixture CODEX_SESSION_ID=fixture CODEX_USAGE_START=0
QUARANTINE_DIR="$AGENT_HOME/quarantine" SCHEDULER_AGENT_LIB="$engine_dir/lib.sh"; export AGENT_HOME
mkdir -p "$A" "$SUP" "$AGENT_HOME/state" "$QUARANTINE_DIR"
printf '%s\n' '{"units":[{"id":"issue-930101","issue":930101,"lane":"pr"}]}' > "$UNITS"; printf '%s\n' '{"run":{"conclusion":{"canary_reserved_scopes":"implement"}}}' > "$AGENT_HOME/state/$issue.json"
printf '%s\n' '{"canaries":0,"next_canary_at":0}' > "$QUARANTINE_DIR/implement.json"
build_codex_command() { CODEX_COMMAND=(true); }; worker_write_guard_env() { :; }; worker_pidfile() { printf '%s\n' "$fixture/worker.pid"; }; worker_scope_launch() { return 1; }
coord_issue_key() { printf 'issue:%s\n' "$1"; }; coord_new_owner() { printf 'fixture\n'; }; coord_acquire() { return 0; }
coord_assert_owned() { return 0; }; coord_scheduler_live_worker() { return 1; }
dispatch_status=0
dispatch implement codex high "issue-$issue" worker.log report.md prompt || dispatch_status=$?
[[ "$dispatch_status" == 1 ]] || fail "failed worker start returned $dispatch_status"
jq -e '.run.conclusion.canary_reserved_scopes == null' "$AGENT_HOME/state/$issue.json" >/dev/null && jq -e '.canaries == 0' "$QUARANTINE_DIR/implement.json" >/dev/null \
  || fail 'failed worker start left a reservation or charged the canary'

run_canary_claim_failure_case() (
  local mode="$1" status=0
  printf '%s\n' '{"run":{"conclusion":{"canary_reserved_scopes":"implement"}}}' > "$AGENT_HOME/state/$issue.json"
  coord_acquire() { return 0; }; coord_release() { :; }
  coord_assert_owned() { [[ "$mode" != before-launch ]]; }
  coord_renew() { return 1; }
  worker_scope_launch() {
    WORKER_SCOPE_PID=$$
    case "$mode" in start-identity) WORKER_SCOPE_PID_START="" ;; *) WORKER_SCOPE_PID_START=1 ;; esac
  }
  coord_process_start_ticks() { return 1; }
  stuck_worker_stop() { return 1; }
  alive() { return 0; }
  dispatch implement codex high "issue-$issue" worker.log report.md prompt || status=$?
  [[ "$status" == 1 ]] || fail "$mode returned $status"
  if [[ "$mode" == before-launch ]]; then
    jq -e '.run.conclusion.canary_reserved_scopes == null' "$AGENT_HOME/state/$issue.json" >/dev/null \
      || fail 'claim lost before launch left a reservation'
  else
    jq -e '.run.conclusion.canary_reserved_scopes == "implement"' "$AGENT_HOME/state/$issue.json" >/dev/null \
      || fail "$mode cleared a reservation while the worker may still be alive"
  fi
)
claim_failure_status=0
run_canary_claim_failure_case before-launch || claim_failure_status=1
run_canary_claim_failure_case start-identity || claim_failure_status=1
run_canary_claim_failure_case claim-lost || claim_failure_status=1
[[ "$claim_failure_status" == 0 ]] || fail 'claim failure reservation cases failed'
echo "dispatch-live-cache.test.sh: pass (live-worker refreshes per pass: $small for 5 pending units, $large for 20)"
