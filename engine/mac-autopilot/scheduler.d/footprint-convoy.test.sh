#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/../.." && pwd -P)"
fixture="$test_env_root/footprint-convoy"
mkdir -p "$fixture/repo" "$fixture/supervisor/autopi/alerts"
export MAC_AUTOPILOT_ROOT="$fixture/repo"
export MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor"
export MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
jq '.max_workers=8 | .implement_cap=8 | .hotfix_lane.supervisor_owned=false
  | .footprint_mutex.convoy_min_waiters=2 | .footprint_mutex.convoy_wait_minutes=1' \
  "$engine_dir/mac-autopilot/config.template.json" > "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '%s\n' '{"units":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
printf '%s\n' '{"workers":[]}' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

LOG="$MAC_AUTOPILOT_RUNTIME_DIR/scheduler.log"
UNITS="$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
WORKERS="$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
STAMP="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
NOW_EPOCH="$(date +%s)"
SCHED_LOCK_HELD=true
DRY_RUN=0

fail() { echo "footprint-convoy.test.sh: $*" >&2; exit 1; }
write_units() { jq -n "$@" > "$UNITS"; }
pending_fixture_stubs() {
  REPO=test/repo
  DISPATCH_TEAMMATE_PR_CENSUS='[]'
  dispatch_calls=0
  tick_prs_prime() { TICK_PRS='[]'; }
  dispatch_issue_collect() {
    local number states='{}'
    for number in "$@"; do
      states="$(jqf -cn --argjson states "$states" --argjson number "$number" '$states + {($number | tostring):{number:$number,state:"OPEN",assignees:[],labels:[]}}')" || return 1
    done
    DISPATCH_ISSUE_STATES="$states"
  }
  dispatch_teammate_pr_collect() { DISPATCH_TEAMMATE_PR_CENSUS='[]'; }
  dispatch_order() { jqf -c '.units[] | select(.stage | test("-pending$"))' "$UNITS"; }
  ticket_budget_reason() { return 0; }
  loop_rounds() { echo 0; }
  blocking_body_dependency() { return 1; }
  room_for() { return 0; }
  pick() { PICK_MODEL=fixture; PICK_EFFORT=high; return 0; }
  # Stands in for the real check: a live owner defers the unit only while the walk's first pass asks for a verdict.
  footprint_room() {
    local owner
    owner="$(unit_field "$1" '.footprint_wait_owner // empty')"
    if [[ -n "$owner" && "$TICK_FOOTPRINT_DEFER" == true ]] && footprint_wait_owner_active "$owner"; then
      TICK_FOOTPRINT_DEFERRED["$1"]="$owner"; return 1
    fi
    set_unit "$1" 'del(.footprint_wait_owner,.footprint_wait_since)'
  }
  ensure_clone() { printf '%s\n' "$ROOT"; }
  resume_handoff_integration() { return 0; }
  verification_plan_for_state() { echo '{}'; }
  verification_plan_brief() { echo focused; }
  matt_method_rule() { :; }
  decision_scope() { :; }
  dispatch_ids=""
  dispatch_if_room() { dispatch_calls=$((dispatch_calls + 1)); dispatch_ids+="$1 "; return 0; }
  live_workers() { echo 0; }
  live_by_type() { echo 0; }
}

# Exercise the real expansion and admission path against a small, tracked history.
git -C "$ROOT" init -q -b main
git -C "$ROOT" config user.name fixture
git -C "$ROOT" config user.email fixture@example.invalid
mkdir -p "$ROOT/src"
printf 'x\n' > "$ROOT/src/candidate"
printf 'x\n' > "$ROOT/src/hot"
printf 'x\n' > "$ROOT/src/once"
git -C "$ROOT" add .
git -C "$ROOT" commit -qm base
git -C "$ROOT" update-ref refs/remotes/origin/main HEAD
HOTSPOT_LOG=$'\001\nsrc/candidate\nsrc/hot\n\001\nsrc/candidate\nsrc/hot\n\001\nsrc/candidate\nsrc/once'
HOTSPOT_LOG_LOADED=true HOTSPOT_LOG_OK=true
unset ZF_FOOTPRINT_HOTSPOT_MIN
[[ "$(hotspot_expand '["src/candidate"]')" == '["src/candidate"]' ]] || fail 'default admitted weak hotspot'
saved_hotspot_log="$HOTSPOT_LOG"
for ((i=0;i<8;i++)); do HOTSPOT_LOG+=$'\001\nsrc/candidate\nsrc/hot\n'; done
[[ "$(hotspot_expand '["src/candidate"]')" == '["src/candidate"]' ]] || fail 'expansion is not off by default'
ZF_FOOTPRINT_HOTSPOT_MIN=10
[[ "$(hotspot_expand '["src/candidate"]')" == '["src/candidate","src/hot"]' ]] || fail 'minimum 10 did not restore the previous default'
unset ZF_FOOTPRINT_HOTSPOT_MIN
HOTSPOT_LOG="$saved_hotspot_log"
ZF_FOOTPRINT_HOTSPOT_MIN=2
[[ "$(hotspot_expand '["src/candidate"]')" == '["src/candidate","src/hot"]' ]] || fail 'threshold did not include count 2'
ZF_FOOTPRINT_HOTSPOT_MIN=1
[[ "$(hotspot_expand '["src/candidate"]')" == '["src/candidate","src/hot"]' ]] || fail 'minimum 1 differs from old two-change floor'
# Compare against the former grouping, floor, ordering and top-12 algorithm.
old_result="$(jq -Rsc --argjson scope '["src/candidate"]' '
  def in_scope: . as $f | any($scope[]; . as $s | $s == $f or ($f | startswith($s + "/")));
  ([split("\u0001")[] | split("\n") | map(select(length > 0)) | unique
    | select(length > 1 and length <= 40) | select(any(.[]; in_scope))
    | .[] | select(in_scope | not)] | group_by(.)
    | map(select(length >= 2) | {f:.[0],n:length}) | sort_by(-.n) | .[:12] | map(.f)) as $added
  | ($scope + $added) | unique' <<<"$HOTSPOT_LOG")"
[[ "$(hotspot_expand '["src/candidate"]')" == "$old_result" ]] || fail 'minimum 1 diverged from the previous algorithm'
for invalid in 0 nope ""; do
  ZF_FOOTPRINT_HOTSPOT_MIN="$invalid"
  [[ "$(hotspot_expand '["src/candidate"]')" == '["src/candidate"]' ]] || fail "invalid minimum $invalid did not use default"
  grep -Fq "footprint-hotspot-invalid-min value=$invalid default=off" "$LOG" || fail 'invalid minimum was not logged'
done
unset ZF_FOOTPRINT_HOTSPOT_MIN
write_units '{units:[{id:"owner",stage:"implement",footprint:["src/hot"]},
 {id:"candidate",stage:"implement-pending",footprint:["src/candidate"]},
 {id:"direct",stage:"implement-pending",footprint:["src/hot"]}]}'
printf '%s\n' '{"workers":[{"pid":100,"unit":"owner","type":"implement"}]}' > "$WORKERS"
TICK_ACTIVE_FOOTPRINTS_VALID=false
TICK_FOOTPRINT_PREFLIGHT_STATUS=not-started
TICK_FOOTPRINT_CONFLICT_VALID=false
TICK_DISPATCH_LOCAL_REFILL=false
TICK_FOOTPRINT_DEFER=true
footprint_preflight_snapshot || fail 'batch preflight failed'
[[ -z "${TICK_FOOTPRINT_PREFLIGHT_CONFLICT[candidate]:-}" && "${TICK_FOOTPRINT_PREFLIGHT_CONFLICT[direct]:-}" == owner ]] || fail 'batch preflight applied wrong threshold'
TICK_FOOTPRINT_PREFLIGHT_STATUS=not-started TICK_FOOTPRINT_CONFLICT_VALID=false TICK_ACTIVE_FOOTPRINTS_VALID=false
footprint_preflight_snapshot || fail 'second preflight failed'
[[ "$FOOTPRINT_CACHE_PREFLIGHT" == hit && -z "${TICK_FOOTPRINT_PREFLIGHT_CONFLICT[candidate]:-}" && "${TICK_FOOTPRINT_PREFLIGHT_CONFLICT[direct]:-}" == owner ]] \
  || fail "second preflight did not hit the expansion cache (state=$FOOTPRINT_CACHE_PREFLIGHT)"
footprint_room candidate "$(jq -c '.units[] | select(.id=="candidate")' "$UNITS")" true || fail 'weak expansion blocked admission'
grep -Fq 'footprint-shadow-old-rule-would-block unit=candidate owner=owner candidate_path=src/hot owner_path=src/hot source=expansion cochange_count=2' "$LOG" || fail 'shadow attribution missing'
TICK_FOOTPRINT_ROOM_USEC=0 TICK_FOOTPRINT_ROOM_CALLS=0 TICK_FOOTPRINT_ROOM_WAITS=0
if footprint_room direct "$(jq -c '.units[] | select(.id=="direct")' "$UNITS")" true; then fail 'direct overlap admitted'; fi
(( TICK_FOOTPRINT_ROOM_CALLS == 1 && TICK_FOOTPRINT_ROOM_WAITS == 1 && TICK_FOOTPRINT_ROOM_USEC > 0 )) || fail 'a waiter was not counted in the phase summary'
grep -Fq 'footprint wait unit=direct owner=owner candidate_path=src/hot owner_path=src/hot source=original cochange_count=not-applicable' "$LOG" || fail 'direct attribution missing'
# Footprint orders and never refuses: outside the walk's first pass the deferred unit starts, and the shadow logs what the old gate held.
TICK_FOOTPRINT_DEFER=false
footprint_room direct "$(jq -c '.units[] | select(.id=="direct")' "$UNITS")" true || fail 'a deferred unit was refused outside the first pass'
grep -Fq 'footprint-shadow-old-rule-would-block unit=direct owner=owner candidate_path=src/hot owner_path=src/hot source=original' "$LOG" || fail 'forced start did not log the old-rule shadow'
(( ${#TICK_FOOTPRINT_DEFERRED[@]} == 0 )) || fail 'a started unit stayed in the deferred set'
TICK_FOOTPRINT_DEFER=true
ZF_FOOTPRINT_HOTSPOT_MIN=1
TICK_CHECK_SCOPE_SOURCE=()
if footprint_room candidate "$(jq -c '.units[] | select(.id=="candidate")' "$UNITS")" true; then fail 'old rule did not block weak expansion'; fi
grep -Fq 'footprint wait unit=candidate owner=owner candidate_path=src/hot owner_path=src/hot source=expansion cochange_count=2' "$LOG" || fail 'expansion attribution missing'
unset ZF_FOOTPRINT_HOTSPOT_MIN
TICK_FOOTPRINT_DEFER=false

# Fourteen distinct scopes with one live owner measure both cache paths; wrappers count jq/git launches, not elapsed time.
for ((i=0;i<14;i++)); do printf 'batch %s\n' "$i" > "$ROOT/src/batch-$i"; done
printf 'active writer\n' > "$ROOT/src/active-owner"
git -C "$ROOT" add .
git -C "$ROOT" commit -qm 'fourteen preflight scopes'
git -C "$ROOT" update-ref refs/remotes/origin/main HEAD
write_units '{units:([{id:"batch-owner",stage:"implement",footprint:["src/active-owner"]}]
  + [range(0;14) as $i | {id:("batch-" + ($i|tostring)),stage:"implement-pending",footprint:[("src/batch-" + ($i|tostring))]}])}'
printf '%s\n' '{"workers":[{"pid":100,"unit":"batch-owner","type":"implement"}]}' > "$WORKERS"
TICK_FOOTPRINT_MAIN="$(git -C "$ROOT" rev-parse refs/remotes/origin/main)"
TICK_FOOTPRINT_SCOPE_MEMO=(); TICK_FOOTPRINT_CACHE=(); TICK_CHECK_SCOPE_SOURCE=(); TICK_CHECK_SCOPE=(); TICK_OLD_SCOPE=(); TICK_HOTSPOT_COUNTS=()
TICK_FOOTPRINT_PREFLIGHT_CONFLICT=(); TICK_FOOTPRINT_PREFLIGHT_IDS=(); TICK_FOOTPRINT_PREFLIGHT_STATUS=not-started
TICK_FOOTPRINT_CONFLICT_VALID=false; TICK_ACTIVE_FOOTPRINTS_VALID=false; TICK_FOOTPRINT_HOT_CONFLICT_PATHS='[]'
TICK_DISPATCH_PENDING_ACTIVE=true
TICK_FOOTPRINT_TEAMMATE_PR_ROWS=''; TICK_FOOTPRINT_TEAMMATE_PR_ROWS_FILE=''; TICK_FOOTPRINT_TEAMMATE_PR_ROWS_LOADED=false
process_count_bin="$fixture/process-count-bin"; mkdir -p "$process_count_bin"
real_jq="$(command -v jq)"; real_git="$(command -v git)"
jq_git_count_file="$fixture/preflight-jq-git-count"; fork_count_file="$fixture/preflight-fork-count"
cat > "$process_count_bin/jq" <<'SH'
#!/usr/bin/env bash
[[ -z "${ZF_FOOTPRINT_PROCESS_COUNT_FILE:-}" ]] || printf 'jq\n' >> "$ZF_FOOTPRINT_PROCESS_COUNT_FILE"
exec "$ZF_FOOTPRINT_REAL_JQ" "$@"
SH
cat > "$process_count_bin/git" <<'SH'
#!/usr/bin/env bash
[[ -z "${ZF_FOOTPRINT_PROCESS_COUNT_FILE:-}" ]] || printf 'git\n' >> "$ZF_FOOTPRINT_PROCESS_COUNT_FILE"
exec "$ZF_FOOTPRINT_REAL_GIT" "$@"
SH
chmod +x "$process_count_bin/jq" "$process_count_bin/git"
saved_path="$PATH"; PATH="$process_count_bin:$PATH"
export PATH ZF_FOOTPRINT_REAL_JQ="$real_jq" ZF_FOOTPRINT_REAL_GIT="$real_git"
measure_preflight() {
  local label="$1" started_us finished_us
  : > "$jq_git_count_file"; : > "$fork_count_file"
  export ZF_FOOTPRINT_PROCESS_COUNT_FILE="$jq_git_count_file" ZF_FOOTPRINT_FORK_COUNTER_FILE="$fork_count_file"
  started_us="${EPOCHREALTIME/./}"
  footprint_preflight_snapshot || fail "$label preflight failed"
  finished_us="${EPOCHREALTIME/./}"
  unset ZF_FOOTPRINT_PROCESS_COUNT_FILE ZF_FOOTPRINT_FORK_COUNTER_FILE
  mapfile -t measured_process_calls < "$jq_git_count_file"
  mapfile -t measured_forks < "$fork_count_file"
  MEASURED_JQ_GIT_CALLS=${#measured_process_calls[@]}; MEASURED_FORKS=${#measured_forks[@]}
  MEASURED_ELAPSED_US=$((10#$finished_us - 10#$started_us))
  if [[ "${FOOTPRINT_MEASURE:-false}" == true ]]; then
    printf 'footprint-preflight cache=%s candidates=14 jq_git_calls=%s forks=%s elapsed_us=%s us_per_candidate=%s\n' \
      "$label" "$MEASURED_JQ_GIT_CALLS" "$MEASURED_FORKS" "$MEASURED_ELAPSED_US" "$((MEASURED_ELAPSED_US / 14))"
  fi
}
measure_preflight miss
[[ "$FOOTPRINT_CACHE_PREFLIGHT" == miss && "${#TICK_FOOTPRINT_PREFLIGHT_IDS[@]}" == 14 ]] || fail '14-candidate preflight did not compute a miss'
for ((i=0;i<14;i++)); do
  [[ -z "${TICK_FOOTPRINT_PREFLIGHT_CONFLICT[batch-$i]:-}" && "${TICK_CHECK_SCOPE[batch-$i]:-}" == "[\"src/batch-$i\"]" ]] \
    || fail "miss preflight changed batch-$i scope or conflict"
done
TICK_FOOTPRINT_PREFLIGHT_STATUS=not-started; TICK_FOOTPRINT_CONFLICT_VALID=false; TICK_ACTIVE_FOOTPRINTS_VALID=false
measure_preflight hit
preflight_jq_git_calls=$MEASURED_JQ_GIT_CALLS; preflight_fork_count=$MEASURED_FORKS; preflight_elapsed_us=$MEASURED_ELAPSED_US
PATH="$saved_path"; export PATH
TICK_DISPATCH_PENDING_ACTIVE=false
[[ "$FOOTPRINT_CACHE_PREFLIGHT" == hit && "${#TICK_FOOTPRINT_PREFLIGHT_IDS[@]}" == 14 ]] || fail '14-candidate preflight did not hit the cache'
for ((i=0;i<14;i++)); do
  [[ -z "${TICK_FOOTPRINT_PREFLIGHT_CONFLICT[batch-$i]:-}" && "${TICK_CHECK_SCOPE[batch-$i]:-}" == "[\"src/batch-$i\"]" ]] \
    || fail "hit preflight changed batch-$i scope or conflict"
done
(( preflight_jq_git_calls <= 48 )) \
  || fail "cache-hit preflight used $preflight_jq_git_calls jq/git process calls for 14 candidates and one live owner (limit 48)"

# Three recent conflicts make the path hot. A live writer whose file is inside the candidate's
# predicted directory scope makes it wait; a two-event overlap on another file keeps today's behavior.
mkdir -p "$ROOT/packages/fixture/src"
printf 'hot\n' > "$ROOT/packages/fixture/src/hot.ts"
printf 'cold\n' > "$ROOT/packages/fixture/src/cold.ts"
printf 'owner\n' > "$ROOT/packages/fixture/owner-marker.ts"
printf 'candidate\n' > "$ROOT/packages/fixture/candidate-marker.ts"
git -C "$ROOT" add .
git -C "$ROOT" commit -qm 'hot conflict scope fixture'
git -C "$ROOT" update-ref refs/remotes/origin/main HEAD
hot_path=packages/fixture/src/hot.ts
cold_path=packages/fixture/src/cold.ts
candidate_scope='["packages/fixture/src","packages/fixture/candidate-marker.ts"]'
jq -n --arg at "$STAMP" --arg hot "$hot_path" --arg cold "$cold_path" '
  {units:
    ([range(0;3) as $i | {id:("hot-history-" + ($i|tostring)),history:[{stage:"merge-conflict",at:$at,conflict_files:($hot+" count=1")}]}]
     + [range(0;2) as $i | {id:("cold-history-" + ($i|tostring)),history:[{stage:"merge-conflict",at:$at,conflict_files:($cold+" count=1")}]}])}
' > "$UNITS_ARCHIVE"
write_units --argjson scope "$candidate_scope" '{units:[
  {id:"hot-candidate",stage:"implement-pending",footprint:$scope},
  {id:"cold-candidate",stage:"implement-pending",footprint:$scope}]}'
: > "$LOG"
TICK_FOOTPRINT_HOT_CONFLICT_PATHS='[]'
TICK_FOOTPRINT_HOT_CONFLICT_PATHS_LOADED=false
TICK_FOOTPRINT_PREFLIGHT_STATUS=ready; TICK_FOOTPRINT_CONFLICT_VALID=true
footprint_preflight_snapshot || fail 'hot conflict paths did not load through preflight'
[[ "$TICK_FOOTPRINT_HOT_CONFLICT_PATHS_LOADED" == true ]] || fail 'per-tick footprint preflight did not load hot conflict paths'
[[ "$TICK_FOOTPRINT_HOT_CONFLICT_PATHS" == '["packages/fixture/src/hot.ts"]' ]] || fail "three events did not select only the hot path: $TICK_FOOTPRINT_HOT_CONFLICT_PATHS"
hot_owner='[{"id":"hot-owner","stage":"implement","footprint":["packages/fixture/src/hot.ts","packages/fixture/owner-marker.ts"]}]'
hot_rows=$'hot-candidate\t'"$candidate_scope"$'\t'"$candidate_scope"
hot_conflict="$(active_footprint_conflicts_batch "$hot_owner" "$hot_rows")"
[[ "$hot_conflict" == $'hot-candidate\thot-owner' ]] || fail "hot live-writer overlap was not ordered: $hot_conflict"
TICK_ACTIVE_FOOTPRINTS="$hot_owner"; TICK_ACTIVE_FOOTPRINTS_VALID=true
TICK_FOOTPRINT_PREFLIGHT_STATUS=ready; TICK_FOOTPRINT_CONFLICT_VALID=true
TICK_FOOTPRINT_PREFLIGHT_CONFLICT=(); TICK_FOOTPRINT_PREFLIGHT_CONFLICT[hot-candidate]=hot-owner
TICK_FOOTPRINT_CACHE[hot-candidate]="$candidate_scope"; TICK_CHECK_SCOPE[hot-candidate]="$candidate_scope"; TICK_HOTSPOT_COUNTS[hot-candidate]='{}'
TICK_FOOTPRINT_DEFER=true
hot_unit="$(jqf -c '.units[] | select(.id=="hot-candidate")' "$UNITS")"
if _footprint_room hot-candidate "$hot_unit" false; then fail 'hot candidate did not wait behind its live writer'; fi
[[ "$(jqf -r '.units[] | select(.id=="hot-candidate") | .footprint_wait_owner // empty' "$UNITS")" == hot-owner ]] || fail 'hot wait was not recorded on the candidate'
cold_owner='[{"id":"cold-owner","stage":"implement","footprint":["packages/fixture/src/cold.ts","packages/fixture/owner-marker.ts"]}]'
cold_rows=$'cold-candidate\t'"$candidate_scope"$'\t'"$candidate_scope"
cold_conflict="$(active_footprint_conflicts_batch "$cold_owner" "$cold_rows")"
[[ -z "$cold_conflict" ]] || fail "non-hot directory/file overlap changed today's behavior: $cold_conflict"
TICK_ACTIVE_FOOTPRINTS="$cold_owner"; TICK_ACTIVE_FOOTPRINTS_VALID=true
TICK_FOOTPRINT_PREFLIGHT_STATUS=ready; TICK_FOOTPRINT_CONFLICT_VALID=true; TICK_FOOTPRINT_PREFLIGHT_CONFLICT=()
cold_unit="$(jqf -c '.units[] | select(.id=="cold-candidate")' "$UNITS")"
_footprint_room cold-candidate "$cold_unit" false || fail 'non-hot overlap was made to wait'
[[ -z "$(jqf -r '.units[] | select(.id=="cold-candidate") | .footprint_wait_owner // empty' "$UNITS")" ]] || fail 'non-hot candidate retained a wait marker'
[[ "$(grep -cF 'footprint hot-conflict paths window=24h threshold=3' "$LOG")" == 1 ]] || fail 'hot paths were not logged once per tick'
grep -Fq "paths=$hot_path" "$LOG" || fail 'hot path was omitted from the tick log'
grep -Fq "$cold_path" "$LOG" && fail 'the two-event cold path was logged as hot'

# Directory predictions only conflict on known shared files, unless a side has no known files.
mkdir -p "$ROOT/packages/fleet-gateway/src/auth" "$ROOT/migrations/meta"
touch "$ROOT/packages/fleet-gateway/src/auth/browser-session.test.ts" "$ROOT/packages/fleet-gateway/src/other.ts" "$ROOT/migrations/meta/_journal.json"
git -C "$ROOT" add .
git -C "$ROOT" commit -qm directories
git -C "$ROOT" update-ref refs/remotes/origin/main HEAD
dirs='["packages/fleet-gateway","packages/fleet-gateway/src/other.ts"]'
owner='[{"id":"owner","footprint":["packages/fleet-gateway/src/auth/browser-session.test.ts"]}]'
[[ -z "$(active_footprint_conflict "$dirs" "$owner" candidate)" ]] || fail 'directory prefix blocked unrelated file'
shared='["packages/fleet-gateway","packages/fleet-gateway/src/auth/browser-session.test.ts"]'
[[ "$(active_footprint_conflict "$shared" "$owner" candidate)" == owner ]] || fail 'shared file admitted'
[[ "$(active_footprint_conflict '["packages/fleet-gateway"]' "$owner" candidate)" == owner ]] || fail 'unknown directory-only unit admitted'
[[ "$(active_footprint_conflict '["packages/fleet-gateway/src/other.ts"]' '[{"id":"owner","footprint":["packages/fleet-gateway"]}]' candidate)" == owner ]] || fail 'unknown directory-only owner admitted'
[[ "$(active_footprint_conflict "$dirs" "$owner" candidate '["packages/fleet-gateway"]')" == owner ]] || fail 'hotspot expansion masked unknown directory-only scope'
ZF_FOOTPRINT_DIRECTORY_PREFIX_MATCHING=1
[[ "$(active_footprint_conflict "$dirs" "$owner" candidate)" == owner ]] || fail 'legacy switch did not restore prefix matching'
unset ZF_FOOTPRINT_DIRECTORY_PREFIX_MATCHING
journal='[{"id":"owner","footprint":["migrations/meta/_journal.json"]}]'
[[ "$(active_footprint_conflict '["migrations/meta","packages/fleet-gateway/src/other.ts"]' "$journal" candidate)" == owner ]] || fail 'migration journal admitted'
SHARED_APPEND='["migrations/meta/_journal.json"]'
[[ "$(active_footprint_conflict '["migrations/meta/_journal.json"]' "$journal" candidate)" == owner ]] || fail 'shared-append removed migration journal lock'
SHARED_APPEND='[]'
TICK_OLD_SCOPE[candidate]="$dirs" TICK_CHECK_SCOPE[candidate]="$dirs"
footprint_shadow_directory_rule candidate "$owner"
grep -Fq 'footprint-shadow-old-rule-would-block unit=candidate owner=owner' "$LOG" || fail 'directory shadow missing'

# The merge skip records the main-side revision even when conflict files are unavailable.
(
  set_unit() { :; }
  hist() { printf '.'; }
  MAIN_HEAD=fixture-main-sha
  merge_conflict_to_repair fixture 123 'conflicts with main' hint ''
)
grep -Fq 'merge-conflict-attribution unit=fixture pr=123 pr_head=unknown main_sha=fixture-main-sha conflicting_files=unavailable' "$LOG" || fail 'merge attribution missing'

# Stale owner stage must stop suppressing the pending unit from intake and dispatch.
write_units '{units:[
  {id:"merged-owner",stage:"merged",footprint:["packages/fixture/shared.ts"]},
  {id:"stale-waiter",stage:"implement-pending",task:"fixture task",branch:"agent/stale-waiter",
   footprint:["packages/fixture/shared.ts"],footprint_wait_owner:"merged-owner",
   footprint_wait_since:"2026-11-03T00:00:00Z",history:[]}]}'
printf '%s\n' '{"workers":[]}' > "$WORKERS"
startable="$(startable_pending_count)"
[[ "$startable" == 1 ]] || fail "stale marker kept pending work unstartable (count=$startable)"
jqf -e '.units[] | select(.id=="stale-waiter") | has("footprint_wait_owner") | not' "$UNITS" >/dev/null \
  || fail 'stale owner marker was not cleared'
pending_fixture_stubs
dispatch_pending true
[[ "$dispatch_calls" == 1 ]] || fail "stale waiter did not reach dispatch (calls=$dispatch_calls)"

# A refill that finds an open body blocker must park it, so intake capacity excludes it.
write_units '{units:[{id:"body-blocked-refill",issue:901,stage:"implement-pending",task:"fixture task",branch:"agent/issue-901",body_blocked_by:[900],history:[]}]}'
printf '%s\n' '{"workers":[]}' > "$WORKERS"
pending_fixture_stubs
blocking_body_dependency() {
  [[ "$(jqf -r '.id' <<<"$1")" == body-blocked-refill ]] || return 1
  printf '900\n'
}
dispatch_pending true
jqf -e '.units[] | select(.id=="body-blocked-refill") | .stage=="blocked-external" and .blocked_on==900' "$UNITS" >/dev/null \
  || fail 'refill left a body-blocked unit in the pending capacity count'
[[ "$(startable_pending_count)" == 0 ]] || fail 'refill counted a parked body blocker as startable'

# An empty body-blocker result must not park a unit that the native gate allowed through.
write_units '{units:[{id:"clear-body-block-refill",issue:902,stage:"implement-pending",task:"fixture task",branch:"agent/issue-902",body_blocked_by:[],history:[]}]}'
printf '%s\n' '{"workers":[]}' > "$WORKERS"
pending_fixture_stubs
blocking_body_dependency() { return 0; }
dispatch_pending true
[[ "$dispatch_calls" == 1 ]] || fail "empty body-blocker result parked a clear unit (calls=$dispatch_calls)"
jqf -e '.units[] | select(.id=="clear-body-block-refill") | .stage=="implement-pending" and (.blocked_on // null)==null' "$UNITS" >/dev/null \
  || fail 'empty body-blocker result changed the unit stage'

# A live owner retains the wait and its age; leaving the writer set clears its waiters.
write_units '{units:[
  {id:"live-owner",stage:"implement",footprint:["packages/fixture/shared.ts"]},
  {id:"live-waiter",stage:"implement-pending",task:"fixture task",branch:"agent/live-waiter",
   footprint:["packages/fixture/shared.ts"],footprint_wait_owner:"live-owner",history:[]}]}'
printf '%s\n' '{"workers":[{"pid":100,"unit":"live-owner","type":"implement"}]}' > "$WORKERS"
footprint_wait_mark live-waiter live-owner "$(jqf -c '.units[] | select(.id=="live-waiter")' "$UNITS")"
jqf -e '.units[] | select(.id=="live-waiter") | .footprint_wait_owner=="live-owner" and (.footprint_wait_since|type)=="string"' "$UNITS" >/dev/null \
  || fail 'live owner wait was not retained with an age marker'
[[ "$(startable_pending_count)" == 0 ]] || fail 'live owner waiter counted as startable'
pending_fixture_stubs
dispatch_pending true
[[ "$dispatch_calls" == 1 ]] || fail 'a live owner left a free slot idle: its waiter never started'
footprint_wait_mark live-waiter live-owner "$(jqf -c '.units[] | select(.id=="live-waiter")' "$UNITS")"
# Order only: the unit a live owner overlaps starts after the one nobody overlaps, even when it comes first.
write_units '{units:[
  {id:"live-owner",stage:"implement",footprint:["packages/fixture/shared.ts"]},
  {id:"overlap-first",stage:"implement-pending",task:"fixture task",branch:"agent/overlap-first",
   footprint:["packages/fixture/shared.ts"],footprint_wait_owner:"live-owner",history:[]},
  {id:"free-second",stage:"implement-pending",task:"fixture task",branch:"agent/free-second",footprint:["packages/fixture/free.ts"],history:[]}]}'
pending_fixture_stubs
dispatch_pending true
[[ "$dispatch_ids" == 'free-second overlap-first ' ]] || fail "footprint did not order the walk: [$dispatch_ids]"
write_units '{units:[
  {id:"live-owner",stage:"implement",footprint:["packages/fixture/shared.ts"]},
  {id:"live-waiter",stage:"implement-pending",task:"fixture task",branch:"agent/live-waiter",
   footprint:["packages/fixture/shared.ts"],footprint_wait_owner:"live-owner",history:[]}]}'
set_unit live-owner '.stage="merged"'
jqf -e '.units[] | select(.id=="live-waiter") | (has("footprint_wait_owner") or has("footprint_wait_since")) | not' "$UNITS" >/dev/null \
  || fail 'owner transition to merged did not clear waiter markers'

# An aged convoy crosses the configured threshold once, even when checked on two ticks.
AGENT_HOME="$fixture/agent"; export AGENT_HOME
mkdir -p "$AGENT_HOME"
SCHEDULER_AGENT_LIB="$fixture/supervisor-inbox-test.sh"
cat > "$SCHEDULER_AGENT_LIB" <<'SH'
supervisor_inbox_append_once() {
  local key="$1" message="$2"
  grep -Fqx -- "$key" "$AGENT_HOME/footprint-convoy-keys" 2>/dev/null && return 0
  printf '%s\n' "$key" >> "$AGENT_HOME/footprint-convoy-keys"
  printf '%s\t%s\n' "$key" "$message" >> "$AGENT_HOME/footprint-convoy-inbox"
}
SH
since="$(date -u -d "@$((NOW_EPOCH - 180))" +%Y-%m-%dT%H:%M:%SZ)"
CFG="$(jq '.footprint_mutex.convoy_min_waiters=2 | .footprint_mutex.convoy_wait_minutes=1' <<<"$CFG")"
write_units --arg since "$since" '{units:[
  {id:"convoy-owner",stage:"implement",footprint:["packages/fixture/shared.ts"]},
  {id:"convoy-a",stage:"implement-pending",footprint_wait_owner:"convoy-owner",footprint_wait_since:$since},
  {id:"convoy-b",stage:"repair-pending",footprint_wait_owner:"convoy-owner",footprint_wait_since:$since}]}'
printf '%s\n' '{"workers":[{"pid":100,"unit":"convoy-owner","type":"implement"}]}' > "$WORKERS"
footprint_convoy_alert
footprint_convoy_alert
[[ "$(wc -l < "$AGENT_HOME/footprint-convoy-inbox")" == 1 ]] || fail 'convoy alert was not deduplicated across two ticks'
grep -Fq 'owner=convoy-owner' "$AGENT_HOME/footprint-convoy-inbox" \
  && grep -Fq 'waiters=convoy-a,convoy-b' "$AGENT_HOME/footprint-convoy-inbox" \
  || fail 'convoy inbox line omitted the owner or waiters'

# The refill summary combines slot state with footprint, handoff, and admission skips.
write_units '{units:[
  {id:"metric-owner",stage:"implement"},
  {id:"metric-footprint",stage:"implement-pending",footprint_wait_owner:"metric-owner"},
  {id:"metric-handoff",stage:"repair-pending",hold_handoff_waiting:true},
  {id:"metric-free",stage:"rereview-pending"}]}'
printf '%s\n' '{"workers":[{"pid":100,"unit":"metric-owner","type":"implement"}]}' > "$WORKERS"
: > "$LOG"
printf '%s\n' 'prior refill line' >> "$LOG"
log_start="$(wc -c < "$LOG")"
printf '%s\n' '[2026-11-03T00:00:00Z] execution admission decision mode=run-unit outcome=defer MemAvailable_mb=1 load1=0 ceiling=8 held=7 decision_cap=0 reason=resource-floor' >> "$LOG"
metrics="$(refill_dispatch_metrics "$log_start" 3)"
[[ "$metrics" == 'free_slots=5 pending=3 skips=footprint:1,handoff:1,memory:1' ]] \
  || fail "refill metrics were incomplete: $metrics"
# A dispatch_pending whose tick-step lock was held never ran, so no row skip counts it: the wrapper adds dispatch-lock to the summary.
tick_step_lock_run() { TICK_STEP_LOCK_RESULT=skipped; return 0; }
dispatch_pending true || fail 'a held dispatch lock returned an error'
unset -f tick_step_lock_run
metrics="$(refill_dispatch_metrics "$log_start" 3)"
[[ "$metrics" == 'free_slots=5 pending=3 skips=footprint:1,handoff:1,memory:1,dispatch-lock:1' ]] \
  || fail "refill metrics hid a held dispatch lock: $metrics"
TICK_DISPATCH_SKIPS=()

# Expansion cache: the same head and main hit without the expensive step; a moved main, a new head, another hotspot floor and require_fresh miss.
git -C "$ROOT" init -q
git -C "$ROOT" config user.email t@t.invalid; git -C "$ROOT" config user.name t
printf 'a\n' > "$ROOT/a.txt"; git -C "$ROOT" add a.txt; git -C "$ROOT" commit -qm one
git -C "$ROOT" update-ref refs/remotes/origin/main HEAD
expand_count_file="$test_env_root/expand-calls"; : > "$expand_count_file"
hotspot_expand_batch() { echo x >> "$expand_count_file"; jq -c '[.[] | {id,scope,old_scope:.scope,counts:{}}]' <<<"$1"; }
expand_calls() { wc -l < "$expand_count_file" | tr -d ' '; }
cache_rows='[{"id":"c1","scope":["a.txt"],"head":"h1"}]'
footprint_expand_rows "$cache_rows" false
[[ "$(expand_calls)" == 1 && "$FOOTPRINT_CACHE_STATE" == miss && "${TICK_CHECK_SCOPE[c1]}" == '["a.txt"]' ]] || fail 'first expansion was not a computed miss'
TICK_CHECK_SCOPE[c1]=cleared; TICK_OLD_SCOPE[c1]=cleared; TICK_HOTSPOT_COUNTS[c1]=cleared
footprint_expand_rows "$cache_rows" false
[[ "$(expand_calls)" == 1 && "$FOOTPRINT_CACHE_STATE" == hit ]] || fail "same head and main did not hit (calls=$(expand_calls) state=$FOOTPRINT_CACHE_STATE)"
[[ "${TICK_CHECK_SCOPE[c1]}" == '["a.txt"]' && "${TICK_OLD_SCOPE[c1]}" == '["a.txt"]' && "${TICK_HOTSPOT_COUNTS[c1]}" == '{}' ]] || fail 'a hit did not restore scope, old scope and counts'
footprint_expand_rows "$cache_rows" true
[[ "$(expand_calls)" == 2 && "$FOOTPRINT_CACHE_STATE" == miss ]] || fail 'require_fresh did not bypass the cache'
footprint_expand_rows '[{"id":"c1","scope":["a.txt"],"head":"h2"}]' false
[[ "$(expand_calls)" == 3 && "$FOOTPRINT_CACHE_STATE" == miss ]] || fail 'a new PR head did not miss'
ZF_FOOTPRINT_HOTSPOT_MIN=5 footprint_expand_rows "$cache_rows" false
[[ "$(expand_calls)" == 4 && "$FOOTPRINT_CACHE_STATE" == miss ]] || fail 'another hotspot floor did not miss'
old_main="$(git -C "$ROOT" rev-parse refs/remotes/origin/main)"
printf 'b\n' > "$ROOT/b.txt"; git -C "$ROOT" add b.txt; git -C "$ROOT" commit -qm two
git -C "$ROOT" update-ref refs/remotes/origin/main HEAD
footprint_expand_rows "$cache_rows" false
[[ "$(expand_calls)" == 5 && "$FOOTPRINT_CACHE_STATE" == miss ]] || fail 'a moved main did not miss'
footprint_expand_rows "$cache_rows" false
[[ "$(expand_calls)" == 5 && "$FOOTPRINT_CACHE_STATE" == hit ]] || fail 'the new main did not hit on its second call'
[[ -z "$(ls "$A/footprint-cache" | grep -v "^$(git -C "$ROOT" rev-parse refs/remotes/origin/main)-" || true)" ]] || fail 'entries of the old main were not pruned'
[[ -n "$old_main" ]] || fail 'fixture lost the old main'
unset -f hotspot_expand_batch

# Refill admission (require_fresh) reuses the expansion of an unchanged main and head across refill passes; a live overlap still refuses.
room_expand_file="$test_env_root/room-expand-calls"; : > "$room_expand_file"
hotspot_expand_batch() { echo x >> "$room_expand_file"; jq -c '[.[] | {id,scope,old_scope:.scope,counts:{}}]' <<<"$1"; }
room_expands() { wc -l < "$room_expand_file" | tr -d ' '; }
TICK_FOOTPRINT_DEFER=true
printf '%s\n' '{"units":[{"id":"room-cand","stage":"implement-pending","footprint":["a.txt"],"footprint_source":"pr-diff"}]}' > "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
room_cand_unit="$(jqf -c '.units[] | select(.id=="room-cand")' "$UNITS")"
TICK_ACTIVE_FOOTPRINTS='[]'; TICK_ACTIVE_FOOTPRINTS_VALID=true
footprint_drop_check_scope_cache
_footprint_room room-cand "$room_cand_unit" true || fail 'an admissible candidate was refused in the first refill pass'
footprint_drop_check_scope_cache
_footprint_room room-cand "$room_cand_unit" true || fail 'an admissible candidate was refused in the second refill pass'
[[ "$(room_expands)" == 1 ]] || fail "two refill passes on one main and head expanded $(room_expands) times, want 1"
printf '%s\n' '{"units":[{"id":"room-cand","stage":"implement-pending","footprint":["a.txt"],"footprint_source":"pr-diff"},{"id":"room-owner","stage":"implement","footprint":["a.txt"],"footprint_source":"pr-diff"}]}' > "$UNITS"
printf '%s\n' '{"workers":[{"pid":200,"unit":"room-owner","type":"implement"}]}' > "$WORKERS"
footprint_drop_check_scope_cache
if _footprint_room room-cand "$room_cand_unit" true; then fail 'a live overlap was admitted from the cached expansion'; fi
[[ "$(jqf -r '.units[] | select(.id=="room-cand") | .footprint_wait_owner // empty' "$UNITS")" == room-owner ]] || fail 'the live overlap did not record its owner'
[[ "$(room_expands)" == 1 ]] || fail "the refusal pass expanded again ($(room_expands) calls)"
unset -f hotspot_expand_batch

printf '%s\n' '{"units":[{"id":"remote-candidate","stage":"implement-pending","footprint":["src/hot"]}]}' > "$UNITS"
printf '%s\n' '{"workers":[]}' > "$WORKERS"
coord_remote_enabled() { return 0; }
coord_remote_scheduler_footprints() {
  printf '%s\n' '[{"id":"remote-owner","stage":"implement","footprint":["src/hot"],"remote_claim":true}]'
}
TICK_ACTIVE_FOOTPRINTS_VALID=false
remote_active="$(active_footprint_snapshot)" || fail 'remote footprint snapshot failed'
remote_conflict="$(active_footprint_conflict '["src/hot"]' "$remote_active" remote-candidate '["src/hot"]')" \
  || fail 'remote footprint comparison failed'
[[ "$remote_conflict" == remote-owner ]] || fail 'remote writer scope did not block an overlapping unit'
coord_remote_scheduler_footprints() { return 3; }
if footprint_active_rows >/dev/null; then fail 'unknown remote claim snapshot was admitted'; fi
if active_footprint_snapshot remote-candidate >/dev/null; then fail 'unknown remote claim snapshot reached footprint admission'; fi

(
  source "$script_dir/footprint.sh"
  HAND_PRIORITY_STATE="$fixture/hand-priority.json"
  jq '.teammate_pr_authors=["teammate-a"]' "$engine_dir/state/hand-priority.json" > "$HAND_PRIORITY_STATE"
  export HAND_PRIORITY_STATE
  write_units '{units:[]}'
  printf '%s\n' '{"workers":[]}' > "$WORKERS"
  TICK_PRS="$(jq -cn '[
    {number:2470,headRefOid:"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",isDraft:false,author:{login:"teammate-a"}},
    {number:2471,headRefOid:"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",isDraft:true,author:{login:"teammate-a"}},
    {number:2472,headRefOid:"cccccccccccccccccccccccccccccccccccccccc",isDraft:false,author:{login:"other"}}]')"
  PR_FILE_CALLS="$fixture/teammate-pr-file-calls"
  : > "$PR_FILE_CALLS"
  tick_prs_rest_snapshot() { printf '%s' "$TICK_PRS"; }
  gh_key_cache_repo() { printf 'fixture/repo'; }
  gh_pr_files_cached() {
    local repo="$1" number="$2" head="$3"
    printf '%s\t%s\t%s\n' "$repo" "$number" "$head" >> "$PR_FILE_CALLS"
    case "$number" in
      2470) jq -n '[{filename:"src/hot.sh"},{filename:"src/renamed.sh",previous_filename:"src/old.sh"},{filename:"src/view.tsx"},{filename:"src/service.go"},{filename:"src/schema.sql"},{filename:"src/Calculator.groovy"},{filename:"src/data.json"},{filename:"docs/example.md"}]' ;;
      *) return 97 ;;
    esac
  }
  coord_remote_enabled() { return 1; }
  footprint_expand_rows() {
    local id scope
    while IFS=$'\t' read -r id scope; do
      TICK_CHECK_SCOPE["$id"]="$scope"
      TICK_HOTSPOT_COUNTS["$id"]='{}'
    done < <(jqf -r '.[] | [.id, (.scope|tojson)] | @tsv' <<<"$1")
  }
  TICK_FOOTPRINT_DEFER=true
  TICK_FOOTPRINT_MAIN=''
  TICK_ACTIVE_FOOTPRINTS_VALID=false
  TICK_FOOTPRINT_CACHE=()
  TICK_CHECK_SCOPE=()
  TICK_CHECK_SCOPE_SOURCE=()
  TICK_OLD_SCOPE=()
  TICK_HOTSPOT_COUNTS=()
  active="$(active_footprint_snapshot)" || fail 'teammate PR footprint snapshot failed'
  jqf -e 'length == 1 and .[0].id == "teammate PR #2470" and .[0].stage == "implement" and .[0].footprint == ["src/Calculator.groovy","src/hot.sh","src/old.sh","src/renamed.sh","src/schema.sql","src/service.go","src/view.tsx"]' \
    <<<"$active" >/dev/null || fail "snapshot included an ineligible teammate PR or lost its changed path: $active"
  [[ "$(cat "$PR_FILE_CALLS")" == $'fixture/repo\t2470\taaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa' ]] \
    || fail 'draft or non-teammate PR files were fetched, or the cache key omitted the repo, PR, or head'
  : > "$LOG"
  write_units '{units:[{id:"overlap",stage:"implement-pending",footprint_source:"pr-diff",footprint:["src/old.sh"],history:[]}]}'
  overlap_unit="$(jqf -c '.units[0]' "$UNITS")"
  if footprint_room overlap "$overlap_unit" true; then fail 'overlapping work passed the teammate PR footprint gate'; fi
  [[ "$(jqf -r '.units[0].footprint_wait_owner // empty' "$UNITS")" == 'teammate PR #2470' ]] || fail 'overlap did not record its teammate PR owner'
  grep -Fq 'owner=teammate PR #2470' "$LOG" || fail 'overlap skip did not name its PR and author role'
  ! grep -Fq 'teammate-a' "$LOG" || fail 'overlap skip exposed the PR author name'
  TICK_FOOTPRINT_DEFER=false
  if footprint_room overlap "$overlap_unit" true; then fail 'second-pass work passed the teammate PR footprint gate'; fi
  TICK_FOOTPRINT_DEFER=true
  write_units '{units:[{id:"clear",stage:"implement-pending",footprint_source:"pr-diff",footprint:["src/candidate.sh"],history:[]}]}'
  TICK_ACTIVE_FOOTPRINTS_VALID=false
  clear_unit="$(jqf -c '.units[0]' "$UNITS")"
  footprint_room clear "$clear_unit" true || fail 'disjoint work was blocked by a teammate PR'
  TICK_FOOTPRINT_DEFER=false
  footprint_room clear "$clear_unit" true || fail 'second-pass disjoint work was blocked by a teammate PR'
  TICK_PRS='[]'
  TICK_ACTIVE_FOOTPRINTS_VALID=false
  write_units '{units:[{id:"overlap",stage:"implement-pending",footprint_source:"pr-diff",footprint:["src/old.sh"],footprint_wait_owner:"teammate PR #2470",footprint_wait_since:"2026-12-01T00:00:00Z",history:[]}]}'
  after_close_unit="$(jqf -c '.units[0]' "$UNITS")"
  footprint_room overlap "$after_close_unit" true || fail 'closed teammate PR retained its footprint hold'
  jqf -e '(.units[0] | has("footprint_wait_owner") or has("footprint_wait_since")) | not' "$UNITS" >/dev/null \
    || fail 'closed teammate PR left a stale footprint wait marker'
  TICK_FOOTPRINT_DEFER=true
  TICK_ACTIVE_FOOTPRINTS_VALID=false
  footprint_room overlap "$after_close_unit" true || fail 'closed teammate PR retained its first-pass footprint hold'
) || fail 'teammate PR footprint admission failed'

echo 'footprint-convoy.test.sh: pass (stale-owner release, live-owner lock, convoy dedupe, refill metrics, expansion cache, refill expansion reuse)'
