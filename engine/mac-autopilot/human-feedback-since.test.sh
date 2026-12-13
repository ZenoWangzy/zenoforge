#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/.." && pwd -P)"
fixture="$test_env_root/human-feedback-since"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts" "$fixture/agent"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export GH_REPO=fixture-org/fixture-repo
export ZF_AGENT_GIT_USER_EMAIL=zenoforge-agent@users.noreply.github.com
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.max_workers=8 | .implement_cap=8 | .hotfix_lane.supervisor_owned=false' \
  "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
jq '. + {"reporter_label":"reporter:example","teammate_pr_authors":["teammate-a","teammate-b"]}' \
  "$engine_dir/state/hand-priority.json" > "$fixture/hand-priority.json"
export HAND_PRIORITY_STATE="$fixture/hand-priority.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
WORKERS="$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
DRY_RUN=0
REPO=test/repo
since=2026-11-11T00:00:00Z
GH_CALLS="$fixture/gh-calls"
GH_FAIL_COMMENTS=false

fail() { printf 'human-feedback-since.test.sh: %s\n' "$*" >&2; exit 1; }
aged_pr_admission_yield_requested() { return 1; }
aged_pr_reserved() { return 1; }

cat > "$fixture/reviews.json" <<'JSON'
[
  {"submitted_at":"2026-11-11T01:00:00Z","user":{"login":"human-reviewer","type":"User"},"body":"review feedback","state":"CHANGES_REQUESTED","html_url":"https://example.test/review"},
  {"submitted_at":"2026-11-11T01:05:00Z","user":{"login":"automation[bot]","type":"Bot"},"body":"bot review","state":"COMMENTED","html_url":"https://example.test/bot-review"}
]
JSON
TICK_PR_REVIEWS[505]="$(cat "$fixture/reviews.json")"
TICK_PR_REVIEWS_LOADED[505]=1
cat > "$fixture/comments-page-1.json" <<'JSON'
[
  {"created_at":"2026-11-10T23:59:59Z","user":{"login":"old-reviewer","type":"User"},"body":"before cutoff","path":"engine/old.sh","html_url":"https://example.test/old"},
  {"created_at":"2026-11-11T01:30:00Z","user":{"login":"inline-reviewer","type":"User"},"body":"first page feedback","path":"engine/one.sh","html_url":"https://example.test/one"},
  {"created_at":"2026-11-11T01:40:00Z","user":{"login":"ci-worker","type":"Bot"},"body":"bot by type","path":"engine/one.sh","html_url":"https://example.test/bot-type"},
  {"created_at":"2026-11-11T01:45:00Z","user":{"login":"automation[bot]","type":"User"},"body":"bot by login","path":"engine/one.sh","html_url":"https://example.test/bot-login"},
  {"created_at":"2026-11-11T01:50:00Z","user":{"login":"zeno","type":"User"},"body":"<!-- zf-agent-comment -->","path":"engine/one.sh","html_url":"https://example.test/engine-comment"}
]
JSON
cat > "$fixture/comments-page-2.json" <<'JSON'
[
  {"created_at":"2026-11-11T02:00:00Z","user":{"login":"second-reviewer","type":"User"},"body":"second page feedback","path":"engine/two.sh","html_url":"https://example.test/two"}
]
JSON

gh() {
  local expected="api --paginate repos/{owner}/{repo}/pulls/505/comments"
  [[ -z "$since" ]] || expected+="?since=$since"
  printf '%s\n' "$*" >> "$GH_CALLS"
  [[ " $* " != *" -f "* || " $* " == *" --method GET "* ]] || fail "gh api with -f and no --method GET sends a POST: $*"
  [[ "$*" == "$expected" ]] || fail "inline comments request did not paginate with the dispatch cutoff: $*"
  [[ "$GH_FAIL_COMMENTS" == true ]] && return 1
  cat "$fixture/comments-page-1.json" "$fixture/comments-page-2.json"
}

feedback="$(human_feedback_block 505 "$since")" || fail 'readable inline feedback was rejected'
[[ "$feedback" == *"共 3 条"* && "$feedback" == *"review feedback"*"first page feedback"*"second page feedback"* ]] \
  || fail "feedback was not sorted, cutoff-filtered and bot-filtered: $feedback"
[[ "$feedback" != *"before cutoff"* && "$feedback" != *"bot review"* && "$feedback" != *"bot by type"* \
  && "$feedback" != *"bot by login"* && "$feedback" != *"zf-agent-comment"* ]] \
  || fail "feedback retained stale, bot or engine comments: $feedback"

since=""
feedback="$(human_feedback_block 505 "$since")" || fail 'feedback without a dispatch cutoff was rejected'
[[ "$feedback" == *"共 4 条"* && "$feedback" == *"before cutoff"*"review feedback"*"first page feedback"*"second page feedback"* ]] \
  || fail "feedback without a cutoff did not retain existing behavior: $feedback"

since=2026-11-11T00:00:00Z
head=3333333333333333333333333333333333333333
jq -n --arg head "$head" --arg since "$since" '{units:[{id:"issue-3268-fixture",stage:"ready-to-merge",pr:505,approved_sha:$head,history:[{stage:"write-start",at:$since}]}]}' > "$UNITS"
cp "$UNITS" "$fixture/units-before-unreadable.json"
TICK_PRS='[]'
GH_FAIL_COMMENTS=true
: > "$GH_CALLS"
: > "$LOG"
ready_changes_requested_sweep
cmp -s "$UNITS" "$fixture/units-before-unreadable.json" || fail 'an unreadable inline comment endpoint changed the unit instead of leaving it for retry'
grep -Fq 'human feedback unreadable, retry next tick' "$LOG" || fail "unreadable inline feedback was not logged for retry: $(cat "$LOG")"
printf '%s\n' 'human-feedback-since.test.sh: pass'
