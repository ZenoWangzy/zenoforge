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
echo 'intake-capacity-candidates.test.sh: pass'
