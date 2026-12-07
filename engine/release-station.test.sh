#!/usr/bin/env bash
set -euo pipefail

source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"
engine_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
source "$engine_dir/lib.d/release-station.sh"

repo_dir="$test_env_root/release-station/repo"
mkdir -p "$repo_dir"
git -C "$repo_dir" init -q
commit() {
  git -C "$repo_dir" -c user.name=Test -c user.email=test@example.org commit -q --allow-empty -m "$1"
  git -C "$repo_dir" rev-parse HEAD
}
deployed="$(commit deployed)"
older_green="$(commit older-green)"
newer_green="$(commit newer-green)"
tip="$(commit pending)"
git -C "$repo_dir" update-ref refs/remotes/origin/main "$tip"
git -C "$repo_dir" checkout -q -b other "$deployed"
other="$(commit other-branch)"

green_shas="$older_green $newer_green"
unreadable_sha=""
pending_sha=""
postsubmit_call_log="$test_env_root/release-station/postsubmit-calls"
postsubmit_reader_log="$test_env_root/release-station/postsubmit-readers"
: > "$postsubmit_call_log"
: > "$postsubmit_reader_log"
ci_main_postsubmit_green_for_sha() {
  printf '%s\n' "$1" >> "$postsubmit_call_log"
  [[ "$1" != "$unreadable_sha" ]] || return 2
  [[ "$1" != "$pending_sha" ]] || return 3
  [[ " $green_shas " == *" $1 "* ]]
}
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }

verdict_cache="$(release_station_verdict_cache_file)"
printf '%s\n' '{}' > "$verdict_cache"
ZF_RELEASE_STATION_VERDICT_WORKERS=2

if release_station_candidate "$repo_dir" "$other" >/dev/null 2>&1; then
  fail 'a deployment outside main history must not produce a candidate'
fi
[[ "$(release_station_candidate "$repo_dir" "$deployed")" == "$newer_green" ]] \
  || fail 'selects the newest green main commit after the deployed commit'
cached_calls="$(wc -l < "$postsubmit_call_log")"
[[ "$(release_station_candidate "$repo_dir" "$deployed")" == "$newer_green" ]] \
  || fail 'reuses the newest cached green verdict'
[[ "$(wc -l < "$postsubmit_call_log")" == "$cached_calls" ]] || fail 'does not reread cached verdicts'
printf '%s\n' '{}' > "$verdict_cache"
green_shas="$deployed"
[[ -z "$(release_station_candidate "$repo_dir" "$deployed")" ]] \
  || fail 'does not select the deployed commit or an unverified newer commit'
green_shas="$older_green $newer_green"
printf '%s\n' '{}' > "$verdict_cache"
unreadable_sha="$tip"
if release_station_candidate "$repo_dir" "$deployed" >/dev/null; then
  fail 'an unreadable newer verdict must not select an older commit'
fi
unreadable_sha=""
printf '%s\n' '{}' > "$verdict_cache"
pending_sha="$tip"
if release_station_candidate "$repo_dir" "$deployed" >/dev/null; then
  fail 'a pending newer verdict must not select an older commit'
fi
jq -e --arg sha "$tip" 'has($sha) | not' "$verdict_cache" >/dev/null \
  || fail 'a pending verdict is not cached'
pending_sha=""
green_shas="$tip"
[[ "$(release_station_candidate "$repo_dir" "$deployed")" == "$tip" ]] \
  || fail 'selects a pending commit once it becomes green'
unset ZF_RELEASE_STATION_VERDICT_WORKERS

postsubmit_detail_mode=red
ci_main_postsubmit_run_history_for_sha() {
  local sha="$1" run_status=completed run_conclusion=success
  printf '%s\n' "$sha" >> "$postsubmit_reader_log"
  [[ "$postsubmit_detail_mode" == pending ]] && run_status=in_progress
  [[ "$postsubmit_detail_mode" == red ]] && run_conclusion=failure
  case "$postsubmit_detail_mode" in
    red|green|pending)
      printf '%s\n' "[{\"head_branch\":\"main\",\"head_sha\":\"$sha\",\"event\":\"push\",\"path\":\".github/workflows/ci.yml\",\"status\":\"$run_status\",\"conclusion\":\"$run_conclusion\",\"id\":1}]"
      ;;
    *) return 2 ;;
  esac
}
ci_main_postsubmit_job_for_run() {
  case "$postsubmit_detail_mode" in
    red) printf '%s\n' '{"status":"completed","conclusion":"failure"}' ;;
    green) printf '%s\n' '{"status":"completed","conclusion":"success"}' ;;
    pending) printf '%s\n' '{"status":"in_progress","conclusion":null}' ;;
    *) return 2 ;;
  esac
}
printf '%s\n' '{}' > "$verdict_cache"
: > "$postsubmit_reader_log"
green_shas=""
if release_station_candidate "$repo_dir" "$deployed" >/dev/null; then :; else
  fail 'completed red verdicts do not produce a candidate'
fi
red_reader_calls="$(wc -l < "$postsubmit_reader_log")"
if release_station_candidate "$repo_dir" "$deployed" >/dev/null; then :; else
  fail 'cached red verdicts do not produce a candidate'
fi
[[ "$(wc -l < "$postsubmit_reader_log")" == "$red_reader_calls" ]] || fail 'does not reread cached red verdicts'
[[ "$(jq 'length' "$verdict_cache")" == 3 ]] || fail 'caches completed red verdicts'
printf '%s\n' '{}' > "$verdict_cache"
: > "$postsubmit_reader_log"
postsubmit_detail_mode=pending
if release_station_candidate "$repo_dir" "$deployed" >/dev/null; then
  fail 'a detailed pending verdict must block older green commits'
fi
jq -e --arg sha "$tip" 'has($sha) | not' "$verdict_cache" >/dev/null \
  || fail 'a detailed pending verdict is not cached'
postsubmit_detail_mode=green
[[ "$(release_station_candidate "$repo_dir" "$deployed")" == "$tip" ]] \
  || fail 'a detailed pending commit is selected once green'
git -C "$repo_dir" checkout -q --detach "$tip"
advanced="$(commit advanced)"
git -C "$repo_dir" update-ref refs/remotes/origin/main "$advanced"
jq -n --arg stale "$other" --arg sha "$tip" '{($stale):"green",($sha):"green"}' > "$verdict_cache"
: > "$postsubmit_reader_log"
candidate_output="$test_env_root/release-station/candidate"
release_station_candidate "$repo_dir" "$deployed" >"$candidate_output" \
  || fail 'selects the new main tip'
[[ "$(<"$candidate_output")" == "$advanced" ]] \
  || fail 'selects the new main tip'
[[ "$(wc -l < "$postsubmit_reader_log")" == 1 ]] || fail 'scans only the new main SHA'
jq -e --arg sha "$other" 'has($sha) | not' "$verdict_cache" >/dev/null \
  || fail 'prunes verdicts outside the deployed-to-main range'
unset -f ci_main_postsubmit_run_history_for_sha ci_main_postsubmit_job_for_run
pending_sha=""
green_shas="$older_green $newer_green"

export AGENT_HOME="$test_env_root/release-station/state"
mkdir -p "$AGENT_HOME"
REPO_DIR="$repo_dir"
REPO=example-org/product
ZF_REPO="$REPO"
HAND_PRIORITY_STATE="$AGENT_HOME/hand-priority.json"
printf '%s\n' '{"teammate_pr_authors":["alice"]}' > "$HAND_PRIORITY_STATE"
ZF_CONFIG_ROOT="$test_env_root/release-station/config"
mkdir -p "$ZF_CONFIG_ROOT"
printf '%s\n' '{"release":{"infraWorkflowRepository":"example-org/example-infra","deployHost":"example"}}' > "$ZF_CONFIG_ROOT/release.json"
DRY_RUN=0
RELEASE_STATION_INFRA_REPO=example-org/example-infra
RELEASE_STATION_WORKFLOW=example-release.yml
calls="$AGENT_HOME/dispatches"
run_list='[]'
mock_deployed="$deployed"
run_view='{"status":"in_progress","conclusion":null}'
batch_active=0
dispatch_fails=0
release_batch_hold_active() { return 1; }
stage_unit_count() { printf '%s\n' "$batch_active"; }
stage_dispatch_allowed() { return 0; }
deploy_is_blocked() { return 1; }
latest_production_deployment_sha() { printf '%s\n' "$mock_deployed"; }
gh() {
  case "$1" in
    api)
      if [[ " $* " == *' --slurp '* ]]; then
        if [[ -n "${mock_active_pages:-}" ]]; then
          printf '%s\n' "$mock_active_pages"
        else
          printf '[{"workflow_runs":%s}]\n' "$(jq -c '[.[] | {status, id:.databaseId, created_at:.createdAt, triggering_actor:.actor}]' <<< "$run_list")"
        fi
      else
        printf '%s\n' "$run_list"
      fi
      ;;
    run) [[ "$2" == view ]] || fail "unexpected gh call: $*"; printf '%s\n' "$run_view" ;;
    *) fail "unexpected gh call: $*" ;;
  esac
}
guarded_write() {
  printf '%s\n' "$*" >> "$calls"
  [[ "$dispatch_fails" == 0 ]] || return 1
  printf '%s\n' 'https://github.com/example-org/example-infra/actions/runs/42'
}

run_list='[{"status":"in_progress","databaseId":41,"createdAt":"2026-12-03T00:00:00Z","actor":{"login":"alice"}}]'
[[ "$(release_station_teammate_run_from_json "$run_list")" == $'41\tin_progress' ]] \
  || fail 'an in-progress teammate run holds the release lock'
if GITHUB_RUN_ID=41 GITHUB_REPOSITORY=example-org/example-infra release_station_teammate_run_from_json "$run_list" >/dev/null; then
  fail 'a workflow run must not hold its own release lock'
else
  lock_status=$?
  [[ "$lock_status" == 1 ]] || fail 'the current workflow run must be excluded from the lock'
fi
run_list='[{"status":"in_progress","databaseId":42,"createdAt":"2026-12-03T00:00:00Z","actor":{"login":"factory-bot"}}]'
if release_station_teammate_run_from_json "$run_list" >/dev/null; then
  fail 'a factory-only run must not hold the teammate release lock'
else
  lock_status=$?
  [[ "$lock_status" == 1 ]] || fail 'a factory-only run must be readable without holding the lock'
fi
run_list='[{"status":"completed","databaseId":43,"createdAt":"2026-12-03T00:00:00Z","actor":{"login":"alice"}}]'
if release_station_teammate_run_from_json "$run_list" >/dev/null; then
  fail 'a finished teammate run must release the lock'
else
  lock_status=$?
  [[ "$lock_status" == 1 ]] || fail 'a finished teammate run must be readable without holding the lock'
fi
mock_active_pages='[{"workflow_runs":[]},{"workflow_runs":[{"status":"in_progress","id":47,"created_at":"2026-12-03T00:00:00Z","triggering_actor":{"login":"alice"}}]}]'
[[ "$(release_station_active_teammate_run)" == $'47\tin_progress' ]] || fail 'reads active teammate runs from later workflow pages'
mock_active_pages=''

run_list='[{"status":"in_progress","databaseId":44,"createdAt":"2026-12-03T00:00:00Z","actor":{"login":"factory-bot"}}]'
release_station_step
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'dispatches one release'
grep -Fq "source_sha=$newer_green" "$calls" || fail 'dispatch pins the newest green commit'
release_station_step
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'does not dispatch while its release is running'
run_list='[{"status":"in_progress","databaseId":45,"createdAt":"2026-12-03T00:00:00Z","actor":{"login":"alice"}}]'
if output="$(release_station_step 2>&1)"; then :; else fail "active teammate release check failed: $output"; fi
[[ "$output" == *'run=45 teammate release'* ]] || fail 'the skip line names the teammate release run'
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'a teammate release in progress blocks dispatch'
run_list='[{"status":"completed","databaseId":45,"createdAt":"2026-12-03T00:00:00Z","actor":{"login":"alice"}}]'
run_view='{"status":"completed","conclusion":"success"}'
mock_deployed="$deployed"
release_station_step
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'does not dispatch the same commit again while deployment evidence catches up'
green_shas="$tip"
run_list='[{"status":"queued","databaseId":46,"createdAt":"2026-12-03T00:00:00Z","actor":{"login":"example-org"}}]'
if output="$(release_station_step 2>&1)"; then :; else fail "queued teammate release check failed: $output"; fi
[[ "$output" == *'run=46 teammate release'* ]] || fail 'the skip line names a queued teammate release'
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'does not dispatch alongside a queued teammate release'
run_list='[]'
batch_active=1
release_station_step
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'does not dispatch alongside an existing release batch'
batch_active=0
mock_deployed="$newer_green"
printf '%s\n' '{}' > "$AGENT_HOME/release-station-postsubmit-cache.json"
release_station_step
[[ "$(wc -l < "$calls")" == 2 ]] || fail 'dispatches a later green commit after the previous release'
grep -Fq "source_sha=$tip" "$calls" || fail 'the next dispatch carries the newer commit'
run_list='invalid json'
if release_station_step >/dev/null 2>&1; then fail 'an unreadable workflow list must block dispatch'; fi
[[ "$(wc -l < "$calls")" == 2 ]] || fail 'an unreadable workflow list must not dispatch'

export AGENT_HOME="$test_env_root/release-station/unknown"
mkdir -p "$AGENT_HOME"
calls="$AGENT_HOME/dispatches"
run_list='[]'
mock_deployed="$newer_green"
dispatch_fails=1
if release_station_step >/dev/null 2>&1; then fail 'an uncertain dispatch must report failure'; fi
dispatch_fails=0
if release_station_step >/dev/null 2>&1; then fail 'an unobserved dispatch must remain visible as unresolved'; fi
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'an uncertain dispatch must not be repeated'
run_list='[{"status":"completed","databaseId":42,"createdAt":"9999-01-01T00:00:00Z","actor":{"login":"factory-bot"}}]'
mock_deployed="$newer_green"
release_station_step
[[ "$(jq -r '.run_id' "$AGENT_HOME/release-station-dispatch.json")" == 42 ]] || fail 'reconciles an observed dispatch'
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'reconciliation must not dispatch the same commit again'

printf '%s\n' '{"release":{"infraWorkflowRepository":"example-org/example-infra","deployHost":"example"}}' > "$ZF_CONFIG_ROOT/release.json"
release_station_configure || fail 'reads the configured release workflow'
[[ "$RELEASE_STATION_WORKFLOW" == example-release.yml ]] || fail 'derives the workflow from the configured deployment host'
printf '%s\n' '{"release":{"infraWorkflowRepository":"example-org/example-infra","infraReleaseWorkflow":"ship.yml"}}' > "$ZF_CONFIG_ROOT/release.json"
release_station_configure || fail 'reads an explicit release workflow'
[[ "$RELEASE_STATION_WORKFLOW" == ship.yml ]] || fail 'prefers the explicit release workflow'
printf '%s\n' '{"release":{"infraWorkflowRepository":"example-org/example-infra"}}' > "$ZF_CONFIG_ROOT/release.json"
config_status=0
release_station_configure || config_status=$?
[[ "$config_status" == 2 ]] || fail 'a partial release configuration must not fall back to the ticket selector'

export AGENT_HOME="$test_env_root/release-station/batch-state"
mkdir -p "$AGENT_HOME"
verdict_cache="$(release_station_verdict_cache_file)"
git -C "$repo_dir" checkout -q --detach "$advanced"
batch_two="$(commit batch-two)"
batch_three="$(commit batch-three)"
batch_four="$(commit batch-four)"
batch_five="$(commit batch-five)"
git -C "$repo_dir" update-ref refs/remotes/origin/main "$batch_five"
batch_fixture="$test_env_root/release-station/workers"
mkdir -p "$batch_fixture"
worker_lock="$batch_fixture/lock"
worker_active_file="$batch_fixture/active"
worker_max_file="$batch_fixture/max-active"
batch_green_shas=""
worker_tracker_enter() {
  local active max
  until mkdir "$worker_lock" 2>/dev/null; do sleep 0.001; done
  active="$(<"$worker_active_file")"
  active=$((active + 1))
  printf '%s\n' "$active" > "$worker_active_file"
  max="$(<"$worker_max_file")"
  if (( active > max )); then printf '%s\n' "$active" > "$worker_max_file"; fi
  rmdir "$worker_lock"
}
worker_tracker_leave() {
  local active
  until mkdir "$worker_lock" 2>/dev/null; do sleep 0.001; done
  active="$(<"$worker_active_file")"
  printf '%s\n' "$((active - 1))" > "$worker_active_file"
  rmdir "$worker_lock"
}
ci_main_postsubmit_green_for_sha() {
  worker_tracker_enter
  sleep 0.05
  worker_tracker_leave
  [[ " $batch_green_shas " == *" $1 "* ]]
}
check_batch_workers() {
  local setting="$1" expected="$2" output
  printf '%s\n' '{}' > "$verdict_cache"
  printf '0\n' > "$worker_active_file"
  printf '0\n' > "$worker_max_file"
  if [[ "$setting" == unset ]]; then
    unset ZF_RELEASE_STATION_VERDICT_WORKERS
  else
    ZF_RELEASE_STATION_VERDICT_WORKERS="$setting"
  fi
  if output="$(release_station_candidate "$repo_dir" "$tip")"; then :; else
    fail "worker count $setting could not read completed red verdicts"
  fi
  [[ -z "$output" ]] || fail "worker count $setting selected a red commit"
  [[ "$(<"$worker_max_file")" == "$expected" ]] \
    || fail "worker count $setting reached $(<"$worker_max_file") active reads, want $expected"
  [[ "$(jq 'length' "$verdict_cache")" == 5 ]] \
    || fail "worker count $setting did not cache each completed red verdict"
}
check_batch_workers unset 1
check_batch_workers invalid 1
check_batch_workers 2 2
check_batch_workers 99 4
cached_batch_calls="$(jq 'length' "$verdict_cache")"
printf '0\n' > "$worker_max_file"
if output="$(release_station_candidate "$repo_dir" "$tip")"; then :; else
  fail 'cached completed red verdicts could not be read'
fi
[[ -z "$output" ]] || fail 'cached red verdicts selected a candidate'
[[ "$(jq 'length' "$verdict_cache")" == "$cached_batch_calls" && "$(<"$worker_max_file")" == 0 ]] \
  || fail 'cached worker verdicts caused another Postsubmit read'
unset ZF_RELEASE_STATION_VERDICT_WORKERS

echo 'ok - release station selects and dispatches one newer green main commit'
