#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fixture="$test_env_root/durable-hold-failure"
sup="$fixture/supervisor"
mkdir -p "$sup/autopi/alerts" "$fixture/repo" "$fixture/worker-scratch/luna"
export ZF_ROADMAP_TREE_CACHE_FILE="$fixture/roadmap-tree.json"
jq -cn '{roots:[]}' > "$ZF_ROADMAP_TREE_CACHE_FILE"
jq '.supervisor_arbiter.enabled = true | .supervisor_arbiter.durable_hold_failure_limit = 2' \
  "$script_dir/config.template.json" > "$sup/autopi/config.json"
echo '{"units":[]}' > "$sup/autopi/units.json"
echo '{"workers":[]}' > "$sup/autopi/workers.json"
export MAC_AUTOPILOT_ROOT="$fixture/repo" MAC_AUTOPILOT_SUPERVISOR_DIR="$sup" MAC_AUTOPILOT_RUNTIME_DIR="$sup/autopi" WORKER_SCRATCH_ROOT="$fixture/worker-scratch"
export CODEX_HOME="$fixture/codex-home"; mkdir -p "$CODEX_HOME"
printf '%s\n' '[profiles.terra]' 'model = "gpt-6.1-terra"' > "$CODEX_HOME/config.toml"
export ZF_CONFIG_ROOT="$fixture/repo/.zenoforge"; mkdir -p "$ZF_CONFIG_ROOT/prompts"
cp "$script_dir/../prompts/supervisor-arbiter.md" "$ZF_CONFIG_ROOT/prompts/supervisor-arbiter.md"
cp "$script_dir/../prompts/review-contract.md" "$ZF_CONFIG_ROOT/prompts/review-contract.md"
export CODEX_SESSIONS_DIR="$fixture/sessions"
export REQUIRED_PR_CHECKS_FILE="$fixture/required-pr-checks.json"
printf '%s\n' '{"required":[],"current_regression":"","legacy_regression":[]}' > "$REQUIRED_PR_CHECKS_FILE"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"
unset AUTOPI_TEST_LIBRARY_ONLY

fail() { echo "durable-hold-failure.test.sh: $*" >&2; exit 1; }
[[ "$SUPERVISOR_ARBITER_DURABLE_HOLD_FAILURE_LIMIT" == 2 ]] || fail 'configured retry limit was not loaded'
units() { printf '%s\n' "$1" > "$UNITS"; }
field() { jq -r --arg id "$1" ".units[] | select(.id==\$id) | $2" "$UNITS"; }

hold_failure_stub="$fixture/hold-failure-stub"
hold_failure_calls="$fixture/hold-failure-calls"
mkdir -p "$hold_failure_stub"
: > "$hold_failure_calls"
cat > "$hold_failure_stub/hold.sh" <<'BASH'
#!/usr/bin/env bash
printf 'hold %s\n' "$*" >> "$HOLD_FAILURE_CALLS"
printf '\n'
printf 'durable hold rejected: fixture rate limit\n' >&2
printf 'additional detail\n'
exit 41
BASH
chmod +x "$hold_failure_stub/hold.sh"
export HOLD_FAILURE_CALLS="$hold_failure_calls"
: > "$LOG"
units "$(jq -cn '{units:[{id:"issue-hold-failure",issue:2685,stage:"supervisor-review",history:[]}]}')"
if ZF_ENGINE_DIR="$hold_failure_stub" supervisor_close_with_hold issue-hold-failure retry-bound 'hold failure fixture' '{"decision":"retry"}'; then
  fail 'a failed durable hold must leave the unit open'
fi
[[ "$(field issue-hold-failure '.durable_hold_failure.diagnostic // empty')" == 'durable hold rejected: fixture rate limit' ]] \
  || fail "the first useful hold diagnostic must be kept: $(jq -c '.units[0]' "$UNITS")"
if ZF_ENGINE_DIR="$hold_failure_stub" supervisor_close_with_hold issue-hold-failure retry-bound 'hold failure fixture' '{"decision":"retry"}'; then
  fail 'a repeated durable-hold failure must leave the unit open'
fi
if ZF_ENGINE_DIR="$hold_failure_stub" supervisor_close_with_hold issue-hold-failure retry-bound 'hold failure fixture' '{"decision":"retry"}'; then
  fail 'an exhausted durable-hold failure must not close the unit'
fi
[[ "$(wc -l < "$hold_failure_calls")" == 2 && "$(field issue-hold-failure '.durable_hold_failure.count // 0')" == 2 \
  && "$(field issue-hold-failure '.durable_hold_failure.stopped // false')" == true \
  && "$(field issue-hold-failure '.stage')" == supervisor-review ]] \
  || fail "identical hold failures must stop at the configured limit: $(jq -c '.units[0]' "$UNITS")"
[[ "$(field issue-hold-failure '.history[-1].result // empty')" == *'durable hold rejected: fixture rate limit'* ]] \
  || fail "the unit history must preserve the hold failure reason: $(jq -c '.units[0].history' "$UNITS")"
grep -qF 'durable hold rejected: fixture rate limit' "$LOG" || fail 'the scheduler log must preserve the hold diagnostic'
printf '%s\n' 'ok - durable hold diagnostics and bounded retries'
