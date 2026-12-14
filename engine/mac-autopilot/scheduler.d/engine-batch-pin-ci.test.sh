#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
engine_dir="$MODEL_POLICY_TEST_ENGINE"
fixture="$test_env_root/engine-batch-pin-ci"
repo="$fixture/source"
mkdir -p "$fixture/supervisor/autopi/alerts" "$repo/tools"
export MAC_AUTOPILOT_ROOT="$repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$fixture/supervisor" MAC_AUTOPILOT_RUNTIME_DIR="$fixture/supervisor/autopi"
export REQUIRED_PR_CHECKS_FILE="$engine_dir/mac-autopilot/required-pr-checks.json"
export BATCH_RECORD="$fixture/merged" BATCH_CALLS="$fixture/calls"
cp "$engine_dir/mac-autopilot/config.template.json" "$MAC_AUTOPILOT_RUNTIME_DIR/config.json"
printf '{"workers":[]}\n' > "$MAC_AUTOPILOT_RUNTIME_DIR/workers.json"
printf '{"units":[]}\n' > "$MAC_AUTOPILOT_RUNTIME_DIR/units.json"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$engine_dir/mac-autopilot/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY
A="$MAC_AUTOPILOT_RUNTIME_DIR"; LOG="$A/scheduler.log"; STAMP=T
fail() { printf 'engine-batch-pin-ci.test.sh: %s\n' "$*" >&2; exit 1; }
pr_branch_writer_gate() { return 0; }

git init -q -b main "$repo"
cat > "$repo/tools/merge-pr.sh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s %s %s\n' "$1" "$2" "${GH_REPO:-}" >> "$BATCH_CALLS"
case "${CI_RESULT:-green}" in
  red) printf 'refusing: PR CI is not green\n' >&2; exit 1 ;;
  stale) printf 'refusing: pin-dry-update-branch:%s\n' "$2" >&2; exit 73 ;;
esac
printf '%s\n' "$2" > "$BATCH_RECORD"
SH
fixture_head=0000000000000000000000000000000000000017
configured_repo=synthetic/engine-batch-target
CFG=$(jq -c --arg script "$repo/tools/merge-pr.sh" --arg configured_repo "$configured_repo" '.engine_batch_land={enabled:true,repo:$configured_repo,merge_script:$script}' "$A/config.json")
gh() {
  case "$1 $2" in
    'pr list') jq -cn --arg head "$fixture_head" '[{number:17,headRefOid:$head,isDraft:false,mergeable:"MERGEABLE"}]' ;;
    'pr checks') printf '[{"name":"engine-tests","bucket":"pass"}]\n' ;;
    *) return 1 ;;
  esac
}
ci_update_branch() { printf '%s %s\n' "$*" "${GH_REPO:-}" >> "$fixture/updates"; }

GH_REPO=other/repo engine_batch_land
[[ "$(cat "$BATCH_RECORD")" == "$fixture_head" ]] || fail 'green PR CI did not admit the exact head without a local receipt'
grep -Fxq "17 $fixture_head $configured_repo" "$BATCH_CALLS" || fail 'the CI merge gate received the wrong head or configured repository'
: > "$BATCH_RECORD"
CI_RESULT=red engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'a red CI receipt reached merge'
grep -Fq 'PR#17 skipped: merge-pr rc=1: refusing: PR CI is not green' "$LOG" || fail 'the CI refusal was not logged'
: > "$fixture/updates"
GH_REPO=other/repo CI_RESULT=stale engine_batch_land
[[ ! -s "$BATCH_RECORD" ]] || fail 'a stale pin check reached merge'
grep -Fxq "17 $fixture_head $configured_repo" "$fixture/updates" || fail 'stale pin check did not send the configured repository to branch-update admission'
printf 'ok - engine batch sends the exact head to the CI merge gate\n'
