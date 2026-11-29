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
ci_main_postsubmit_green_for_sha() {
  [[ "$1" != "$unreadable_sha" ]] || return 2
  [[ " $green_shas " == *" $1 "* ]]
}
fail() { printf 'not ok - %s\n' "$*" >&2; exit 1; }

if release_station_candidate "$repo_dir" "$other" >/dev/null 2>&1; then
  fail 'a deployment outside main history must not produce a candidate'
fi
[[ "$(release_station_candidate "$repo_dir" "$deployed")" == "$newer_green" ]] \
  || fail 'selects the newest green main commit after the deployed commit'
green_shas="$deployed"
[[ -z "$(release_station_candidate "$repo_dir" "$deployed")" ]] \
  || fail 'does not select the deployed commit or an unverified newer commit'
green_shas="$older_green $newer_green"
unreadable_sha="$tip"
if release_station_candidate "$repo_dir" "$deployed" >/dev/null; then
  fail 'an unreadable newer verdict must not select an older commit'
fi
unreadable_sha=""

export AGENT_HOME="$test_env_root/release-station/state"
mkdir -p "$AGENT_HOME"
REPO_DIR="$repo_dir"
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
  case "$1 $2" in
    'run list') printf '%s\n' "$run_list" ;;
    'run view') printf '%s\n' "$run_view" ;;
    *) fail "unexpected gh call: $*" ;;
  esac
}
guarded_write() {
  printf '%s\n' "$*" >> "$calls"
  [[ "$dispatch_fails" == 0 ]] || return 1
  printf '%s\n' 'https://github.com/example-org/example-infra/actions/runs/42'
}

release_station_step
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'dispatches one release'
grep -Fq "source_sha=$newer_green" "$calls" || fail 'dispatch pins the newest green commit'
release_station_step
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'does not dispatch while its release is running'
run_view='{"status":"completed","conclusion":"success"}'
mock_deployed="$deployed"
release_station_step
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'does not dispatch the same commit again while deployment evidence catches up'
green_shas="$tip"
run_list='[{"status":"queued"}]'
release_station_step
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'does not dispatch alongside another queued release'
run_list='[]'
batch_active=1
release_station_step
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'does not dispatch alongside an existing release batch'
batch_active=0
mock_deployed="$newer_green"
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
run_list='[{"status":"completed","databaseId":42,"createdAt":"9999-01-01T00:00:00Z"}]'
mock_deployed="$newer_green"
release_station_step
[[ "$(jq -r '.run_id' "$AGENT_HOME/release-station-dispatch.json")" == 42 ]] || fail 'reconciles an observed dispatch'
[[ "$(wc -l < "$calls")" == 1 ]] || fail 'reconciliation must not dispatch the same commit again'

ZF_CONFIG_ROOT="$test_env_root/release-station/config"
mkdir -p "$ZF_CONFIG_ROOT"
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

echo 'ok - release station selects and dispatches one newer green main commit'
