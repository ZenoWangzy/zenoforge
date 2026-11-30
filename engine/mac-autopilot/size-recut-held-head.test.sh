#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/size-admission-estimate"
sup="$fixture/supervisor"
mkdir -p "$sup/autopi/alerts" "$fixture/repo"
jq '.auto_merge = false | .advisor = false | .precheck = false' "$script_dir/config.template.json" > "$sup/autopi/config.json"
echo '{"units":[]}' > "$sup/autopi/units.json"
echo '{"workers":[]}' > "$sup/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup" MAC_AUTOPILOT_RUNTIME_DIR="$sup/autopi"
export REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

fail() { echo "size-recut-held-head.test.sh: $*" >&2; exit 1; }
fixture="$test_env_root/size-recut-held-head"
mkdir -p "$fixture/repo"
SIZE_ADMISSION_LINES=800; TICK_DISPATCH_LOCAL_REFILL=false
H1=0123456789012345678901234567890123456789
H2=1111111111111111111111111111111111111111
calls="$fixture/held.calls"; : > "$calls"
routes=0
scheduler_size_recut() { routes=$((routes + 1)); return 0; }
scheduler_issue_state() { printf '{"state":"on-hold"}\n'; }
gh() { echo gh >> "$calls"; printf '[{"filename":"a/src/x.ts"}]\n'; }
git() { if [[ "$3" == fetch ]]; then echo fetch >> "$calls"; return 0; fi; case "$3" in merge-base) echo abc ;; diff) printf '900\t0\ta/src/x.ts\n' ;; esac; }
set_unit() { jq --arg id "$1" "(.units[] |= (if .id==\$id then ($2) else . end))" "$UNITS" > "$UNITS.tmp" && mv "$UNITS.tmp" "$UNITS"; }
echo '{"units":[{"id":"issue-7","issue":7,"pr":77,"stage":"implement-pending","history":[]}]}' > "$UNITS"
recheck() { local TICK_SIZE_RECHECK_PASS=false; size_admission_recheck issue-7 "$fixture/repo" feat ctx "$1" false; }

recheck "$H1" || :
[[ "$routes" == 1 ]] || fail "first check at a new head did not route to recut (routes=$routes)"

: > "$calls"
recheck "$H1" || :
[[ "$routes" == 1 ]] || fail "same head on hold was routed to recut again (routes=$routes)"
[[ "$(grep -c '^fetch$' "$calls")" == 0 ]] || fail "same head on hold ran the size check again"

recheck "$H2" || :
[[ "$routes" == 2 ]] || fail "a new head was not checked and routed (routes=$routes)"
printf 'size-recut-held-head.test.sh: ok\n'
