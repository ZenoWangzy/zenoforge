#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
engine_dir="$(cd -- "$script_dir/.." && pwd -P)"
repo_root="$(cd -- "$engine_dir/.." && pwd -P)"
fixture="$test_env_root/implementation-prompt-engine-paths"
runtime="$fixture/runtime"
supervisor="$fixture/supervisor"
target="$fixture/target"
mkdir -p "$runtime" "$supervisor/autopi/alerts" "$fixture/agent" "$fixture/config/.zenoforge" "$target/scripts/e2e/fixture-regression"
cp "$script_dir/config.template.json" "$runtime/config.json"
cp "$script_dir/config.template.json" "$supervisor/autopi/config.json"
printf '%s\n' '{"units":[]}' > "$runtime/units.json"
printf '%s\n' '{"workers":[]}' > "$runtime/workers.json"
unset ZF_ENGINE_DIR
export AGENT_HOME="$fixture/agent" ZF_HOME="$fixture/agent" ZF_CONFIG_ROOT="$fixture/config/.zenoforge"
export MAC_AUTOPILOT_ROOT="$target" MAC_AUTOPILOT_RUNTIME_DIR="$runtime" MAC_AUTOPILOT_SUPERVISOR_DIR="$supervisor"
export AUTOPI_TEST_LIBRARY_ONLY=true
source "$script_dir/scheduler.sh"

printf '%s\n' '{"features":[]}' > "$target/scripts/e2e/fixture-regression/catalog.json"
printf '%s\n' '{"proof":{"catalog":"scripts/e2e/fixture-regression/catalog.json"}}' > "$fixture/config/.zenoforge/night.json"
git -C "$target" init -q -b main
git -C "$target" config user.name fixture
git -C "$target" config user.email fixture@example.invalid
git -C "$target" add scripts/e2e/fixture-regression/catalog.json
git -C "$target" commit -qm 'target fixture'
git -C "$target" update-ref refs/remotes/origin/main HEAD

[[ ! -e "$target/engine" ]] || { printf 'target fixture unexpectedly has an engine directory\n' >&2; exit 1; }
printf -v risk_script '%q' "$repo_root/engine/risk-class.mjs"
printf -v verification_script '%q' "$repo_root/engine/verification-plan.mjs"
printf -v proof_script '%q' "$repo_root/engine/mac-autopilot/proof_browser_run.py"
risk_command="node $risk_script --json origin/main...HEAD"
verification_command="node $verification_script --root . --base origin/main --head HEAD"
[[ "$BLAST_RADIUS_RULE" == *"$risk_command"* ]] \
  || { printf 'implement prompt did not use the engine checkout risk classifier: %s\n' "$BLAST_RADIUS_RULE" >&2; exit 1; }
feature_prompt="$(feature_verification_prompt pr '{"verify_command":"node scripts/e2e/verify.mjs"}')"
[[ "$feature_prompt" == *"$verification_command."* ]] \
  || { printf 'implement prompt did not use the engine checkout verification planner: %s\n' "$feature_prompt" >&2; exit 1; }
[[ "$feature_prompt" == *"python3 $proof_script --json <proof-path> -- node scripts/e2e/verify.mjs <proof-path>"* ]] \
  || { printf 'implement prompt did not use the engine checkout proof wrapper: %s\n' "$feature_prompt" >&2; exit 1; }

risk_output="$(cd "$target" && bash -c "$risk_command")"
[[ "$risk_output" == '[]' ]] \
  || { printf 'risk classifier did not run from the target worktree: %s\n' "$risk_output" >&2; exit 1; }
plan_output="$(cd "$target" && bash -c "$verification_command")"
jq -e '.matched_features == []' <<<"$plan_output" >/dev/null \
  || { printf 'verification planner did not run from the target worktree: %s\n' "$plan_output" >&2; exit 1; }
