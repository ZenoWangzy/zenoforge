#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/intake-capacity-candidates"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
mkdir -p "$MAC_AUTOPILOT_ROOT" "$MAC_AUTOPILOT_RUNTIME_DIR/alerts"
cp "$script_dir/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
MAX=4
REPO=example-maintainer/example-repo
CFG='{"max_workers":4,"issue_intake":{"max_upstream":3}}'
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
ORDER="$fixture/order"
TRANSITIONS="$fixture/transitions"
FAKE_CANDIDATES='[{"number":902,"createdAt":"2026-12-14T02:00:00Z","labels":[{"name":"capacity-candidate"}]},{"number":903,"createdAt":"2026-12-14T00:00:00Z","labels":[{"name":"capacity-candidate"}]},{"number":901,"createdAt":"2026-12-14T01:00:00Z","labels":[{"name":"capacity-candidate"}]}]'
FAKE_READY='[]'
intake_gh_read() {
  [[ "$1 $2" == 'issue list' ]] || return 1
  if [[ " $* " == *' --label capacity-candidate '* ]]; then
    printf '%s\n' "$FAKE_CANDIDATES"
  else
    printf '%s\n' "$FAKE_READY"
  fi
}
issue_transition() {
  [[ "$2" == ready-for-agent && "$3" == intake-capacity-available ]] || return 2
  printf '%s\n' "$1" >> "$ORDER"
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$TRANSITIONS"
}
fail() { echo "intake-capacity-candidates.test.sh: $*" >&2; exit 1; }
skip_labels="$(issue_skip_labels)"
jqf -e 'index("capacity-candidate") != null' <<< "$skip_labels" >/dev/null || fail 'candidate label remained eligible to intake'
printf '%s\n' '{"units":[{"issue":904,"stage":"implement-pending","supervisor_owned":true}]}' > "$UNITS"
[[ "$(issue_intake_wip_count "$UNITS" '[{"number":904}]')" == 1 ]] \
  || fail 'ready issue omitted from WIP when its unit is excluded by the upstream filter'
cache="$MAC_AUTOPILOT_RUNTIME_DIR/intake-candidates.json"
printf '%s\n' '{}' > "$cache"
promoted="$(intake_promote_capacity_candidates 2 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache")"
[[ "$promoted" == $'903\n901' ]] || fail "oldest candidates were not promoted first: $promoted"
[[ "$(cat "$ORDER")" == $'903\n901' ]] || fail 'issue transitions did not follow creation order'
[[ ! -e "$cache" ]] || fail 'candidate cache survived promotion'
FAKE_READY='[]'
jq -n '{units:[{id:"active-1",stage:"implement-pending"},{id:"active-2",stage:"review"}]}' > "$UNITS"
: > "$ORDER"
promoted="$(intake_promote_capacity_candidates 2 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache")"
[[ "$promoted" == 903 ]] || fail "promotion exceeded the single free WIP slot: $promoted"
[[ "$(cat "$ORDER")" == 903 ]] || fail 'single free WIP slot promoted a different candidate'
FAKE_READY='[{"number":904}]'
jq -n '{units:[{id:"active-1",stage:"implement-pending"},{id:"active-2",stage:"review"}]}' > "$UNITS"
CFG='{"max_workers":4,"issue_intake":{"max_upstream":3}}'
: > "$ORDER"
FAKE_READY='[{"number":904}]'
promoted="$(intake_promote_capacity_candidates 2 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache")"
[[ -z "$promoted" && ! -s "$ORDER" ]] || fail 'promotion continued at the WIP limit'

MAX=99
CFG='{"max_workers":99,"issue_intake":{"max_upstream":16}}'
jq -n '{units:(
  [range(0;14) as $i | {id:("implement-"+($i|tostring)),stage:"implement-pending"}]
  + [range(0;5) as $i | {id:("repair-"+($i|tostring)),stage:"repair-pending"}]
  + [{id:"review-1",stage:"review-pending"},{id:"rereview-1",stage:"rereview-pending"}]
)}' > "$UNITS"
FAKE_READY='[{"number":9301},{"number":9302},{"number":9303},{"number":9304},{"number":9305},{"number":9306}]'
FAKE_CANDIDATES='[{"number":902,"createdAt":"2026-12-14T02:00:00Z","labels":[{"name":"capacity-candidate"}]},{"number":903,"createdAt":"2026-12-14T00:00:00Z","labels":[{"name":"capacity-candidate"},{"name":"founder-test"}]},{"number":901,"createdAt":"2026-12-14T01:00:00Z","labels":[{"name":"capacity-candidate"}]}]'
[[ "$(issue_intake_upstream_count "$UNITS")" == 21 ]] || fail 'live WIP fixture does not have 21 upstream units'
[[ "$(issue_intake_wip_count "$UNITS" "$FAKE_READY")" == 27 ]] || fail 'live WIP fixture does not have 21 upstream units plus 6 ready issues'
: > "$ORDER"
promoted="$(intake_promote_capacity_candidates 2 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache")"
[[ "$promoted" == 903 ]] || fail "founder-test candidate was not promoted above max_upstream: $promoted"
[[ "$(cat "$ORDER")" == 903 ]] || fail 'over-limit promotion included a non-bypass candidate'
: > "$ORDER"
promoted="$(intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache")"
[[ "$promoted" == 903 ]] || fail "bypass candidate was not promoted with zero regular slots: $promoted"
[[ "$(cat "$ORDER")" == 903 ]] || fail 'zero-slot promotion included an ordinary candidate'

jq -n '{units:[range(0;9) as $i | {id:("active-"+($i|tostring)),stage:"implement-pending"}]}' > "$UNITS"
: > "$ORDER"
promoted="$(intake_promote_capacity_candidates 2 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache")"
[[ "$promoted" == $'903\n901' ]] || fail "bypass promotion used a room slot or regular FIFO changed: $promoted"
[[ "$(cat "$ORDER")" == $'903\n901' ]] || fail 'bypass and oldest regular candidate transitions were not ordered correctly'

FAKE_CANDIDATES='[{"number":902,"createdAt":"2026-12-14T02:00:00Z","labels":[{"name":"capacity-candidate"}]},{"number":901,"createdAt":"2026-12-14T01:00:00Z","labels":[{"name":"capacity-candidate"}]}]'
jq -n '{units:[range(0;8) as $i | {id:("active-"+($i|tostring)),stage:"implement-pending"}]}' > "$UNITS"
: > "$ORDER"
promoted="$(intake_promote_capacity_candidates 2 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache")"
[[ "$promoted" == $'901\n902' ]] || fail "regular candidates did not remain FIFO: $promoted"
[[ "$(cat "$ORDER")" == $'901\n902' ]] || fail 'regular FIFO transitions were not ordered correctly'

FAKE_CANDIDATES='[{"number":999,"createdAt":"2026-12-14T00:00:00Z","labels":[{"name":"capacity-candidate"},{"name":"founder-test"}],"title":"bypass candidate"},{"number":1000,"createdAt":"2026-12-14T01:00:00Z","labels":[{"name":"capacity-candidate"}],"title":"regular candidate"}]'
intake_gh_read() {
  if [[ " $* " == *' --label capacity-candidate '* ]]; then
    printf '%s\n' "$FAKE_CANDIDATES"
  else
    return 1
  fi
}
: > "$ORDER"; : > "$TRANSITIONS"
intake_promote_capacity_candidates 2 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" >/dev/null
grep -Fxq $'999\tready-for-agent\tintake-capacity-available' "$TRANSITIONS" \
  || fail 'WIP snapshot failure blocked a bypass candidate that uses no room'

HAND_PRIORITY_STATE="$MAC_AUTOPILOT_RUNTIME_DIR/hand-priority.json"
printf '%s\n' '{"reporter_label":"","teammate_pr_authors":[]}' > "$HAND_PRIORITY_STATE"
export HAND_PRIORITY_STATE
MAX=4
REPO=example-maintainer/example-repo
CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":30,"ready_buffer":0}}'
FAKE_CANDIDATES='[{"number":999,"createdAt":"2026-12-14T00:00:00Z","labels":[{"name":"capacity-candidate"},{"name":"founder-test"}],"title":"bypass candidate"},{"number":1000,"createdAt":"2026-12-14T01:00:00Z","labels":[{"name":"capacity-candidate"}],"title":"regular candidate"}]'
TICK_LIVE_CENSUS_READY=true
LIVE_WORKER_CACHE_TOTAL=0
TICK_HOTFIX_ISSUES_LOADED=true
TICK_HOTFIX_ISSUES='[]'
TICK_LOCAL_REFILL=false
HANDOFF_PR_CENSUS='[]'
HANDOFF_CENSUS_PARTIAL=0
READ_LOG="$fixture/upstream-full-reads"
intake_gh_read() {
  printf '%s\n' "$*" >> "$READ_LOG"
  if [[ " $* " == *' --label capacity-candidate '* ]]; then
    printf '%s\n' "$FAKE_CANDIDATES"
  else
    return 1
  fi
}
jq -n '{units:[range(0;16) as $i | {id:("upstream-"+($i|tostring)),stage:"review"}]}' > "$UNITS"
: > "$ORDER"; : > "$TRANSITIONS"; : > "$READ_LOG"
register_new_issues_pass 0 false
grep -Fxq $'999\tready-for-agent\tintake-capacity-available' "$TRANSITIONS" \
  || fail 'max-upstream refusal blocked bypass candidate #999'
[[ "$(grep -c -- '--label capacity-candidate' "$READ_LOG")" == 1 ]] \
  || fail 'max-upstream refusal did not perform one bypass-only candidate read'
! grep -Fq -- '--label ready-for-agent' "$READ_LOG" \
  || fail 'max-upstream refusal requested a WIP snapshot for bypass-only promotion'

MAX=4
REPO=example-maintainer/example-repo
CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":30,"ready_buffer":4,"refill_max":2}}'
FAKE_CANDIDATES='[{"number":902,"createdAt":"2026-12-14T02:00:00Z","labels":[{"name":"capacity-candidate"}],"title":"regular candidate"},{"number":903,"createdAt":"2026-12-14T00:00:00Z","labels":[{"name":"capacity-candidate"},{"name":"founder-test"}],"title":"bypass candidate"}]'
FAKE_READY='[]'
TICK_LIVE_CENSUS_READY=true
LIVE_WORKER_CACHE_TOTAL=0
TICK_HOTFIX_ISSUES_LOADED=true
TICK_HOTFIX_ISSUES='[]'
TICK_LOCAL_REFILL=false
READ_LOG="$fixture/pass-gh-reads"
intake_gh_read() {
  [[ "$1 $2" == 'issue list' ]] || return 1
  printf '%s\n' "$*" >> "$READ_LOG"
  if [[ " $* " == *' --label capacity-candidate '* ]]; then
    printf '%s\n' "$FAKE_CANDIDATES"
  elif [[ " $* " == *' --label ready-for-agent '* ]]; then
    printf '%s\n' "$FAKE_READY"
  else
    return 1
  fi
}
assert_bypass_pass() {
  local label="$1" reads total_reads
  [[ "$(cat "$ORDER")" == 903 ]] || fail "$label did not promote only the bypass candidate through register_new_issues_pass"
  ! grep -Fxq 902 "$ORDER" || fail "$label promoted the regular candidate"
  reads="$(grep -c -- '--label capacity-candidate' "$READ_LOG" || true)"
  total_reads="$(wc -l < "$READ_LOG" | tr -d ' ')"
  [[ "$reads" == 1 && "$total_reads" == 1 ]] || fail "$label made $reads capacity-candidate reads across $total_reads issue-list reads"
}

jq -n '{units:[range(0;32) as $i | {id:("upstream-"+($i|tostring)),stage:"review"}]}' > "$UNITS"
LIVE_WORKER_CACHE_TOTAL=0
: > "$ORDER"; : > "$READ_LOG"
register_new_issues_pass 0 false
assert_bypass_pass 'total-room-zero pass'

jq -n '{units:([range(0;13) as $i | {id:("upstream-"+($i|tostring)),stage:"review"}] + [range(0;8) as $i | {id:("pending-"+($i|tostring)),stage:"implement-pending"}])}' > "$UNITS"
LIVE_WORKER_CACHE_TOTAL=0
: > "$ORDER"; : > "$READ_LOG"
register_new_issues_pass 0 false
assert_bypass_pass 'full ready-buffer pass without reporter label'

jq -n '{units:[range(0;21) as $i | {id:("upstream-"+($i|tostring)),stage:"review"}]}' > "$UNITS"
LIVE_WORKER_CACHE_TOTAL=4
rm -f "$A/intake-full-tick-at"
: > "$ORDER"; : > "$READ_LOG"
register_new_issues_pass 0 true
assert_bypass_pass 'refill-mode pass'

CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":1,"ready_buffer":0,"refill_full_tick_fresh_seconds":600}}'
FAKE_CANDIDATES='[{"number":998,"createdAt":"2026-12-14T00:00:00Z","labels":[{"name":"capacity-candidate"},{"name":"founder-test"}],"title":"bypass candidate"}]'
refill_room() { return 0; }
LIVE_WORKER_CACHE_TOTAL=0
printf '%s\n' "$(date +%s)" > "$A/intake-full-tick-at"
: > "$ORDER"; : > "$TRANSITIONS"; : > "$READ_LOG"
register_new_issues_pass 0 true
grep -Fxq $'998\tready-for-agent\tintake-capacity-available' "$TRANSITIONS" \
  || fail 'fresh refill shortcut skipped bypass candidate #998'

CFG='{"issue_intake":{"enabled":true,"max_upstream":16,"max_ready":1,"ready_buffer":0}}'
FAKE_CANDIDATES='[{"number":998,"createdAt":"2026-12-14T00:00:00Z","labels":[{"name":"capacity-candidate"},{"name":"founder-test"}],"title":"bypass candidate"}]'
HANDOFF_PR_CENSUS='[]'
HANDOFF_CENSUS_PARTIAL=0
TICK_LOCAL_REFILL=false
TICK_HOTFIX_ISSUES_LOADED=true
TICK_HOTFIX_ISSUES='[]'
LIVE_WORKER_CACHE_TOTAL=0
jq -n '{units:[{id:"merge-waiter",stage:"ready-to-merge"}]}' > "$UNITS"
: > "$ORDER"; : > "$TRANSITIONS"; : > "$READ_LOG"
register_new_issues_pass 0 false
[[ "$(cat "$ORDER")" == 998 ]] || fail 'full merge lane did not promote bypass candidate #998'
grep -Fxq $'998\tready-for-agent\tintake-capacity-available' "$TRANSITIONS" \
  || fail 'full merge lane did not transition #998 to ready-for-agent'

FAKE_CANDIDATES='invalid-json'
: > "$ORDER"; : > "$READ_LOG"; : > "$LOG"
intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" >/dev/null
grep -Fq 'intake capacity candidates held: invalid candidate list' "$LOG" || fail 'invalid capacity-candidate issue list was not logged'
[[ ! -s "$ORDER" ]] || fail 'invalid capacity-candidate issue list promoted an issue'

(
  lock_path="$AGENT_HOME/locks/roadmap-issue-admission.lock"
  release_file="$fixture/admission-lock-release"
  ready_file="$fixture/admission-lock-ready"
  lock_holder_pid=""
  mkdir -p "${lock_path%/*}"
  release_admission_lock() {
    : > "$release_file"
    [[ -z "$lock_holder_pid" ]] || wait "$lock_holder_pid" 2>/dev/null || true
  }
  trap release_admission_lock EXIT
  (
    exec 9>"$lock_path"
    flock -x 9
    : > "$ready_file"
    while [[ ! -e "$release_file" ]]; do sleep 0.05; done
    flock -u 9
  ) &
  lock_holder_pid=$!
  for ((i = 0; i < 200; i++)); do
    [[ -e "$ready_file" ]] && break
    sleep 0.01
  done
  [[ -e "$ready_file" ]] || fail 'admission lock holder did not acquire its lock'
  started=$SECONDS
  intake_promote_capacity_bypasses "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" >/dev/null
  elapsed=$((SECONDS - started))
  (( elapsed <= 7 )) || fail "ordinary promotion waited ${elapsed}s for the admission lock"
  release_admission_lock
  lock_holder_pid=""
)

(
  empty_cache="$cache.capacity-empty"
  lock_log="$fixture/no-candidates-locks"
  read_log="$fixture/no-candidates-reads"
  candidate_rows='[]'
  if [[ -e "$empty_cache" ]]; then rm -- "$empty_cache"; fi
  : > "$lock_log"; : > "$read_log"
  real_flock="$(command -v flock)"
  flock() {
    if [[ " $* " == *' -w '* ]]; then printf '%s\n' take >> "$lock_log"; fi
    if [[ " $* " == *' -u '* ]]; then printf '%s\n' release >> "$lock_log"; fi
    "$real_flock" "$@"
  }
  intake_gh_read() {
    [[ "$1 $2" == 'issue list' && " $* " == *' --label capacity-candidate '* ]] || return 1
    printf '%s\n' "$*" >> "$read_log"
    printf '%s\n' "$candidate_rows"
  }
  intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" >/dev/null
  [[ "$(grep -c '^take$' "$lock_log")" == 1 ]] || fail 'empty candidate lookup did not take the admission lock once'
  [[ "$(grep -c -- '--label capacity-candidate' "$read_log")" == 1 ]] || fail 'empty candidate lookup did not list candidates once'
  [[ -s "$empty_cache" ]] || fail 'empty candidate lookup did not write its TTL cache'
  test_now="$(date +%s)"
  date() { printf '%s\n' "$test_now"; }
  printf '%s\n' "$((test_now - 29))" > "$empty_cache"
  : > "$lock_log"; : > "$read_log"
  intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" >/dev/null
  [[ ! -s "$lock_log" ]] || fail '29-second no-bypass cache attempted the admission lock'
  [[ ! -s "$read_log" ]] || fail '29-second no-bypass cache called the issue-list API'

  printf '%s\n' "$((test_now - 30))" > "$empty_cache"
  : > "$lock_log"; : > "$read_log"
  intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" >/dev/null
  [[ "$(grep -c '^take$' "$lock_log")" == 1 ]] || fail '30-second no-bypass cache did not retry the admission lock'
  [[ "$(grep -c -- '--label capacity-candidate' "$read_log")" == 1 ]] || fail '30-second no-bypass cache did not re-query candidates'

  candidate_rows='[{"number":1001,"createdAt":"2026-12-14T00:00:00Z","labels":[{"name":"capacity-candidate"}],"title":"regular candidate"}]'
  rm -- "$empty_cache"
  : > "$lock_log"; : > "$read_log"
  intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" >/dev/null
  [[ "$(grep -c '^take$' "$lock_log")" == 1 ]] || fail 'regular-only candidate lookup did not take the admission lock once'
  [[ "$(grep -c -- '--label capacity-candidate' "$read_log")" == 1 ]] || fail 'regular-only candidate lookup did not list candidates once'
  [[ -s "$empty_cache" ]] || fail 'regular-only candidate lookup did not write its no-bypass TTL cache'
  ! grep -Fq -- '--label ready-for-agent' "$read_log" || fail 'saturated regular-only lookup requested a WIP snapshot'
  : > "$lock_log"; : > "$read_log"
  intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" >/dev/null
  [[ ! -s "$lock_log" ]] || fail 'regular-only candidate cache still attempted the admission lock'
  [[ ! -s "$read_log" ]] || fail 'regular-only candidate cache still called the issue-list API'

  printf '%s\n' "$((test_now - 31))" > "$empty_cache"
  : > "$lock_log"; : > "$read_log"
  intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" >/dev/null
  [[ "$(grep -c '^take$' "$lock_log")" == 1 ]] || fail 'expired no-bypass cache did not retry the admission lock'
  [[ "$(grep -c -- '--label capacity-candidate' "$read_log")" == 1 ]] || fail 'expired no-bypass cache did not re-query candidates'
)

(
  notice_log="$fixture/admission-lock-timeouts"
  lock_path="$AGENT_HOME/locks/roadmap-issue-admission.lock"
  empty_cache="$cache.capacity-empty"
  clock_now=1800000000
  date() { printf '%s\n' "$clock_now"; }
  say() { printf '%s\n' "$*" >> "$notice_log"; }
  mkdir -p "${lock_path%/*}"
  if [[ -e "$empty_cache" ]]; then rm -- "$empty_cache"; fi
  : > "$notice_log"; : > "$ORDER"; : > "$TRANSITIONS"
  FAKE_CANDIDATES='[{"number":1002,"createdAt":"2026-12-14T00:00:00Z","labels":[{"name":"capacity-candidate"},{"name":"founder-test"}],"title":"bypass candidate"}]'
  exec 8>"$lock_path"
  flock -x 8
  intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" 0 >/dev/null
  intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" 0 >/dev/null
  [[ "$(grep -Fc 'intake capacity candidates held: issue admission lock unavailable' "$notice_log")" == 1 ]] \
    || fail 'two consecutive admission-lock timeouts did not produce exactly one notice'
  [[ ! -s "$ORDER" ]] || fail 'an admission-lock timeout promoted a bypass candidate'
  clock_now=$((clock_now + 29))
  intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" 0 >/dev/null
  [[ "$(grep -Fc 'intake capacity candidates held: issue admission lock unavailable' "$notice_log")" == 1 ]] \
    || fail 'admission-lock timeout notice repeated before 30 seconds'
  clock_now=$((clock_now + 1))
  intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" 0 >/dev/null
  [[ "$(grep -Fc 'intake capacity candidates held: issue admission lock unavailable' "$notice_log")" == 2 ]] \
    || fail 'admission-lock timeout notice did not repeat at the 30-second boundary'
  flock -u 8
  exec 8>&-
  clock_now=$((clock_now + 1))
  intake_promote_capacity_candidates 0 "$REPO" "$CFG" "$MAX" "$UNITS" "$cache" 0 >/dev/null
  [[ "$(cat "$ORDER")" == 1002 ]] || fail 'the next tick did not retry and promote a bypass after the lock became available'
)

echo 'intake-capacity-candidates.test.sh: pass'
